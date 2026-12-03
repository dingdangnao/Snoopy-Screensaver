#if SNOOPY_WEATHER_FLOW_SMOKE
import AppKit
import Foundation
import Security

/// Compiled with the actual application entry point, credential CLI and bridge.
/// Only network/location are fixtures; parent/child preferences and Keychain
/// operations execute normally in an isolated namespace and application copy.
private final class CompanionWeatherFixtureProtocol: URLProtocol {
    static let lock = NSLock()
    static var weatherRequests = 0
    static var geocodeRequests = 0
    static var cancelledRequests = 0
    static var credentialGenerations: [Int] = []
    static var delayNextWeatherRequest = false
    private var delivery: DispatchWorkItem?
    private var completed = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let body: String
        var delay = false
        Self.lock.lock()
        if url.host == "geocoding-api.open-meteo.com" {
            Self.geocodeRequests += 1
            body = "{\"results\":[{\"name\":\"FixtureCity\",\"latitude\":35,\"longitude\":110,\"timezone\":\"Asia/Shanghai\"}]}"
        } else {
            Self.weatherRequests += 1
            let path = url.pathComponents
            let generation = path.contains("snoopy-flow-fixture-one") ? 1 : (path.contains("snoopy-flow-fixture-two") ? 2 : 0)
            Self.credentialGenerations.append(generation)
            delay = Self.delayNextWeatherRequest
            Self.delayNextWeatherRequest = false
            body = "{\"status\":\"ok\",\"result\":{\"realtime\":{\"status\":\"ok\",\"skycon\":\"CLEAR_DAY\"}}}"
        }
        Self.lock.unlock()
        let delivery = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.completed = true
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Data(body.utf8))
            self.client?.urlProtocolDidFinishLoading(self)
        }
        self.delivery = delivery
        DispatchQueue.global().asyncAfter(deadline: .now() + (delay ? 2.0 : 0.01), execute: delivery)
    }
    override func stopLoading() {
        delivery?.cancel()
        if !completed { Self.lock.lock(); Self.cancelledRequests += 1; Self.lock.unlock() }
    }
    static func snapshot() -> (weather: Int, geocode: Int, cancelled: Int, credentials: [Int]) {
        lock.lock(); defer { lock.unlock() }
        return (weatherRequests, geocodeRequests, cancelledRequests, credentialGenerations)
    }
    static func delayNext() { lock.lock(); delayNextWeatherRequest = true; lock.unlock() }
}

@MainActor enum CompanionWeatherFlowSmoke {
    static func run(output: URL) async throws {
        let env = ProcessInfo.processInfo.environment
        guard let service = env["SNOOPY_CREDENTIAL_SMOKE_SERVICE"], service.hasPrefix("com.dingdangnao.snoopy.credential-smoke."),
              let suite = env["SNOOPY_PREFERENCES_SUITE"], suite.hasPrefix("com.dingdangnao.snoopy.credential-smoke."),
              let cache = env["SNOOPY_WEATHER_CACHE_ROOT"], cache.hasPrefix("/private/tmp/"),
              env["SNOOPY_DISABLE_COMPANION"] != "1", SnoopyCompanionBridge.isCompanion,
              Bundle.main.bundleURL.path.contains(".tmp/") else { throw failure("isolated app, preferences and Keychain service required") }
        SnoopyPreferences.defaults.removePersistentDomain(forName: suite)
        defer {
            for _ in 0..<20 {
                var item: SecKeychainItem?
                let status = SecKeychainFindGenericPassword(nil, UInt32(service.utf8.count), service, 0, nil, nil, nil, &item)
                if status == errSecItemNotFound { break }
                if status == errSecSuccess, let item { SecKeychainItemDelete(item) } else { break }
            }
            SnoopyPreferences.defaults.removePersistentDomain(forName: suite)
            SnoopyPreferences.defaults.synchronize()
        }
        SnoopyPreferences.weatherEnabled = true
        SnoopyPreferences.weatherProvider = .caiyun
        SnoopyPreferences.weatherAutoLocation = true
        // Warm the long-lived parent's missing-key cache before a separate
        // process saves. The sentinel also makes production legacy lookup impossible.
        SnoopyPreferences.defaults.set("fixture-missing", forKey: "SnoopyCredentialAccount.caiyun")
        SnoopyPreferences.defaults.synchronize()
        do { _ = try WeatherCredentialStore.read(provider: .caiyun); throw failure("initial credential should be missing") }
        catch SnoopyWeatherError.missingKey { }
        var locationRequests = 0
        var interactiveRequests = 0
        let runtime = WeatherRuntime(locationRequest: { interactive in
            locationRequests += 1
            if interactive { interactiveRequests += 1 }
            return SnoopyWeatherLocation(name: "FixtureSystem", latitude: 31, longitude: 121,
                                         obtainedAt: .now, source: "system")
        }, makeSession: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [CompanionWeatherFixtureProtocol.self]
            return URLSession(configuration: config)
        })
        defer { runtime.stop() }
        runtime.setUsageActive(true, refreshIfActivated: false)
        var checks: [String] = []

        let beforeSave = SnoopyPreferences.weatherConfigurationIdentifier
        try await SnoopyCompanionBridge.storeCredential(provider: "caiyun", key: "snoopy-flow-fixture-one")
        // Simulate the settings controller committing its other drafts after
        // awaiting the actual helper child, then dispatching the refresh command.
        SnoopyPreferences.weatherEnabled = true
        SnoopyPreferences.weatherProvider = .caiyun
        SnoopyPreferences.weatherAutoLocation = true
        SnoopyPreferences.defaults.synchronize()
        try require(beforeSave != SnoopyPreferences.weatherConfigurationIdentifier, "running parent retained old credential revision")
        try require(try WeatherCredentialStore.read(provider: .caiyun) == "snoopy-flow-fixture-one", "running parent cannot read freshly saved child credential")
        checks.append("real_helper_cli_to_running_parent_keychain_read")
        SnoopyPreferences.save(weatherLocation: SnoopyWeatherLocation(name: "OldFreshCache", latitude: 30, longitude: 120,
                                                                      obtainedAt: .now, source: "system"))
        runtime.refreshFromUserRequest()
        try await wait(runtime)
        try require(SnoopyPreferences.weatherStatus.hasPrefix("已更新") && locationRequests == 1 && interactiveRequests == 1,
                    "fresh input did not locate and update in one action")
        try require(CompanionWeatherFixtureProtocol.snapshot().credentials == [1], "weather request did not use entered credential")
        checks.append("fresh_input_saved_located_and_refreshed_without_separate_save")
        runtime.refreshFromUserRequest()
        try await wait(runtime)
        try require(locationRequests == 2 && interactiveRequests == 2, "explicit refresh reused fresh cached position")
        checks.append("explicit_update_requests_current_system_location")

        CompanionWeatherFixtureProtocol.delayNext()
        let oldCount = CompanionWeatherFixtureProtocol.snapshot().weather
        runtime.refresh(force: true)
        try await until { CompanionWeatherFixtureProtocol.snapshot().weather > oldCount }
        try await SnoopyCompanionBridge.storeCredential(provider: "caiyun", key: "snoopy-flow-fixture-two")
        runtime.refreshFromUserRequest()
        try await wait(runtime)
        let replaced = CompanionWeatherFixtureProtocol.snapshot()
        try require(SnoopyPreferences.weatherStatus.hasPrefix("已更新") && replaced.credentials.last == 2 && replaced.cancelled > 0,
                    "obsolete request overrode replacement input or was not cancelled")
        checks.append("inflight_old_request_cancelled_and_new_input_used")

        let beforeManual = locationRequests
        SnoopyPreferences.weatherAutoLocation = false
        SnoopyPreferences.defaults.set("FixtureCity", forKey: SnoopyPreferences.cityNameKey)
        SnoopyPreferences.defaults.synchronize()
        runtime.refreshFromUserRequest()
        try await wait(runtime)
        let manual = CompanionWeatherFixtureProtocol.snapshot()
        try require(SnoopyPreferences.weatherStatus.hasPrefix("已更新") && locationRequests == beforeManual && manual.geocode == 1,
                    "manual city was replaced with system location")
        try require(SnoopyPreferences.weatherLocation()?.source == "manual" && SnoopyPreferences.weatherLocation()?.latitude == 35,
                    "manual city was not resolved")
        checks.append("manual_city_resolved_and_preserved")

        // Two explicit requests can arrive while the old request is cancelling.
        // The latest manual-city choice must not inherit queued auto-location.
        CompanionWeatherFixtureProtocol.delayNext()
        let beforeQueuedRequest = CompanionWeatherFixtureProtocol.snapshot().weather
        runtime.refresh(force: true)
        try await until { CompanionWeatherFixtureProtocol.snapshot().weather > beforeQueuedRequest }
        SnoopyPreferences.weatherAutoLocation = true
        runtime.refreshFromUserRequest()
        SnoopyPreferences.weatherAutoLocation = false
        SnoopyPreferences.defaults.set("FixtureCity", forKey: SnoopyPreferences.cityNameKey)
        runtime.refreshFromUserRequest()
        try await wait(runtime)
        try require(locationRequests == beforeManual && SnoopyPreferences.weatherLocation()?.source == "manual"
                    && SnoopyPreferences.weatherStatus.hasPrefix("已更新"), "queued auto-location overrode latest manual city")
        checks.append("queued_refresh_uses_latest_manual_location_choice")
        try require(!CompanionWeatherFixtureProtocol.snapshot().credentials.contains(0), "request contained an unexpected credential")
        checks.append("all_network_and_location_requests_use_fixtures")
        let report: [String: Any] = ["passed": true, "checks": checks, "credentialValuesPrinted": false,
                                    "realUserPreferencesModified": false, "realUserCredentialsRead": false,
                                    "weatherRequests": CompanionWeatherFixtureProtocol.snapshot().weather, "geocodeRequests": CompanionWeatherFixtureProtocol.snapshot().geocode,
                                    "systemLocationRequests": locationRequests, "isolatedHelperCLIUsed": true]
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: output)
        print("weather flow smoke passed: \(checks.count) checks")
    }
    private static func wait(_ runtime: WeatherRuntime) async throws { try await until { !runtime.isRefreshing } }
    private static func until(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !predicate(), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        try require(predicate(), "weather flow timed out")
    }
    private static func require(_ value: Bool, _ message: String) throws { if !value { throw failure(message) } }
    private static func failure(_ message: String) -> Error {
        NSError(domain: "CompanionWeatherFlowSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
#endif
