import AppKit
import CoreLocation
import Network
import Security
import Darwin

/// Only the companion executable touches the login Keychain. Background reads
/// explicitly fail instead of displaying an authorization dialog on the saver.
enum WeatherCredentialStore {
    #if SNOOPY_WEATHER_FLOW_SMOKE
    // Test builds exercise the real helper CLI and login Keychain in an isolated
    // namespace. This override does not exist in distributed application builds.
    private static let service: String = {
        guard let value = ProcessInfo.processInfo.environment["SNOOPY_CREDENTIAL_SMOKE_SERVICE"],
              value.hasPrefix("com.dingdangnao.snoopy.credential-smoke.") else {
            preconditionFailure("An isolated credential service is required")
        }
        return value
    }()
    #else
    private static let service = "com.dingdangnao.snoopy.weather"
    #endif

    private static func accountKey(_ provider: SnoopyWeatherProvider) -> String {
        "SnoopyCredentialAccount.\(provider.rawValue)"
    }

    private static func account(for provider: SnoopyWeatherProvider) -> String {
        SnoopyPreferences.defaults.string(forKey: accountKey(provider)) ?? provider.rawValue
    }

    private static let keychainLock = NSLock()

    // An optional namespace makes the real Keychain path testable with dummy
    // items. Application callers always use the production default service.
    static func save(provider: String, key: String, serviceName: String? = nil) throws {
        guard let value = SnoopyWeatherProvider(rawValue: provider), value.requiresKey else { return }
        let serviceName = serviceName ?? service
        let previousAccount = account(for: value)
        let data = Data(key.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        if data.isEmpty {
            try deleteItem(serviceName: serviceName, account: previousAccount)
            // An explicit empty pointer prevents falling back to a legacy item
            // after the active credential has been cleared.
            SnoopyPreferences.defaults.set("", forKey: accountKey(value))
            SnoopyPreferences.setCredentialPresent(false, for: value)
            SnoopyPreferences.defaults.synchronize()
        } else {
            // A replacement is a new item owned only by this executable. An
            // older ad-hoc build may own the previous item's ACL: never edit
            // that ACL or delete its value before a new save has succeeded.
            let newAccount = "\(provider).\(UUID().uuidString)"
            var trustedApplication: SecTrustedApplication?
            let trustStatus = SecTrustedApplicationCreateFromPath(nil, &trustedApplication)
            guard trustStatus == errSecSuccess, let trustedApplication else {
                throw SnoopyWeatherError.credentialSave(status: trustStatus)
            }
            var access: SecAccess?
            let accessStatus = SecAccessCreate("Snoopy · \(value.title)" as CFString,
                                              [trustedApplication] as CFArray, &access)
            guard accessStatus == errSecSuccess, let access else {
                throw SnoopyWeatherError.credentialSave(status: accessStatus)
            }
            let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                      kSecAttrService as String: serviceName,
                                      kSecAttrAccount as String: newAccount,
                                      kSecValueData as String: data,
                                      kSecAttrLabel as String: "Snoopy · \(value.title)",
                                      kSecAttrAccess as String: access]
            let addition = SecItemAdd(item as CFDictionary, nil)
            guard addition == errSecSuccess else { throw SnoopyWeatherError.credentialSave(status: addition) }
            do {
                guard try readItem(serviceName: serviceName, account: newAccount) == String(data: data, encoding: .utf8) else {
                    throw SnoopyWeatherError.credentialSave(status: errSecVerifyFailed)
                }
            } catch {
                // Only clean up the uncommitted item created in this call.
                try? deleteItem(serviceName: serviceName, account: newAccount)
                throw error
            }
            // The old pointer remains valid through every failing operation.
            // The pointer and presence/revision fields flush in one preferences
            // update only after the newly supplied value is proven readable.
            SnoopyPreferences.defaults.set(newAccount, forKey: accountKey(value))
            SnoopyPreferences.setCredentialPresent(true, for: value)
            SnoopyPreferences.defaults.synchronize()
            // Best-effort cleanup of the superseded Keychain item so repeated
            // key updates do not accumulate orphaned entries in login Keychain.
            if !previousAccount.isEmpty && previousAccount != newAccount {
                try? deleteItem(serviceName: serviceName, account: previousAccount)
            }
        }
    }

    static func setAvailability(_ readable: Bool, for provider: SnoopyWeatherProvider) {
        guard provider.requiresKey, SnoopyPreferences.hasCredential(for: provider) != readable else { return }
        // This is availability metadata, not a credential edit. Do not bump the
        // revision and invalidate weather requests just because the UI checked it.
        SnoopyPreferences.defaults.set(readable, forKey: "SnoopyCredentialPresent.\(provider.rawValue)")
        SnoopyPreferences.defaults.synchronize()
    }

    static func read(provider: SnoopyWeatherProvider, serviceName: String? = nil) throws -> String {
        guard provider.requiresKey else { return "" }
        SnoopyPreferences.defaults.synchronize()
        let queriedAccount = account(for: provider)
        do {
            let key = try readItem(serviceName: serviceName ?? service, account: queriedAccount)
            SnoopyPreferences.defaults.synchronize()
            if account(for: provider) == queriedAccount { setAvailability(true, for: provider) }
            return key
        } catch {
            SnoopyPreferences.defaults.synchronize()
            if account(for: provider) == queriedAccount { setAvailability(false, for: provider) }
            throw error
        }
    }

    /// Deletes every key Snoopy saved, for the uninstaller. Asking for the
    /// items' attributes, not their passwords, shows no Keychain dialog.
    static func deleteAll() {
        var accounts = Set(SnoopyWeatherProvider.allCases.flatMap { [account(for: $0), $0.rawValue] })
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecMatchLimit as String: kSecMatchLimitAll,
                                    kSecReturnAttributes as String: true]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let items = result as? [[String: Any]] {
            accounts.formUnion(items.compactMap { $0[kSecAttrAccount as String] as? String })
        }
        for account in accounts where !account.isEmpty {
            // Earlier versions could leave duplicates of one account.
            for _ in 0..<8 {
                var item: SecKeychainItem?
                guard SecKeychainFindGenericPassword(nil, UInt32(service.utf8.count), service,
                                                     UInt32(account.utf8.count), account, nil, nil, &item) == errSecSuccess,
                      let item, SecKeychainItemDelete(item) == errSecSuccess else { break }
            }
        }
        for provider in SnoopyWeatherProvider.allCases { SnoopyPreferences.defaults.removeObject(forKey: accountKey(provider)) }
    }

    private static func deleteItem(serviceName: String, account: String) throws {
        guard !account.isEmpty else { return }
        // The login Keychain returns invalid-item-reference for SecItemDelete
        // on some macOS versions. Obtain an exact legacy item reference without
        // requesting its password, then delete only that service/account pair.
        var item: SecKeychainItem?
        let lookup = SecKeychainFindGenericPassword(nil, UInt32(serviceName.utf8.count), serviceName,
                                                   UInt32(account.utf8.count), account, nil, nil, &item)
        if lookup == errSecItemNotFound { return }
        guard lookup == errSecSuccess, let item else { throw SnoopyWeatherError.credentialSave(status: lookup) }
        let deletion = SecKeychainItemDelete(item)
        guard deletion == errSecSuccess else { throw SnoopyWeatherError.credentialSave(status: deletion) }
    }

    private static func readItem(serviceName: String, account: String) throws -> String {
        guard !account.isEmpty else { throw SnoopyWeatherError.missingKey }
        // Background reads must not display authorization dialogs on a saver.
        // Serialize toggling the process-global interaction flag.
        keychainLock.lock()
        defer { keychainLock.unlock() }
        var interactionAllowed: DarwinBoolean = true
        SecKeychainGetUserInteractionAllowed(&interactionAllowed)
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(interactionAllowed.boolValue) }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: serviceName, kSecAttrAccount as String: account,
                                   kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
                                   kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else {
            if status == errSecItemNotFound { throw SnoopyWeatherError.missingKey }
            throw SnoopyWeatherError.credentialAccess(status: status)
        }
        return key
    }
}

@MainActor
final class WeatherLocationRequest: NSObject, @preconcurrency CLLocationManagerDelegate {
    private let manager: CLLocationManager
    private let requestTimeout: TimeInterval
    private let retryDelay: TimeInterval
    private let locationServicesEnabled: () -> Bool
    private let geocoder = CLGeocoder()
    private var geocodeTimeout: Task<Void, Never>?
    private var continuation: CheckedContinuation<SnoopyWeatherLocation, Error>?
    private var timeout: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var hasRequested = false
    private var isCancelled = false
    private var locatedFallback: SnoopyWeatherLocation?
    init(manager: CLLocationManager = CLLocationManager(), requestTimeout: TimeInterval = 20,
         retryDelay: TimeInterval = 1, locationServicesEnabled: @escaping () -> Bool = { CLLocationManager.locationServicesEnabled() }) {
        self.manager = manager; self.requestTimeout = requestTimeout; self.retryDelay = retryDelay
        self.locationServicesEnabled = locationServicesEnabled
        super.init(); manager.delegate = self; manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }
    deinit {
        manager.delegate = nil
    }
    func request(interactive: Bool) async throws -> SnoopyWeatherLocation {
        guard locationServicesEnabled() else { throw SnoopyWeatherError.service(LM("系统定位已关闭")) }
        let status = manager.authorizationStatus
        if status == .denied || status == .restricted { throw SnoopyWeatherError.service(LM("未获得定位权限")) }
        if status == .notDetermined && !interactive { throw SnoopyWeatherError.service(LM("请先获取系统位置")) }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                if self.isCancelled || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                if status == .notDetermined {
                    // The system prompt may be left open; give up after a
                    // while instead of holding the refresh forever.
                    waitingForPermission = true
                    startTimeoutIfNeeded(seconds: max(requestTimeout, Self.permissionTimeout))
                    manager.requestWhenInUseAuthorization()
                } else {
                    requestOnce()
                }
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.isCancelled = true
                self.finish(.failure(CancellationError()))
            }
        })
    }
    private static let permissionTimeout: TimeInterval = 120
    private var waitingForPermission = false
    private func startTimeoutIfNeeded(seconds: TimeInterval? = nil) {
        guard timeout == nil else { return }
        let limit = seconds ?? requestTimeout
        timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            if let fallback = self.locatedFallback { self.finish(.success(fallback)) }
            else { self.finish(.failure(SnoopyWeatherError.service(LM("定位超时")))) }
        }
    }
    private func requestOnce() {
        guard continuation != nil, !hasRequested else { return }
        // Permission granted: the locating itself gets the usual limit.
        // Retries keep the limit already running.
        if waitingForPermission {
            waitingForPermission = false
            timeout?.cancel(); timeout = nil
        }
        startTimeoutIfNeeded()
        hasRequested = true; manager.requestLocation()
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse: requestOnce()
        case .denied, .restricted: finish(.failure(SnoopyWeatherError.service(LM("未获得定位权限"))))
        default: break
        }
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard continuation != nil else { return }
        guard let location = locations.last(where: { $0.horizontalAccuracy >= 0 && abs($0.timestamp.timeIntervalSinceNow) < 10 * 60 }) else {
            // A one-shot request that delivered only a stale cached fix won't
            // deliver another callback on its own; schedule a retry.
            scheduleRetry()
            return
        }
        let latitude = location.coordinate.latitude, longitude = location.coordinate.longitude
        let cached = SnoopyPreferences.weatherLocation()
        let samePlace = cached.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude).distance(from: location) < 10_000 } ?? false
        let fallback = SnoopyWeatherLocation(
            name: samePlace ? cached!.name : String(format: "%.2f, %.2f", locale: Locale(identifier: "en_US_POSIX"), latitude, longitude),
            latitude: latitude, longitude: longitude,
            timeZoneIdentifier: samePlace ? cached?.timeZoneIdentifier : TimeZone.current.identifier,
            obtainedAt: .now, source: "system", language: samePlace ? cached?.language : nil
        )
        locatedFallback = fallback
        manager.stopUpdatingLocation()
        // The same place keeps its name unless the interface language changed.
        if samePlace, cached?.nameMatchesInterfaceLanguage == true { finish(.success(fallback)); return }
        guard !geocoder.isGeocoding else { return }
        // The original 20-second watchdog remains active during this optional
        // name lookup, so positioning and naming have one bounded lifetime.
        geocodeTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            self?.finish(.success(fallback))
        }
        geocoder.reverseGeocodeLocation(location, preferredLocale: SnoopyLocalization.placeNameLocale) { [weak self] placemarks, _ in
            Task { @MainActor in
                guard let self else { return }
                guard let place = placemarks?.first else { self.finish(.success(fallback)); return }
                var seen = Set<String>()
                let parts = [place.locality ?? place.administrativeArea, place.subLocality]
                    .compactMap { $0 }.filter { !$0.isEmpty && seen.insert($0).inserted }
                self.finish(.success(SnoopyWeatherLocation(
                    name: parts.isEmpty ? fallback.name : parts.joined(separator: " · "),
                    latitude: latitude, longitude: longitude,
                    timeZoneIdentifier: place.timeZone?.identifier ?? fallback.timeZoneIdentifier,
                    obtainedAt: fallback.obtainedAt, source: "system", language: SnoopyLocalization.language
                )))
            }
        }
    }

    private func scheduleRetry() {
        guard retry == nil, continuation != nil else { return }
        hasRequested = false
        retry = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(self.retryDelay * 1_000_000_000))
            guard !Task.isCancelled, self.continuation != nil else { return }
            self.retry = nil; self.requestOnce()
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard continuation != nil else { return }
        if let locatedFallback { finish(.success(locatedFallback)); return }
        let locationError = error as NSError
        if locationError.domain == kCLErrorDomain, locationError.code == CLError.locationUnknown.rawValue {
            // A one-shot request can temporarily lack a fix. Retry within the
            // original watchdog instead of immediately rejecting valid cache.
            scheduleRetry()
            return
        }
        if locationError.domain == kCLErrorDomain, locationError.code == CLError.denied.rawValue {
            finish(.failure(SnoopyWeatherError.service(LM("未获得定位权限")))); return
        }
        finish(.failure(SnoopyWeatherError.service(LM("定位暂不可用"))))
    }
    private func finish(_ result: Result<SnoopyWeatherLocation, Error>) {
        guard let continuation else { return }
        self.continuation = nil; timeout?.cancel(); timeout = nil
        retry?.cancel(); retry = nil
        geocodeTimeout?.cancel(); geocodeTimeout = nil; geocoder.cancelGeocode()
        manager.stopUpdatingLocation(); manager.delegate = nil
        continuation.resume(with: result)
    }
}

@MainActor
final class WeatherRuntime {
    var onUpdate: (() -> Void)?
    private var usageActive = false
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var nextRetry = SnoopyPreferences.defaults.object(forKey: "SnoopyWeatherRetryAfter") as? Date ?? .distantPast
    private var failureCount = 0
    private var suspendedConfiguration = SnoopyPreferences.defaults.string(forKey: "SnoopyWeatherSuspendedConfiguration")
    private var lastConfiguration = SnoopyPreferences.weatherConfigurationIdentifier
    private var pendingRefresh: (force: Bool, interactive: Bool)?
    private var lockFD: Int32 = -1
    private var workspaceObservers: [NSObjectProtocol] = []
    private var wakeDebounce: DispatchWorkItem?
    private var pathMonitor: NWPathMonitor?
    private var networkWasOffline = false
    private let locationRequest: (Bool) async throws -> SnoopyWeatherLocation
    private let makeSession: () -> URLSession
    private let credentialRead: (SnoopyWeatherProvider) throws -> String
    private let minimumRefreshDelay: TimeInterval
    private let retryDelayScale: Double
    var isRefreshing: Bool { task != nil }
    var isUsageActive: Bool { usageActive }
    var nextRefreshAt: Date? { timer?.fireDate }

    deinit {
        if lockFD >= 0 { flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1 }
    }

    init(locationRequest: ((Bool) async throws -> SnoopyWeatherLocation)? = nil, makeSession: (() -> URLSession)? = nil,
         minimumRefreshDelay: TimeInterval = 5, retryDelayScale: Double = 1,
         credentialRead: ((SnoopyWeatherProvider) throws -> String)? = nil) {
        self.locationRequest = locationRequest ?? { interactive in try await WeatherLocationRequest().request(interactive: interactive) }
        self.minimumRefreshDelay = minimumRefreshDelay
        self.retryDelayScale = retryDelayScale
        self.credentialRead = credentialRead ?? { try WeatherCredentialStore.read(provider: $0) }
        self.makeSession = makeSession ?? {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20; config.timeoutIntervalForResource = 30
            config.urlCache = nil; config.requestCachePolicy = .reloadIgnoringLocalCacheData
            return URLSession(configuration: config)
        }
    }

    func start() {
        guard workspaceObservers.isEmpty else { return }
        // Older builds permanently suspended automatic updates after any
        // Keychain access failure, including a temporarily locked login keychain.
        let accessFailure = SnoopyWeatherStatus.failed(
            SnoopyPreferences.weatherProvider, SnoopyWeatherError.credentialAccess(status: 0).localizedMessage)
        if suspendedConfiguration != nil, SnoopyPreferences.weatherStatusMessage.source == accessFailure.source {
            suspendedConfiguration = nil; nextRetry = .distantPast
            SnoopyPreferences.defaults.removeObject(forKey: "SnoopyWeatherSuspendedConfiguration")
            SnoopyPreferences.defaults.removeObject(forKey: "SnoopyWeatherRetryAfter")
            SnoopyPreferences.defaults.synchronize()
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Debounce wake refreshes so Wi-Fi has a moment to
                    // reassociate instead of burning a 5-minute offline backoff.
                    self.wakeDebounce?.cancel()
                    let work = DispatchWorkItem { [weak self] in self?.refresh() }
                    self.wakeDebounce = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
                }
            })
        }
        // Experimental: monitor network reachability so recovering from offline
        // immediately clears transient network backoff and refreshes weather.
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !satisfied {
                    self.networkWasOffline = true
                } else if self.networkWasOffline {
                    self.networkWasOffline = false
                    if self.suspendedConfiguration == nil, self.failureCount > 0 {
                        self.nextRetry = .distantPast
                        SnoopyPreferences.defaults.removeObject(forKey: "SnoopyWeatherRetryAfter")
                    }
                    self.refresh()
                }
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        pathMonitor = monitor
    }
    func stop() {
        usageActive = false; timer?.invalidate(); timer = nil
        wakeDebounce?.cancel(); wakeDebounce = nil
        pathMonitor?.cancel(); pathMonitor = nil
        pendingRefresh = nil; task?.cancel()
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceObservers.removeAll()
    }
    func setUsageActive(_ active: Bool, refreshIfActivated: Bool = true) {
        guard active != usageActive else { return }
        usageActive = active
        if active {
            if refreshIfActivated { refresh(force: false, interactiveLocation: false) }
        }
        else { timer?.invalidate(); timer = nil; pendingRefresh = nil; task?.cancel() }
    }
    private func scheduleNext() {
        timer?.invalidate(); timer = nil
        guard usageActive, SnoopyPreferences.weatherEnabled, suspendedConfiguration == nil else { return }
        let snapshot = SnoopyPreferences.weatherSnapshot().flatMap {
            $0.matches(provider: SnoopyPreferences.weatherProvider, location: SnoopyPreferences.weatherLocation(),
                       configurationIdentifier: SnoopyPreferences.weatherConfigurationIdentifier) ? $0 : nil
        }
        let due = (snapshot?.fetchedAt ?? .distantPast).addingTimeInterval(Double(SnoopyPreferences.weatherRefreshHours) * 3600)
        let delay = max(minimumRefreshDelay, max(due, nextRetry).timeIntervalSinceNow)
        let value = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.refresh(force: false, interactiveLocation: false) }
        }
        value.tolerance = min(60, delay * 0.05)
        RunLoop.main.add(value, forMode: .common); timer = value
    }
    func refreshFromUserRequest() {
        // An explicit refresh saves the user's current settings first, then
        // obtains a current system position. A manual city must stay manual.
        SnoopyPreferences.defaults.synchronize()
        SnoopyPreferences.weatherStatusMessage = SnoopyPreferences.weatherAutoLocation
            ? SnoopyWeatherStatus.locatingAndUpdating : SnoopyWeatherStatus.updating
        SnoopyPreferences.defaults.synchronize()
        onUpdate?()
        refresh(force: true, interactiveLocation: SnoopyPreferences.weatherAutoLocation)
    }

    func refresh(force: Bool = false, interactiveLocation: Bool = false) {
        SnoopyPreferences.defaults.synchronize()
        guard force || interactiveLocation || usageActive else { return }
        guard SnoopyPreferences.weatherEnabled || interactiveLocation else {
            timer?.invalidate(); timer = nil; task?.cancel(); return
        }
        let provider = SnoopyPreferences.weatherProvider
        let configuration = SnoopyPreferences.weatherConfigurationIdentifier
        let changed = configuration != lastConfiguration
        if changed || (suspendedConfiguration != nil && suspendedConfiguration != configuration) {
            lastConfiguration = configuration; suspendedConfiguration = nil; nextRetry = .distantPast; failureCount = 0
            SnoopyPreferences.defaults.removeObject(forKey: "SnoopyWeatherRetryAfter")
            SnoopyPreferences.defaults.removeObject(forKey: "SnoopyWeatherSuspendedConfiguration")
        }
        if task != nil {
            if force || interactiveLocation || changed {
                let pendingInteractive = (pendingRefresh?.interactive ?? false) && SnoopyPreferences.weatherAutoLocation
                pendingRefresh = (force || (pendingRefresh?.force ?? false), interactiveLocation || pendingInteractive)
                // Do not make an explicit save/refresh wait for an obsolete
                // credential's network or location timeout before using input.
                if force || changed { task?.cancel() }
            }
            return
        }
        if !force && !interactiveLocation {
            guard suspendedConfiguration != configuration else { return }
            guard Date() >= nextRetry else { scheduleNext(); return }
            // A place named in another language is renamed at the next refresh.
            if let snapshot = SnoopyPreferences.weatherSnapshot(), snapshot.matches(provider: provider, location: SnoopyPreferences.weatherLocation()),
               SnoopyPreferences.weatherLocation()?.nameMatchesInterfaceLanguage != false,
               snapshot.configurationIdentifier == configuration, let fetched = snapshot.fetchedAt,
               fetched.addingTimeInterval(Double(SnoopyPreferences.weatherRefreshHours) * 3600) > .now { scheduleNext(); return }
        }
        timer?.invalidate(); timer = nil
        guard acquireLock() else { nextRetry = .now.addingTimeInterval(60 * retryDelayScale); scheduleNext(); return }
        task = Task { [weak self] in
            guard let self else { return }
            var requestConfiguration = configuration
            defer {
                self.task = nil; self.releaseLock()
                if let pending = self.pendingRefresh {
                    self.pendingRefresh = nil
                    self.refresh(force: pending.force, interactiveLocation: pending.interactive)
                } else { self.scheduleNext() }
                self.onUpdate?()
            }
            do {
                SnoopyPreferences.weatherStatusMessage = SnoopyWeatherStatus.refreshing(provider)
                self.onUpdate?()
                // Missing or inaccessible credentials should fail immediately,
                // without first spending up to 20 seconds on positioning.
                var credential: String?
                if SnoopyPreferences.weatherEnabled && !interactiveLocation {
                    credential = try self.credentialRead(provider)
                    if provider == .qweather { _ = try SnoopyWeatherClient.normalizedQWeatherHost(SnoopyPreferences.qweatherHost) }
                }
                var location = SnoopyPreferences.weatherLocation()
                var locationWarning: SnoopyLocalizedMessage?
                if interactiveLocation || (SnoopyPreferences.weatherAutoLocation && location?.isRecentSystemLocation() != true) {
                    // A previously saved manual city must not be silently
                    // reused as a cached fallback after switching to
                    // automatic location (e.g. if permission is denied).
                    if SnoopyPreferences.weatherAutoLocation, location?.source == "manual" {
                        location = nil
                    }
                    do {
                        location = try await self.locationRequest(interactiveLocation)
                        guard configuration == SnoopyPreferences.weatherConfigurationIdentifier else { throw CancellationError() }
                        if let location { SnoopyPreferences.save(weatherLocation: location) }
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        guard configuration == SnoopyPreferences.weatherConfigurationIdentifier else { throw CancellationError() }
                        locationWarning = location == nil ? .describing(error) : LM("定位失败，使用缓存位置")
                    }
                } else if !SnoopyPreferences.weatherAutoLocation {
                    let city = SnoopyPreferences.defaults.string(forKey: SnoopyPreferences.cityNameKey) ?? ""
                    if location == nil || location?.source != "manual" || location?.name != city {
                        let locationSession = self.makeSession()
                        defer { locationSession.invalidateAndCancel() }
                        location = try await SnoopyWeatherClient(session: locationSession).resolve(city: city)
                        guard configuration == SnoopyPreferences.weatherConfigurationIdentifier else { throw CancellationError() }
                        if let location { SnoopyPreferences.save(weatherLocation: location) }
                    } else if let cached = location, !cached.nameMatchesInterfaceLanguage {
                        // Only the interface language changed: look the place up
                        // again by its own name. A different place of that name
                        // keeps the old name, so the lookup is not repeated.
                        let query = cached.name.components(separatedBy: " · ").first ?? cached.name
                        let locationSession = self.makeSession()
                        defer { locationSession.invalidateAndCancel() }
                        let found = try? await SnoopyWeatherClient(session: locationSession).resolve(city: query)
                        guard configuration == SnoopyPreferences.weatherConfigurationIdentifier else { throw CancellationError() }
                        let nearby = found.map {
                            CLLocation(latitude: $0.latitude, longitude: $0.longitude)
                                .distance(from: CLLocation(latitude: cached.latitude, longitude: cached.longitude)) < 25_000
                        } ?? false
                        if let found, nearby {
                            location = cached.renamed(found.name, language: SnoopyLocalization.language)
                        } else if found != nil {
                            location = cached.renamed(cached.name, language: SnoopyLocalization.language)
                        }
                        if let location, location.language == SnoopyLocalization.language {
                            SnoopyPreferences.save(weatherLocation: location)
                        }
                    }
                }
                try Task.checkCancellation()
                requestConfiguration = SnoopyPreferences.weatherConfigurationIdentifier
                guard let location else { throw SnoopyWeatherError.service(locationWarning ?? LM("请设置所在地")) }
                if !SnoopyPreferences.weatherEnabled {
                    SnoopyPreferences.weatherStatusMessage = locationWarning == nil
                        ? SnoopyWeatherStatus.locationUpdated : SnoopyWeatherStatus.usingCachedLocation
                    SnoopyPreferences.defaults.synchronize()
                    return
                }
                let key = try credential ?? self.credentialRead(provider)
                let session = self.makeSession()
                defer { session.invalidateAndCancel() }
                let snapshot = try await SnoopyWeatherClient(session: session).fetch(
                    location: location, provider: provider, apiKey: key, host: SnoopyPreferences.qweatherHost,
                    refreshHours: SnoopyPreferences.weatherRefreshHours, configurationIdentifier: requestConfiguration
                )
                try Task.checkCancellation()
                guard provider == SnoopyPreferences.weatherProvider,
                      requestConfiguration == SnoopyPreferences.weatherConfigurationIdentifier else { return }
                SnoopyPreferences.save(weatherSnapshot: snapshot)
                self.failureCount = 0; self.nextRetry = .distantPast; self.suspendedConfiguration = nil
                self.lastConfiguration = requestConfiguration
                SnoopyPreferences.weatherStatusMessage = SnoopyWeatherStatus.updated(at: .now, cachedLocation: locationWarning != nil)
            } catch is CancellationError {
                if self.pendingRefresh == nil, requestConfiguration == SnoopyPreferences.weatherConfigurationIdentifier {
                    SnoopyPreferences.weatherStatusMessage = SnoopyPreferences.weatherEnabled
                        ? SnoopyWeatherStatus.cancelled : SnoopyWeatherStatus.off
                }
            }
            catch {
                guard requestConfiguration == SnoopyPreferences.weatherConfigurationIdentifier else { return }
                self.lastConfiguration = requestConfiguration
                self.failureCount += 1
                self.suspendedConfiguration = nil
                if let error = error as? SnoopyWeatherError {
                    if error.suspendsAutomaticRefresh { self.suspendedConfiguration = requestConfiguration }
                    else if case .rateLimited = error { self.nextRetry = .now.addingTimeInterval(error.retryDelay * self.retryDelayScale) }
                    else { self.nextRetry = .now.addingTimeInterval(min(3600, error.retryDelay * pow(2, Double(min(self.failureCount - 1, 3)))) * self.retryDelayScale) }
                } else { self.nextRetry = .now.addingTimeInterval(300 * self.retryDelayScale) }
                SnoopyPreferences.weatherStatusMessage = SnoopyWeatherStatus.failed(provider, .describing(error))
            }
            SnoopyPreferences.defaults.set(self.nextRetry, forKey: "SnoopyWeatherRetryAfter")
            SnoopyPreferences.defaults.set(self.suspendedConfiguration, forKey: "SnoopyWeatherSuspendedConfiguration")
            SnoopyPreferences.defaults.synchronize()
        }
    }
    private func acquireLock() -> Bool {
        let directory = SnoopyPreferences.weatherCacheDirectory
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { return false }
        let fd = open(directory.appendingPathComponent("refresh.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return false }
        lockFD = fd; return true
    }
    private func releaseLock() {
        if lockFD >= 0 { flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1 }
    }
}
