import Darwin
import Foundation
import IOKit.ps
import Security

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

    /// What `defaults` is in this process.
    enum SharedDomain {
        /// The user's own domain, as in the companion.
        case own
        /// Apple's sandboxed saver host redirects this suite into its own
        /// container, so `defaults` there never sees what the companion
        /// saved. Its read-only file access lets settings be read from the
        /// actual user's domain without modifying it.
        case containerCopy
        /// A sandboxed host entitled to read the suite (the wallpaper
        /// extension): `defaults` is the user's domain, and a setting is
        /// there as soon as it is saved, seconds before the file has it.
        /// Writes are refused.
        case readOnly
    }
    static let sharedDomain: SharedDomain = {
        guard ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil else { return .own }
        let entitlement = "com.apple.security.temporary-exception.shared-preference.read-only" as CFString
        let suites = SecTaskCreateFromSelf(nil).flatMap { SecTaskCopyValueForEntitlement($0, entitlement, nil) } as? [String]
        return suites?.contains(suiteName) == true ? .readOnly : .containerCopy
    }()
    static var readsUserDomainFile: Bool { sharedDomain == .containerCopy }
    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: UInt64
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = UInt64(info.st_ino)
            size = info.st_size
            mtimeSec = info.st_mtimespec.tv_sec
            mtimeNsec = info.st_mtimespec.tv_nsec
        }
    }

    private static var userDomainCache: (path: String, identity: FileIdentity, values: [String: Any])?

    static func userDomainValues(at url: URL) -> [String: Any]? {
        guard let identity = FileIdentity(url) else { return nil }
        cacheLock.lock()
        let cached = userDomainCache
        cacheLock.unlock()
        if let cached, cached.path == url.path, cached.identity == identity { return cached.values }
        guard let data = try? Data(contentsOf: url),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        cacheLock.lock()
        userDomainCache = (url.path, identity, values)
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
    /// A host that may not write the shared settings keeps what it played
    /// in its own container.
    static let selectionMemoryFile: URL? = sharedDomain == .readOnly
        ? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Snoopy/SelectionMemory.json")
        : nil

    /// The scenes played recently, which the next choices avoid. A host with
    /// a file of its own starts from what the other hosts played.
    public static func selectionMemory() -> SelectionMemory? { selectionMemory(file: selectionMemoryFile) }
    public static func save(selectionMemory: SelectionMemory) { save(selectionMemory: selectionMemory, file: selectionMemoryFile) }

    static func selectionMemory(file: URL?) -> SelectionMemory? {
        let data = file.flatMap { try? Data(contentsOf: $0) } ?? defaults.data(forKey: selectionMemoryKey)
        return data.flatMap { try? JSONDecoder().decode(SelectionMemory.self, from: $0) }
    }
    static func save(selectionMemory: SelectionMemory, file: URL?) {
        guard let data = try? JSONEncoder().encode(selectionMemory) else { return }
        guard let file else {
            defaults.set(data, forKey: selectionMemoryKey)
            return
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    private static func storedBool(_ key: String, default defaultValue: Bool = false) -> Bool {
        guard let value = storedValue(forKey: key) else { return defaultValue }
        if let string = value as? String { return (string as NSString).boolValue }
        return (value as? NSNumber)?.boolValue ?? defaultValue
    }
    private static func storedString(_ key: String) -> String? { storedValue(forKey: key) as? String }
    private static func storedInteger(_ key: String) -> Int {
        let value = storedValue(forKey: key)
        if let string = value as? String { return Int(string) ?? 0 }
        return (value as? NSNumber)?.intValue ?? 0
    }

    public static var menuBarIconVisible: Bool {
        get { storedBool("SnoopyMenuBarIconVisible", default: true) }
        set { defaults.set(newValue, forKey: "SnoopyMenuBarIconVisible") }
    }
    public static var wallpaperEnabled: Bool {
        get { storedBool("SnoopyWallpaperEnabled") }
        set { defaults.set(newValue, forKey: "SnoopyWallpaperEnabled") }
    }
    /// On by default: sound needs it as soon as there are several displays.
    public static var unifiedDisplaysEnabled: Bool {
        get { storedBool(unifiedDisplaysEnabledKey, default: true) }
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
    /// macOS 26 and later can show Snoopy as the system wallpaper: one
    /// playback for the desktop, the lock screen and the screen saver.
    /// macOS 26 or later, with the wallpaper extension installed in Snoopy.app.
    public static var systemWallpaperAvailable: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0))
            && wallpaperExtensionInstalled
    }
    /// A build without the macOS 26 SDK has no extension. This process's own
    /// app (the installed one, or the helper inside the saver) counts, and
    /// the installed app for the saver's settings.
    static let wallpaperExtensionInstalled: Bool = {
        if ProcessInfo.processInfo.environment["SNOOPY_ASSUME_WALLPAPER_EXTENSION"] == "1" { return true }
        let extensionPath = "Contents/Extensions/SnoopyWallpaper.appex/Contents/Info.plist"
        let main = Bundle.main.bundleURL
        if main.pathExtension == "appex" { return true }
        let apps = [main, URL(fileURLWithPath: "/Applications/Snoopy.app"),
                    AssetPackSupport.userHomeURL.appendingPathComponent("Applications/Snoopy.app")]
        return apps.contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent(extensionPath).path) }
    }()
    /// The system wallpaper instead of the screen saver and the app's own
    /// desktop windows. Snoopy is chosen in System Settings; this only says
    /// which way the user wants.
    public static var usesSystemWallpaper: Bool {
        get { systemWallpaperAvailable && storedBool("SnoopyUsesSystemWallpaper") }
        set { defaults.set(newValue, forKey: "SnoopyUsesSystemWallpaper") }
    }
    /// New installations on macOS 26 and later start with the system
    /// wallpaper; earlier ones keep the screen saver until the user changes
    /// it. Run once at launch, before anything else saves a preference.
    public static func chooseInitialWallpaperMode() {
        guard storedValue(forKey: "SnoopyUsesSystemWallpaper") == nil else { return }
        let earlier = defaults.persistentDomain(forName: suiteName)?.keys.contains { $0.hasPrefix("Snoopy") } ?? false
        defaults.set(systemWallpaperAvailable && !earlier, forKey: "SnoopyUsesSystemWallpaper")
    }
    /// Whether the app's own desktop windows play.
    public static var desktopWindowsEnabled: Bool { wallpaperEnabled && !usesSystemWallpaper }
    /// On battery (or in Low Power Mode) the wallpaper shows still scenes
    /// that change now and then instead of animation. On by default.
    public static var wallpaperPowerSavingOnBattery: Bool {
        get { storedBool("SnoopyWallpaperPowerSavingOnBattery", default: true) }
        set { defaults.set(newValue, forKey: "SnoopyWallpaperPowerSavingOnBattery") }
    }
    private static let hardwareHasInternalBattery: Bool = {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return true }
        return includesInternalBattery(sources.compactMap {
            IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any]
        })
    }()
    public static var hasInternalBattery: Bool {
        if let assumed = ProcessInfo.processInfo.environment["SNOOPY_ASSUME_INTERNAL_BATTERY"] { return assumed == "1" }
        return hardwareHasInternalBattery
    }
    static func includesInternalBattery(_ powerSources: [[String: Any]]) -> Bool {
        powerSources.contains { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }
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
            if let value = storedValue(forKey: weatherEnabledKey) {
                if let string = value as? String { return (string as NSString).boolValue }
                return (value as? NSNumber)?.boolValue ?? false
            }
            return !(storedString(cityNameKey) ?? "").isEmpty
        }
        set { defaults.set(newValue, forKey: weatherEnabledKey) }
    }
    public static var weatherAutoLocation: Bool {
        get {
            if let value = storedValue(forKey: "SnoopyWeatherAutoLocation") {
                if let string = value as? String { return (string as NSString).boolValue }
                return (value as? NSNumber)?.boolValue ?? false
            }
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
    /// Whether the seasons are those of the southern hemisphere: where the
    /// weather is from, or by the time zone while no weather is shown.
    public static var southernHemisphere: Bool {
        SnoopyCalendarResolver.isSouthernHemisphere(latitude: weatherEnabled ? weatherLocation()?.latitude : nil)
    }
    public static func save(weatherLocation: SnoopyWeatherLocation) {
        guard weatherLocation.isValid else { return }
        saveCache(weatherLocation, file: "location.json", legacyKey: weatherLocationKey)
        // Preserve a user's manual city when automatic location changes.
        if !weatherAutoLocation { defaults.set(weatherLocation.name, forKey: cityNameKey) }
    }
    private struct CachedValue {
        let identity: FileIdentity
        let value: Any?
    }
    private static let cacheLock = NSLock()
    private static var cachedValues: [String: CachedValue] = [:]
    private static func readCache<T: Decodable>(_ file: String, legacyKey: String) -> T? {
        let url = weatherCacheDirectory.appendingPathComponent(file)
        if let identity = FileIdentity(url) {
            cacheLock.lock()
            let cached = cachedValues[url.path]
            cacheLock.unlock()
            if let cached, cached.identity == identity {
                if let value = cached.value as? T { return value }
                return (storedValue(forKey: legacyKey) as? Data).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
            }
            let value = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
            cacheLock.lock()
            if cachedValues.count > 4 { cachedValues.removeAll() }
            cachedValues[url.path] = CachedValue(identity: identity, value: value)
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
            // Write privately into a 0o600 temp file before renaming so the
            // cache file is never briefly world-readable under default umask.
            let temporary = weatherCacheDirectory.appendingPathComponent(".tmp-" + UUID().uuidString)
            let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var renamed = false
            defer {
                try? handle.close()
                if !renamed { try? FileManager.default.removeItem(at: temporary) }
            }
            try handle.write(contentsOf: data)
            guard rename(temporary.path, url.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            renamed = true
            cacheLock.lock(); cachedValues.removeValue(forKey: url.path); cacheLock.unlock()
            defaults.removeObject(forKey: legacyKey)
        } catch {
            // Older sandboxed hosts can still retain a cache in their suite.
            defaults.set(data, forKey: legacyKey)
        }
    }
}

/// Reads WallpaperAgent's private store (Index.plist) to tell what each
/// display shows. Choices are kept for all Spaces and displays, per display,
/// and per Space (its Default and its displays); displays that are no longer
/// connected keep their entries. A section holds a "Desktop" and an "Idle"
/// (screen saver) slot, or, with the screen saver set to Automatic, one
/// "Linked" slot for both.
public enum SystemWallpaperStore {
    public struct Slots {
        /// For each display, the desktop slot set or used last.
        public var desktop: [[String: Any]] = []
        /// For each display, the screen saver slot set or used last.
        public var idle: [[String: Any]] = []
    }

    /// The slots in use on `displays` (display UUIDs). The section that
    /// applies is not recorded, so the slot set or used most recently counts.
    public static func activeSlots(store: [String: Any], displays: [String]) -> Slots {
        let wanted = Set(displays.map { $0.uppercased() })
        func sections(_ value: Any?) -> [String: [String: Any]] {
            (value as? [String: Any])?.compactMapValues { $0 as? [String: Any] } ?? [:]
        }
        var result = Slots()
        for display in wanted.sorted() {
            // From the most general to the most specific; a tie goes to the
            // more specific one, with deterministic key ordering across launches.
            var candidates: [[String: Any]] = []
            if let all = store["AllSpacesAndDisplays"] as? [String: Any] { candidates.append(all) }
            let globalDisplays = sections(store["Displays"])
            for key in globalDisplays.keys.sorted() where key.uppercased() == display {
                if let section = globalDisplays[key] { candidates.append(section) }
            }
            let spaces = sections(store["Spaces"])
            let sortedSpaceKeys = spaces.keys.sorted()
            for spaceKey in sortedSpaceKeys {
                if let defaults = spaces[spaceKey]?["Default"] as? [String: Any] { candidates.append(defaults) }
            }
            for spaceKey in sortedSpaceKeys {
                let spaceDisplays = sections(spaces[spaceKey]?["Displays"])
                for key in spaceDisplays.keys.sorted() where key.uppercased() == display {
                    if let section = spaceDisplays[key] { candidates.append(section) }
                }
            }
            var desktop: ([String: Any], Date)?
            var idle: ([String: Any], Date)?
            for section in candidates {
                let linked = section["Type"] as? String == "linked"
                    || (section["Type"] == nil && section["Linked"] != nil)
                let slots = linked ? (section["Linked"], section["Linked"]) : (section["Desktop"], section["Idle"])
                if let slot = slots.0 as? [String: Any], newer(slot, than: desktop?.1) { desktop = (slot, date(slot)) }
                if let slot = slots.1 as? [String: Any], newer(slot, than: idle?.1) { idle = (slot, date(slot)) }
            }
            if let desktop { result.desktop.append(desktop.0) }
            if let idle { result.idle.append(idle.0) }
        }
        return result
    }

    /// The providers chosen in a slot.
    public static func providers(_ slot: [String: Any]) -> [String] {
        let choices = (slot["Content"] as? [String: Any])?["Choices"] as? [[String: Any]] ?? []
        return choices.compactMap { $0["Provider"] as? String }
    }

    private static func date(_ slot: [String: Any]) -> Date {
        max(slot["LastSet"] as? Date ?? .distantPast, slot["LastUse"] as? Date ?? .distantPast)
    }
    private static func newer(_ slot: [String: Any], than current: Date?) -> Bool {
        guard let current else { return true }
        return date(slot) >= current
    }
}
