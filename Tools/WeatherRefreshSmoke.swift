import AppKit
import CoreLocation
import Darwin

private final class RefreshFixtureProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var requests = 0
    static var requestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return requests
    }
    static func reset() {
        lock.lock(); defer { lock.unlock() }
        requests = 0
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.requests += 1; Self.lock.unlock()
        let body: String
        switch request.url?.host {
        case "api.open-meteo.com":
            body = #"{"current":{"weather_code":0,"is_day":1}}"#
        case "api.caiyunapp.com":
            body = #"{"status":"ok","result":{"realtime":{"status":"ok","skycon":"CLEAR_DAY"}}}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

/// Compile with SnoopyTVCore sources and App/WeatherRuntime.swift. Real timers,
/// cache persistence and a second process's flock are exercised; all network,
/// location and credential reads are fixtures. Production credentials are never
/// read. Requires isolated SNOOPY_PREFERENCES_SUITE / SNOOPY_WEATHER_CACHE_ROOT.
@main
enum WeatherRefreshSmoke {
    @MainActor static func main() throws {
        try validateIsolation()
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--hold-lock" {
            try holdLock(ready: URL(fileURLWithPath: CommandLine.arguments[2]),
                         release: URL(fileURLWithPath: CommandLine.arguments[3]))
            return
        }
        guard CommandLine.arguments.count == 2 else { throw failure("Expected /path/to/result.json") }
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        var exitCode: Int32 = 0
        Task { @MainActor in
            do {
                let cases = try await run()
                let report: [String: Any] = ["status": "passed", "cases": cases,
                    "completedAt": ISO8601DateFormatter().string(from: .now),
                    "productionCredentialsRead": false, "realNetworkUsed": false]
                try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                    .write(to: output, options: .atomic)
                print("weather refresh smoke OK: \(output.path)")
            } catch {
                exitCode = 1
                FileHandle.standardError.write(Data("WeatherRefreshSmoke: \(error.localizedDescription)\n".utf8))
            }
            CFRunLoopStop(CFRunLoopGetMain())
        }
        // A real run loop is essential: this harness must prove Timer fires,
        // rather than merely inspecting a recorded future date.
        CFRunLoopRun()
        exit(exitCode)
    }

    @MainActor private static func run() async throws -> [String] {
        let suite = SnoopyPreferences.suiteName
        defer {
            SnoopyPreferences.defaults.removePersistentDomain(forName: suite)
            SnoopyPreferences.defaults.synchronize()
        }
        var passed: [String] = []

        try reset()
        seedSnapshot(fetchedAt: .now.addingTimeInterval(-4 * 86400))
        let stale = runtime()
        defer { stale.stop() }
        let startedAt = Date()
        stale.start(); stale.setUsageActive(true)
        try await wait("stale cache startup refresh") { RefreshFixtureProtocol.requestCount == 1 && !stale.isRefreshing }
        try require((SnoopyPreferences.weatherSnapshot()?.fetchedAt ?? .distantPast) >= startedAt,
                    "startup did not replace the stale cache")
        try require(SnoopyPreferences.weatherStatus.hasPrefix("已更新"), "startup did not report success")
        stale.stop()
        passed.append("stale_cache_startup_refresh")

        try reset()
        seedSnapshot(fetchedAt: .now.addingTimeInterval(-3600 + 0.2))
        let scheduled = runtime()
        defer { scheduled.stop() }
        scheduled.start(); scheduled.setUsageActive(true)
        try require(RefreshFixtureProtocol.requestCount == 0 && !scheduled.isRefreshing,
                    "fresh cache caused an immediate fetch")
        try require(scheduled.nextRefreshAt != nil, "fresh cache did not arm a timer")
        try await wait("fresh cache timer fires") { RefreshFixtureProtocol.requestCount == 1 && !scheduled.isRefreshing }
        try require((scheduled.nextRefreshAt?.timeIntervalSinceNow ?? 0) > 3590,
                    "successful timer refresh did not schedule the next hour")
        scheduled.stop()
        passed.append("fresh_cache_timer_fires_and_rearms")

        try reset()
        seedSnapshot(fetchedAt: .now.addingTimeInterval(-3600 + 0.15))
        let activation = runtime()
        defer { activation.stop() }
        activation.start(); activation.setUsageActive(true); activation.setUsageActive(false)
        try require(!activation.isUsageActive && activation.nextRefreshAt == nil, "deactivation retained its timer")
        try await Task.sleep(nanoseconds: 250_000_000)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(nanoseconds: 60_000_000)
        try require(RefreshFixtureProtocol.requestCount == 0, "inactive runtime fetched weather")
        activation.setUsageActive(true)
        try await wait("reactivation refreshes expired cache") { RefreshFixtureProtocol.requestCount == 1 && !activation.isRefreshing }
        activation.stop()
        passed += ["inactive_timer_and_wake_do_not_fetch", "reactivation_refreshes_expired_cache"]

        try reset()
        seedSnapshot(fetchedAt: .now)
        let wake = runtime()
        defer { wake.stop() }
        wake.start(); wake.setUsageActive(true)
        try require(RefreshFixtureProtocol.requestCount == 0, "wake test began with an unexpected fetch")
        seedSnapshot(fetchedAt: .now.addingTimeInterval(-4 * 86400))
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await wait("wake refreshes expired cache") { RefreshFixtureProtocol.requestCount == 1 && !wake.isRefreshing }
        wake.stop()
        passed.append("wake_refreshes_expired_cache")

        try reset()
        seedSnapshot(fetchedAt: .now.addingTimeInterval(-4 * 86400))
        let ready = SnoopyPreferences.weatherCacheDirectory.appendingPathComponent("lock-holder.ready")
        let release = SnoopyPreferences.weatherCacheDirectory.appendingPathComponent("lock-holder.release")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        child.arguments = ["--hold-lock", ready.path, release.path]
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        try await wait("lock holder starts") { FileManager.default.fileExists(atPath: ready.path) }
        let locked = runtime()
        defer { locked.stop() }
        locked.start(); locked.setUsageActive(true)
        try require(!locked.isRefreshing && locked.nextRefreshAt != nil, "lock contention did not schedule a retry")
        try await Task.sleep(nanoseconds: 160_000_000)
        try require(RefreshFixtureProtocol.requestCount == 0, "weather fetched while another process held the lock")
        try Data().write(to: release)
        try await wait("lock holder releases") { !child.isRunning }
        try require(child.terminationStatus == 0, "lock holder failed")
        try await wait("automatic retry after lock release") { RefreshFixtureProtocol.requestCount == 1 && !locked.isRefreshing }
        locked.stop()
        passed.append("cross_process_lock_retries_after_release")

        try reset(provider: .caiyun)
        seedSnapshot(fetchedAt: .now.addingTimeInterval(-4 * 86400))
        var credentialAttempts = 0
        let credential = runtime(credentialRead: { _ in
            credentialAttempts += 1
            if credentialAttempts == 1 { throw SnoopyWeatherError.credentialAccess(status: -25308) }
            return "snoopy-fixture-only-key"
        })
        defer { credential.stop() }
        credential.start(); credential.setUsageActive(true)
        try await wait("credential access fails once") { credentialAttempts == 1 && !credential.isRefreshing }
        try require(RefreshFixtureProtocol.requestCount == 0, "failed credentials reached the network")
        try require(credential.nextRefreshAt != nil
                    && SnoopyPreferences.defaults.string(forKey: "SnoopyWeatherSuspendedConfiguration") == nil,
                    "temporary credential access failure permanently suspended refresh")
        try await wait("automatic credential recovery", timeout: 6) {
            credentialAttempts >= 2 && RefreshFixtureProtocol.requestCount == 1 && !credential.isRefreshing
        }
        try require(SnoopyPreferences.weatherStatus.hasPrefix("已更新"), "credential retry did not recover")
        credential.stop()
        passed.append("credential_access_automatically_retries_and_recovers")

        try reset(provider: .caiyun)
        seedSnapshot(fetchedAt: .now.addingTimeInterval(-4 * 86400))
        SnoopyPreferences.defaults.set(SnoopyPreferences.weatherConfigurationIdentifier, forKey: "SnoopyWeatherSuspendedConfiguration")
        SnoopyPreferences.weatherStatus = "\(SnoopyPreferences.weatherProvider.title) · 请在设置中重新保存 API Key"
        SnoopyPreferences.defaults.synchronize()
        let legacy = runtime()
        defer { legacy.stop() }
        legacy.start(); legacy.setUsageActive(true)
        try await wait("legacy credential suspension recovers") { RefreshFixtureProtocol.requestCount == 1 && !legacy.isRefreshing }
        try require(SnoopyPreferences.defaults.string(forKey: "SnoopyWeatherSuspendedConfiguration") == nil,
                    "legacy credential suspension remained persisted")
        legacy.stop()
        passed.append("legacy_credential_suspension_recovers")

        try reset(provider: .caiyun)
        seedSnapshot(fetchedAt: .now.addingTimeInterval(-4 * 86400))
        let missingKey = runtime(credentialRead: { _ in throw SnoopyWeatherError.missingKey })
        defer { missingKey.stop() }
        missingKey.start(); missingKey.setUsageActive(true)
        try await wait("missing key remains suspended") { !missingKey.isRefreshing }
        try require(RefreshFixtureProtocol.requestCount == 0 && missingKey.nextRefreshAt == nil
                    && SnoopyPreferences.defaults.string(forKey: "SnoopyWeatherSuspendedConfiguration") == SnoopyPreferences.weatherConfigurationIdentifier,
                    "missing key should wait for a configuration change")
        missingKey.stop()
        passed.append("missing_key_waits_for_configuration_change")

        for name in passed { print("\(name)=true") }
        return passed
    }

    @MainActor private static func runtime(credentialRead: ((SnoopyWeatherProvider) throws -> String)? = nil) -> WeatherRuntime {
        WeatherRuntime(locationRequest: { _ in throw failure("Fixture should reuse its current system location") },
                       makeSession: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [RefreshFixtureProtocol.self]
            return URLSession(configuration: configuration)
        }, minimumRefreshDelay: 0.03, retryDelayScale: 0.001,
                       credentialRead: credentialRead ?? { $0.requiresKey ? "snoopy-fixture-only-key" : "" })
    }

    private static func reset(provider: SnoopyWeatherProvider = .openMeteo) throws {
        SnoopyPreferences.defaults.removePersistentDomain(forName: SnoopyPreferences.suiteName)
        for name in ["weather.json", "location.json", "lock-holder.ready", "lock-holder.release"] {
            let file = SnoopyPreferences.weatherCacheDirectory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
        SnoopyPreferences.weatherEnabled = true
        SnoopyPreferences.weatherAutoLocation = true
        SnoopyPreferences.weatherRefreshHours = 1
        SnoopyPreferences.weatherProvider = provider
        SnoopyPreferences.save(weatherLocation: SnoopyWeatherLocation(name: "Fixture", latitude: 31, longitude: 121,
            timeZoneIdentifier: "Asia/Shanghai", obtainedAt: .now, source: "system"))
        SnoopyPreferences.defaults.synchronize()
        RefreshFixtureProtocol.reset()
    }

    private static func seedSnapshot(fetchedAt: Date) {
        let location = SnoopyPreferences.weatherLocation()!
        SnoopyPreferences.save(weatherSnapshot: SnoopyWeatherSnapshot(conditions: ["clear"], observedAt: fetchedAt,
            expiresAt: fetchedAt.addingTimeInterval(3600), source: SnoopyPreferences.weatherProvider.title,
            locationName: location.name, fetchedAt: fetchedAt, provider: SnoopyPreferences.weatherProvider,
            locationIdentifier: location.identifier, configurationIdentifier: SnoopyPreferences.weatherConfigurationIdentifier))
    }

    @MainActor private static func wait(_ description: String, timeout: TimeInterval = 3, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        try require(condition(), "Timed out: \(description)")
    }

    private static func validateIsolation() throws {
        let environment = ProcessInfo.processInfo.environment
        let productionCache = AssetPackSupport.userHomeURL.appendingPathComponent("Library/Application Support/Snoopy/Weather")
            .standardizedFileURL.resolvingSymlinksInPath()
        guard let suite = environment["SNOOPY_PREFERENCES_SUITE"],
              suite.hasPrefix("com.dingdangnao.snoopy.weather-refresh-smoke."),
              let path = environment["SNOOPY_WEATHER_CACHE_ROOT"], !path.isEmpty,
              URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath() != productionCache else {
            throw failure("Use an isolated com.dingdangnao.snoopy.weather-refresh-smoke.* suite and weather cache directory")
        }
    }

    private static func holdLock(ready: URL, release: URL) throws {
        let directory = SnoopyPreferences.weatherCacheDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(directory.appendingPathComponent("refresh.lock").path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw failure("Cannot open fixture lock") }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw failure("Cannot hold fixture lock") }
        defer { flock(descriptor, LOCK_UN) }
        try Data().write(to: ready)
        let deadline = Date().addingTimeInterval(8)
        while !FileManager.default.fileExists(atPath: release.path), Date() < deadline { usleep(10_000) }
        try require(FileManager.default.fileExists(atPath: release.path), "Lock holder release timed out")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw failure(message) }
    }
    private static func failure(_ message: String) -> Error {
        NSError(domain: "WeatherRefreshSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
