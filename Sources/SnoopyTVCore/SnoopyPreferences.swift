import Foundation

public enum SnoopyWeatherProvider: String, Codable, CaseIterable, Sendable {
    case openMeteo, caiyun, qweather, openWeather
    public var title: String { titleMessage.localized }
    /// Brand names stay as written; the Chinese services have their own names per language.
    public var titleMessage: SnoopyLocalizedMessage {
        switch self {
        case .openMeteo: return "Open-Meteo"
        case .caiyun: return LM("彩云天气")
        case .qweather: return LM("和风天气")
        case .openWeather: return "OpenWeather"
        }
    }
    public var requiresKey: Bool { self != .openMeteo }
}

public struct SnoopyWeatherForecast: Codable, Sendable, Equatable {
    public let startsAt: Date
    public let endsAt: Date
    public let conditions: [String]
    public init(startsAt: Date, endsAt: Date, conditions: [String]) {
        self.startsAt = startsAt; self.endsAt = endsAt; self.conditions = conditions
    }
}

public struct SnoopyWeatherSnapshot: Codable, Sendable, Equatable {
    public let conditions: [String]
    public let observedAt: Date
    public let expiresAt: Date
    public let sunrise: Date?
    public let sunset: Date?
    public let previousDayConditions: [String]
    public let source: String?
    public let locationName: String?
    public let fetchedAt: Date?
    public let provider: SnoopyWeatherProvider?
    public let locationIdentifier: String?
    public let todayForecast: [SnoopyWeatherForecast]?
    public let configurationIdentifier: String?

    public init(conditions: [String], observedAt: Date = .now,
                expiresAt: Date = .now.addingTimeInterval(3600), sunrise: Date? = nil,
                sunset: Date? = nil, previousDayConditions: [String] = [],
                source: String? = nil, locationName: String? = nil,
                fetchedAt: Date? = nil, provider: SnoopyWeatherProvider? = nil,
                locationIdentifier: String? = nil, todayForecast: [SnoopyWeatherForecast]? = nil, configurationIdentifier: String? = nil) {
        self.conditions = conditions; self.observedAt = observedAt; self.expiresAt = expiresAt
        self.sunrise = sunrise; self.sunset = sunset; self.previousDayConditions = previousDayConditions
        self.source = source; self.locationName = locationName; self.fetchedAt = fetchedAt
        self.provider = provider; self.locationIdentifier = locationIdentifier; self.todayForecast = todayForecast
        self.configurationIdentifier = configurationIdentifier
    }
    public func matches(provider expectedProvider: SnoopyWeatherProvider, location: SnoopyWeatherLocation?, configurationIdentifier expectedConfiguration: String? = nil) -> Bool {
        guard let location else { return false }
        guard (provider ?? .openMeteo) == expectedProvider else { return false }
        if let expectedConfiguration, let configurationIdentifier, expectedConfiguration != configurationIdentifier { return false }
        return locationIdentifier.map { $0 == location.identifier } ?? (locationName == nil || locationName == location.name)
    }
    public var isUsable: Bool { !schedulingConditions(at: .now).isEmpty }
    public var needsRefresh: Bool { expiresAt <= .now }

    /// Current observations take precedence; a matching forecast is a fallback,
    /// never a union of contradictory conditions from the entire day.
    public func schedulingConditions(at now: Date) -> [String] {
        if now < observedAt.addingTimeInterval(3600) && observedAt <= now.addingTimeInterval(600) && !conditions.isEmpty { return conditions }
        if let period = todayForecast?.first(where: { $0.startsAt <= now && now < $0.endsAt }),
           !period.conditions.isEmpty { return period.conditions }
        return []
    }
}

public struct SnoopyWeatherLocation: Codable, Sendable, Equatable {
    public let name: String
    public let latitude: Double
    public let longitude: Double
    public let timeZoneIdentifier: String?
    public let obtainedAt: Date?
    public let source: String?
    /// The `SnoopyLocalization.language` the name was looked up in; nil for
    /// places saved before names followed the interface language.
    public let language: String?
    public func isRecentSystemLocation(at now: Date = .now) -> Bool {
        guard isValid, source == "system", let obtainedAt else { return false }
        let age = now.timeIntervalSince(obtainedAt)
        return age >= 0 && age < 5 * 60
    }
    public init(name: String, latitude: Double, longitude: Double, timeZoneIdentifier: String? = nil,
                obtainedAt: Date? = nil, source: String? = nil, language: String? = nil) {
        self.name = name; self.latitude = latitude; self.longitude = longitude
        self.timeZoneIdentifier = timeZoneIdentifier; self.obtainedAt = obtainedAt; self.source = source
        self.language = language
    }
    /// True when the name is in the language the interface shows now.
    public var nameMatchesInterfaceLanguage: Bool { language == SnoopyLocalization.language }
    /// The same place with another name, as looked up in `language`.
    public func renamed(_ name: String, language: String?) -> SnoopyWeatherLocation {
        SnoopyWeatherLocation(name: name, latitude: latitude, longitude: longitude, timeZoneIdentifier: timeZoneIdentifier,
                              obtainedAt: obtainedAt, source: source, language: language)
    }
    public var identifier: String { String(format: "%.2f,%.2f", latitude, longitude) }
    /// The most specific part of `name` that fits one menu line. A located
    /// place is "City · District" (most specific last); a city looked up by
    /// name is "Place · Region · Country" (most specific first). A district
    /// too long to fit ("City of Westminster" is fine, a longer one is not)
    /// gives way to its city; a name still too long is cut.
    public var shortName: String {
        let parts = name.components(separatedBy: " · ")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let ordered = source == "manual" ? parts : parts.reversed()
        guard let first = ordered.first else { return name }
        if let fitting = ordered.first(where: { Self.displayWidth($0) <= Self.shortNameWidth }) { return fitting }
        var result = "", width = 0
        for character in first {
            let next = Self.displayWidth(String(character))
            guard width + next <= Self.shortNameWidth - 1 else { break }
            result.append(character)
            width += next
        }
        return result.trimmingCharacters(in: .whitespaces) + "…"
    }
    /// About 12 Chinese characters or 24 Latin letters.
    static let shortNameWidth = 24
    /// East Asian characters take about two Latin letters of width.
    static func displayWidth(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { total, scalar in
            let wide = (0x1100...0x115F).contains(scalar.value) || (0x2E80...0xA4CF).contains(scalar.value)
                || (0xAC00...0xD7A3).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value)
                || (0xFF00...0xFF60).contains(scalar.value)
            return total + (wide ? 2 : 1)
        }
    }
    public var isValid: Bool {
        latitude.isFinite && longitude.isFinite && (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }
}

/// Non-secret settings shared by the companion and saver. Credentials belong
/// exclusively to the companion's Keychain identity.
public enum SnoopyPreferences {
    public static let suiteName = ProcessInfo.processInfo.environment["SNOOPY_PREFERENCES_SUITE"] ?? "com.dingdangnao.snoopy.shared"
    public static let defaults = UserDefaults(suiteName: suiteName) ?? .standard
    public static let assetIndexPathKey = "SnoopyAssetIndexPath"
    public static let cityNameKey = "SnoopyCityName"
    public static let weatherEnabledKey = "SnoopyWeatherEnabled"
    public static let weatherOverrideKey = "SnoopyWeatherOverride"
    public static let weatherSnapshotKey = "SnoopyWeatherSnapshot"
    public static let weatherLocationKey = "SnoopyWeatherLocation"
    public static let selectionMemoryKey = "SnoopySelectionMemory"
    public static let unifiedDisplaysEnabledKey = "SnoopyUnifiedDisplaysEnabled"
    public static let refreshHourChoices = [1, 3, 5, 8, 12]

    /// Apple's sandboxed saver host redirects this suite into its own
    /// container, so `defaults` there never sees what the companion saved.
    /// Its read-only file access lets settings be read from the actual user's
    /// domain without modifying it; other hosts read `defaults` directly.
    static let readsUserDomainFile = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    private static var userDomainCache: (signature: String, values: [String: Any])?

    static func userDomainValues(at url: URL) -> [String: Any]? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let signature = "\(url.path)|\(modified)|\(attributes[.size] ?? "")|\(attributes[.systemFileNumber] ?? "")"
        cacheLock.lock()
        let cached = userDomainCache
        cacheLock.unlock()
        if let cached, cached.signature == signature { return cached.values }
        guard let data = try? Data(contentsOf: url),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        cacheLock.lock()
        userDomainCache = (signature, values)
        cacheLock.unlock()
        return values
    }

    /// A companion-owned setting, as the companion last saved it.
    public static func storedValue(forKey key: String) -> Any? {
        if readsUserDomainFile {
            let url = AssetPackSupport.userHomeURL
                .appendingPathComponent("Library/Preferences", isDirectory: true)
                .appendingPathComponent(suiteName + ".plist")
            if let values = userDomainValues(at: url) { return values[key] }
        }
        return defaults.object(forKey: key)
    }
    private static func storedBool(_ key: String) -> Bool {
        let value = storedValue(forKey: key)
        if let string = value as? String { return (string as NSString).boolValue }
        return (value as? NSNumber)?.boolValue ?? false
    }
    private static func storedString(_ key: String) -> String? { storedValue(forKey: key) as? String }
    private static func storedInteger(_ key: String) -> Int {
        let value = storedValue(forKey: key)
        if let string = value as? String { return Int(string) ?? 0 }
        return (value as? NSNumber)?.intValue ?? 0
    }

    public static var menuBarIconVisible: Bool {
        get { storedValue(forKey: "SnoopyMenuBarIconVisible") == nil || storedBool("SnoopyMenuBarIconVisible") }
        set { defaults.set(newValue, forKey: "SnoopyMenuBarIconVisible") }
    }
    public static var wallpaperEnabled: Bool {
        get { storedBool("SnoopyWallpaperEnabled") }
        set { defaults.set(newValue, forKey: "SnoopyWallpaperEnabled") }
    }
    /// On by default: sound needs it as soon as there are several displays.
    public static var unifiedDisplaysEnabled: Bool {
        get { storedValue(forKey: unifiedDisplaysEnabledKey) == nil || storedBool(unifiedDisplaysEnabledKey) }
        set { defaults.set(newValue, forKey: unifiedDisplaysEnabledKey) }
    }
    /// Displays showing different scenes have no single right soundtrack, so
    /// with several displays sound needs Unified Displays. The stored sound
    /// choices are kept and apply again once it is turned on.
    public static func soundAllowed(unifiedDisplays: Bool = unifiedDisplaysEnabled, displayCount: Int) -> Bool {
        unifiedDisplays || displayCount <= 1
    }
    /// Sound of the tvOS 27.3 assets. Off by default for both the screen saver
    /// and the wallpaper until asked for. Packs without audio assets are
    /// silent either way.
    public static var soundEnabled: Bool {
        get { storedBool("SnoopySoundEnabled") }
        set { defaults.set(newValue, forKey: "SnoopySoundEnabled") }
    }
    public static var wallpaperSoundEnabled: Bool {
        get { storedBool("SnoopyWallpaperSoundEnabled") }
        set { defaults.set(newValue, forKey: "SnoopyWallpaperSoundEnabled") }
    }
    /// On battery (or in Low Power Mode) the wallpaper shows still scenes
    /// that change now and then instead of animation. On by default.
    public static var wallpaperPowerSavingOnBattery: Bool {
        get { storedValue(forKey: "SnoopyWallpaperPowerSavingOnBattery") == nil
            || storedBool("SnoopyWallpaperPowerSavingOnBattery") }
        set { defaults.set(newValue, forKey: "SnoopyWallpaperPowerSavingOnBattery") }
    }
    /// Linear gain, 0...1, applied on top of the system output volume.
    public static var soundVolume: Double {
        get {
            let value = storedValue(forKey: "SnoopySoundVolume")
            let volume = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init) ?? 1
            return volume.isFinite ? min(1, max(0, volume)) : 1
        }
        set { defaults.set(min(1, max(0, newValue)), forKey: "SnoopySoundVolume") }
    }
    /// The release version the user chose to skip in the update prompt.
    public static var skippedUpdateVersion: String? {
        get { storedString("SnoopySkippedUpdateVersion").flatMap { $0.isEmpty ? nil : $0 } }
        set { defaults.set(newValue, forKey: "SnoopySkippedUpdateVersion") }
    }
    /// When the companion last got an answer from the release feed.
    public static var lastUpdateCheck: Date? {
        get { defaults.object(forKey: "SnoopyLastUpdateCheck") as? Date }
        set { defaults.set(newValue, forKey: "SnoopyLastUpdateCheck") }
    }
    /// A non-empty manual weather condition used for testing scenes.
    public static var weatherOverride: String? {
        storedString(weatherOverrideKey).flatMap { $0.isEmpty ? nil : $0 }
    }
    public static var weatherEnabled: Bool {
        get {
            if storedValue(forKey: weatherEnabledKey) != nil { return storedBool(weatherEnabledKey) }
            return !(storedString(cityNameKey) ?? "").isEmpty
        }
        set { defaults.set(newValue, forKey: weatherEnabledKey) }
    }
    public static var weatherAutoLocation: Bool {
        get {
            if storedValue(forKey: "SnoopyWeatherAutoLocation") != nil { return storedBool("SnoopyWeatherAutoLocation") }
            return (storedString(cityNameKey) ?? "").isEmpty
        }
        set { defaults.set(newValue, forKey: "SnoopyWeatherAutoLocation") }
    }
    public static var weatherRefreshHours: Int {
        get { let hours = storedInteger("SnoopyWeatherRefreshHours"); return refreshHourChoices.contains(hours) ? hours : 1 }
        set { defaults.set(refreshHourChoices.contains(newValue) ? newValue : 1, forKey: "SnoopyWeatherRefreshHours") }
    }
    public static var weatherProvider: SnoopyWeatherProvider {
        get { SnoopyWeatherProvider(rawValue: storedString("SnoopyWeatherProvider") ?? "") ?? .openMeteo }
        set { defaults.set(newValue.rawValue, forKey: "SnoopyWeatherProvider") }
    }
    public static var qweatherHost: String {
        get { storedString("SnoopyQWeatherHost") ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "SnoopyQWeatherHost") }
    }
    /// The companion saves the status in the source language together with
    /// its parts, so that each reader shows it in its own language.
    public static var weatherStatusMessage: SnoopyLocalizedMessage {
        get {
            guard let text = storedString("SnoopyWeatherStatus") else { return SnoopyWeatherStatus.notUpdated }
            if let data = storedValue(forKey: "SnoopyWeatherStatusMessage") as? Data,
               let saved = try? JSONDecoder().decode(SavedWeatherStatus.self, from: data), saved.text == text {
                return saved.message
            }
            return .legacyStatus(text)
        }
        set {
            let saved = SavedWeatherStatus(text: newValue.source, message: newValue)
            defaults.set(saved.text, forKey: "SnoopyWeatherStatus")
            defaults.set(try? JSONEncoder().encode(saved), forKey: "SnoopyWeatherStatusMessage")
        }
    }
    /// The plain text keeps older versions readable and tells whether the parts still belong to it.
    private struct SavedWeatherStatus: Codable {
        let text: String
        let message: SnoopyLocalizedMessage
    }
    public static var weatherStatus: String {
        get { weatherStatusMessage.localized }
        set {
            defaults.set(newValue, forKey: "SnoopyWeatherStatus")
            defaults.removeObject(forKey: "SnoopyWeatherStatusMessage")
        }
    }
    public static func hasCredential(for provider: SnoopyWeatherProvider) -> Bool {
        storedBool("SnoopyCredentialPresent.\(provider.rawValue)")
    }
    public static func setCredentialPresent(_ present: Bool, for provider: SnoopyWeatherProvider) {
        defaults.set(present, forKey: "SnoopyCredentialPresent.\(provider.rawValue)")
        defaults.set(UUID().uuidString, forKey: "SnoopyCredentialRevision.\(provider.rawValue)")
    }
    public static var weatherConfigurationIdentifier: String {
        let location = weatherAutoLocation ? "system" : (storedString(cityNameKey) ?? "")
        let revision = storedString("SnoopyCredentialRevision.\(weatherProvider.rawValue)") ?? ""
        return [weatherProvider.rawValue, location, qweatherHost, String(weatherRefreshHours), revision].joined(separator: "|")
    }
    public static var weatherCacheDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["SNOOPY_WEATHER_CACHE_ROOT"] { return URL(fileURLWithPath: override, isDirectory: true) }
        return AssetPackSupport.supportDirectory.appendingPathComponent("Weather", isDirectory: true)
    }
    public static func weatherSnapshot() -> SnoopyWeatherSnapshot? {
        readCache("weather.json", legacyKey: weatherSnapshotKey)
    }
    public static func save(weatherSnapshot: SnoopyWeatherSnapshot) {
        saveCache(weatherSnapshot, file: "weather.json", legacyKey: weatherSnapshotKey)
    }
    public static func weatherLocation() -> SnoopyWeatherLocation? {
        let location: SnoopyWeatherLocation? = readCache("location.json", legacyKey: weatherLocationKey)
        return location?.isValid == true ? location : nil
    }
    public static func save(weatherLocation: SnoopyWeatherLocation) {
        guard weatherLocation.isValid else { return }
        saveCache(weatherLocation, file: "location.json", legacyKey: weatherLocationKey)
        // Preserve a user's manual city when automatic location changes.
        if !weatherAutoLocation { defaults.set(weatherLocation.name, forKey: cityNameKey) }
    }
    private struct CachedValue {
        let signature: String
        let value: Any?
    }
    private static let cacheLock = NSLock()
    private static var cachedValues: [String: CachedValue] = [:]
    private static func readCache<T: Decodable>(_ file: String, legacyKey: String) -> T? {
        let url = weatherCacheDirectory.appendingPathComponent(file)
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let modified = attributes[.modificationDate] as? Date,
           let size = attributes[.size] as? NSNumber {
            let signature = "\(modified.timeIntervalSince1970)|\(size)|\(attributes[.systemFileNumber] ?? "")"
            cacheLock.lock()
            let cached = cachedValues[url.path]
            cacheLock.unlock()
            if let cached, cached.signature == signature {
                if let value = cached.value as? T { return value }
                return (storedValue(forKey: legacyKey) as? Data).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
            }
            let value = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
            cacheLock.lock()
            if cachedValues.count > 4 { cachedValues.removeAll() }
            cachedValues[url.path] = CachedValue(signature: signature, value: value)
            cacheLock.unlock()
            if let value { return value }
        }
        guard let data = storedValue(forKey: legacyKey) as? Data else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    private static func saveCache<T: Encodable>(_ value: T, file: String, legacyKey: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        do {
            try FileManager.default.createDirectory(at: weatherCacheDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let url = weatherCacheDirectory.appendingPathComponent(file)
            try data.write(to: url, options: .atomic)
            cacheLock.lock(); cachedValues.removeValue(forKey: url.path); cacheLock.unlock()
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            defaults.removeObject(forKey: legacyKey)
        } catch {
            // Older sandboxed hosts can still retain a cache in their suite.
            defaults.set(data, forKey: legacyKey)
        }
    }
}
