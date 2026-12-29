import AppKit
import CoreLocation

private final class WeatherFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"current\":{\"weather_code\":0,\"is_day\":1}}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}
private final class FixtureLocationManager: CLLocationManager {
    enum Mode { case unknownThenSuccess, unknownOnly, denied }
    var mode: Mode = .unknownThenSuccess
    var calls = 0
    override var authorizationStatus: CLAuthorizationStatus { .authorizedAlways }
    override func requestWhenInUseAuthorization() { fatalError("Unexpected authorization request") }
    override func requestLocation() {
        calls += 1
        if mode == .unknownThenSuccess && calls > 1 {
            delegate?.locationManager?(self, didUpdateLocations: [CLLocation(latitude: 31, longitude: 121)])
        } else {
            let code = mode == .denied ? CLError.denied.rawValue : CLError.locationUnknown.rawValue
            delegate?.locationManager?(self, didFailWithError: NSError(domain: kCLErrorDomain, code: code))
        }
    }
    override func stopUpdatingLocation() { }
}
/// Compile with SnoopyTVCore sources and App/WeatherRuntime.swift. All location
/// and weather responses are fixtures; production credentials are never read.
/// Requires isolated SNOOPY_PREFERENCES_SUITE and SNOOPY_WEATHER_CACHE_ROOT.
@main struct WeatherLocationSmoke {
    @MainActor static func main() async throws {
        let environment = ProcessInfo.processInfo.environment
        let productionCache = AssetPackSupport.userHomeURL.appendingPathComponent("Library/Application Support/Snoopy/Weather").standardizedFileURL
        guard CommandLine.arguments.count == 2,
              let suite = environment["SNOOPY_PREFERENCES_SUITE"], !suite.isEmpty,
              suite != "com.dingdangnao.snoopy.shared",
              let cacheRoot = environment["SNOOPY_WEATHER_CACHE_ROOT"], !cacheRoot.isEmpty,
              URL(fileURLWithPath: cacheRoot).standardizedFileURL != productionCache else {
            throw NSError(domain: "WeatherLocationSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "usage: SNOOPY_PREFERENCES_SUITE=<isolated-suite> SNOOPY_WEATHER_CACHE_ROOT=<isolated-directory> WeatherLocationSmoke /path/to/result.json"])
        }
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        var passed: [String] = []
        SnoopyPreferences.defaults.removePersistentDomain(forName: suite)
        defer { SnoopyPreferences.defaults.removePersistentDomain(forName: suite) }
        SnoopyPreferences.weatherEnabled = true
        SnoopyPreferences.weatherAutoLocation = true
        SnoopyPreferences.weatherProvider = .openMeteo
        func location(_ age: TimeInterval = 0) -> SnoopyWeatherLocation {
            SnoopyWeatherLocation(name: "Fixture", latitude: 31, longitude: 121, obtainedAt: .now.addingTimeInterval(-age), source: "system")
        }
        var calls = 0
        var fail = false
        let runtime = WeatherRuntime(locationRequest: { interactive in
            calls += 1
            if fail { throw SnoopyWeatherError.service("定位暂不可用") }
            return location()
        }, makeSession: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [WeatherFixtureProtocol.self]
            return URLSession(configuration: config)
        })
        func wait() async throws {
            let deadline = Date().addingTimeInterval(2)
            while runtime.isRefreshing && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
            precondition(!runtime.isRefreshing, "Weather fixture timed out")
        }
        SnoopyPreferences.save(weatherLocation: location())
        runtime.setUsageActive(true, refreshIfActivated: false)
        precondition(!runtime.isRefreshing)
        runtime.refresh(force: true); try await wait()
        precondition(calls == 0 && SnoopyPreferences.weatherStatus.hasPrefix("已更新") && !SnoopyPreferences.weatherStatus.contains("缓存"))
        runtime.refresh(force: true, interactiveLocation: true); try await wait()
        precondition(calls == 1)
        runtime.refresh(force: true); try await wait()
        precondition(calls == 1 && !SnoopyPreferences.weatherStatus.contains("失败"))
        fail = true; SnoopyPreferences.save(weatherLocation: location(301))
        runtime.refresh(force: true); try await wait()
        precondition(calls == 2 && SnoopyPreferences.weatherStatus.hasPrefix("已更新") && SnoopyPreferences.weatherStatus.contains("缓存位置"))
        SnoopyPreferences.weatherEnabled = false
        runtime.refresh(force: true, interactiveLocation: true); try await wait()
        precondition(calls == 3 && SnoopyPreferences.weatherStatus == "使用缓存位置")
        // Switching from a manual city to automatic location must surface the
        // location error rather than silently reusing the manual city.
        SnoopyPreferences.weatherEnabled = true
        SnoopyPreferences.weatherAutoLocation = true
        SnoopyPreferences.save(weatherLocation: SnoopyWeatherLocation(
            name: "Manual City", latitude: 39.9, longitude: 116.4, obtainedAt: .now, source: "manual"
        ))
        runtime.refresh(force: true); try await wait()
        precondition(calls == 4 && SnoopyPreferences.weatherStatus.contains("定位暂不可用")
                     && !SnoopyPreferences.weatherStatus.contains("缓存位置"),
                     "unexpected status: \(SnoopyPreferences.weatherStatus)")
        runtime.stop()
        passed += ["fresh_cache_reuse", "explicit_location_forces", "stale_fallback_updated",
                   "activation_deduplicated", "weather_disabled_location_failure_uses_cache",
                   "manual_city_not_reused_as_auto_fallback"]
        print("fresh_cache_reuse=true explicit_location_forces=true stale_fallback_updated=true activation_deduplicated=true weather_disabled_location_failure_uses_cache=true manual_city_not_reused_as_auto_fallback=true")

        SnoopyPreferences.save(weatherLocation: location())
        let transientManager = FixtureLocationManager()
        let transient = WeatherLocationRequest(manager: transientManager, requestTimeout: 0.3, retryDelay: 0.02, locationServicesEnabled: { true })
        _ = try await transient.request(interactive: false)
        precondition(transientManager.calls == 2)
        passed.append("location_unknown_then_success")
        print("location_unknown_then_success=true")

        let timeoutManager = FixtureLocationManager(); timeoutManager.mode = .unknownOnly
        let timeout = WeatherLocationRequest(manager: timeoutManager, requestTimeout: 0.12, retryDelay: 0.02, locationServicesEnabled: { true })
        let start = Date()
        do { _ = try await timeout.request(interactive: false); preconditionFailure("Expected timeout") }
        catch { precondition(error.localizedDescription == "定位超时") }
        let elapsed = Date().timeIntervalSince(start)
        precondition(elapsed >= 0.1 && elapsed < 1 && timeoutManager.calls >= 2)
        let stoppedCalls = timeoutManager.calls
        try await Task.sleep(nanoseconds: 50_000_000)
        precondition(timeoutManager.calls == stoppedCalls)
        passed += ["location_timeout_bounded", "retries_stopped"]
        print("location_timeout_bounded=true retries_stopped=true")

        let cancelManager = FixtureLocationManager(); cancelManager.mode = .unknownOnly
        let cancelRequest = WeatherLocationRequest(manager: cancelManager, requestTimeout: 0.3, retryDelay: 0.02, locationServicesEnabled: { true })
        let task = Task { try await cancelRequest.request(interactive: false) }
        try await Task.sleep(nanoseconds: 30_000_000); task.cancel()
        do { _ = try await task.value; preconditionFailure("Expected cancellation") }
        catch is CancellationError { }
        let cancelledCalls = cancelManager.calls
        try await Task.sleep(nanoseconds: 50_000_000)
        precondition(cancelManager.calls == cancelledCalls)
        passed.append("location_cancellation_stops_retry")
        print("location_cancellation_stops_retry=true")
        let report: [String: Any] = ["status": "passed", "cases": passed,
                                     "completedAt": ISO8601DateFormatter().string(from: .now)]
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: output, options: .atomic)
        print("weather location smoke OK: \(output.path)")
    }
}
