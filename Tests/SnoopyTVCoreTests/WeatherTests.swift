import XCTest
@testable import SnoopyTVCore

final class WeatherTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-10-13T04:00:00Z")!
    private var location: SnoopyWeatherLocation {
        SnoopyWeatherLocation(name: "Test", latitude: 31.2, longitude: 121.5, timeZoneIdentifier: "Asia/Shanghai")
    }
    private func data(_ value: String) -> Data { Data(value.utf8) }

    func testFreshSystemLocationIsReusableOnlyForFiveMinutes() {
        let fresh = SnoopyWeatherLocation(name: "Test", latitude: 31.2, longitude: 121.5, obtainedAt: now, source: "system")
        XCTAssertTrue(fresh.isRecentSystemLocation(at: now))
        XCTAssertTrue(fresh.isRecentSystemLocation(at: now.addingTimeInterval(299)))
        XCTAssertFalse(fresh.isRecentSystemLocation(at: now.addingTimeInterval(300)))
        XCTAssertFalse(fresh.isRecentSystemLocation(at: now.addingTimeInterval(-1)))
        XCTAssertFalse(SnoopyWeatherLocation(name: "Manual", latitude: 31, longitude: 121, obtainedAt: now, source: "manual").isRecentSystemLocation(at: now))
        XCTAssertFalse(SnoopyWeatherLocation(name: "Legacy", latitude: 31, longitude: 121, source: "system").isRecentSystemLocation(at: now))
    }

    func testLocationMemoReloadsAfterAtomicReplacement() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SnoopyWeatherCache-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = ProcessInfo.processInfo.environment["SNOOPY_WEATHER_CACHE_ROOT"]
        setenv("SNOOPY_WEATHER_CACHE_ROOT", directory.path, 1)
        defer {
            if let old { setenv("SNOOPY_WEATHER_CACHE_ROOT", old, 1) } else { unsetenv("SNOOPY_WEATHER_CACHE_ROOT") }
            try? FileManager.default.removeItem(at: directory)
        }
        let file = directory.appendingPathComponent("location.json")
        let first = SnoopyWeatherLocation(name: "Place", latitude: 31, longitude: 120)
        let second = SnoopyWeatherLocation(name: "Place", latitude: 32, longitude: 120)
        try JSONEncoder().encode(first).write(to: file, options: .atomic)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(SnoopyPreferences.weatherLocation(), first)
        try JSONEncoder().encode(second).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: attributes[.modificationDate]!], ofItemAtPath: file.path)
        XCTAssertEqual(SnoopyPreferences.weatherLocation(), second)
    }

    /// The sandboxed saver reads the companion's settings file directly; a
    /// save by the companion (atomic replacement) must not be masked by cache.
    func testUserDomainSettingsReloadAfterCompanionSaves() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("SnoopyPrefs-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: file) }
        func save(_ values: [String: Any]) throws {
            try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
                .write(to: file, options: .atomic)
        }
        try save(["SnoopyWeatherEnabled": true, "SnoopyWeatherProvider": "caiyun"])
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(SnoopyPreferences.userDomainValues(at: file)?["SnoopyWeatherProvider"] as? String, "caiyun")
        XCTAssertEqual(SnoopyPreferences.userDomainValues(at: file)?["SnoopyWeatherEnabled"] as? Bool, true)
        try save(["SnoopyWeatherEnabled": false, "SnoopyWeatherProvider": "qweather"])
        try FileManager.default.setAttributes([.modificationDate: attributes[.modificationDate]!], ofItemAtPath: file.path)
        XCTAssertEqual(SnoopyPreferences.userDomainValues(at: file)?["SnoopyWeatherProvider"] as? String, "qweather")
        XCTAssertNil(SnoopyPreferences.userDomainValues(at: file.appendingPathExtension("missing")))
    }

    func testLegacySnapshotStillDecodes() throws {
        let value = try JSONDecoder().decode(SnoopyWeatherSnapshot.self, from: data("""
        {"conditions":["rainy"],"observedAt":1,"expiresAt":2,"previousDayConditions":[],"source":"Open-Meteo"}
        """))
        XCTAssertEqual(value.conditions, ["rainy"])
        XCTAssertNil(value.todayForecast)
        XCTAssertNil(value.provider)
    }
    func testCurrentThenMatchingForecastThenExpired() {
        let forecast = SnoopyWeatherForecast(startsAt: now.addingTimeInterval(3600), endsAt: now.addingTimeInterval(7200), conditions: ["rainy"])
        let snapshot = SnoopyWeatherSnapshot(conditions: ["clear"], observedAt: now, expiresAt: now.addingTimeInterval(3600), todayForecast: [forecast])
        XCTAssertEqual(snapshot.schedulingConditions(at: now), ["clear"])
        XCTAssertEqual(snapshot.schedulingConditions(at: now.addingTimeInterval(3601)), ["rainy"])
        XCTAssertEqual(snapshot.schedulingConditions(at: now.addingTimeInterval(24 * 3600)), [])
    }
    func testOpenMeteoCurrentAndHourlyAreKeptSeparate() throws {
        let snapshot = try SnoopyWeatherClient.decode(provider: .openMeteo, current: data("""
        {"timezone":"Asia/Shanghai","current":{"time":"2026-10-13T12:00","weather_code":0,"wind_speed_10m":0,"is_day":1},"daily":{"sunrise":["2026-10-13T06:00"],"sunset":["2026-10-13T18:00"],"weather_code":[63]},"hourly":{"time":["2026-10-13T13:00","2026-10-14T00:00"],"weather_code":[63,71],"wind_speed_10m":[0,0],"is_day":[1,0]}}
        """), location: location, refreshHours: 3, now: now)
        XCTAssertEqual(snapshot.conditions, ["clear", "sunny"])
        XCTAssertEqual(snapshot.todayForecast?.count, 1)
        XCTAssertEqual(snapshot.todayForecast?.first?.conditions, ["rainy"])
        XCTAssertEqual(snapshot.expiresAt.timeIntervalSince(now), 10800)
        XCTAssertNotNil(snapshot.sunrise)
    }
    func testCaiyunCurrentAndDaily() throws {
        let snapshot = try SnoopyWeatherClient.decode(provider: .caiyun, current: data("""
        {"status":"ok","timezone":"Asia/Shanghai","result":{"realtime":{"status":"ok","skycon":"LIGHT_RAIN","wind":{"speed":30}},"daily":{"astro":[{"date":"2026-10-13T00:00+08:00","sunrise":{"time":"06:00"},"sunset":{"time":"18:00"}}],"skycon":[{"date":"2026-10-13T00:00+08:00","value":"CLOUDY"}]}}}
        """), location: location, now: now)
        XCTAssertEqual(snapshot.conditions, ["rainy", "windy"])
        XCTAssertEqual(snapshot.todayForecast?.first?.conditions, ["cloudy"])
        XCTAssertNotNil(snapshot.sunset)
    }
    func testQWeatherV1AndDayNight() throws {
        let snapshot = try SnoopyWeatherClient.decode(provider: .qweather, current: data("""
        {"condition":{"code":"302"},"wind":{"speed":{"value":9,"unit":"m/s"}}}
        """), forecast: data("""
        {"days":[{"forecastStartTime":"2026-10-13T00:00+08:00","forecastEndTime":"2026-10-14T00:00+08:00","astro":{"sunrise":"2026-10-13T06:00+08:00","sunset":"2026-10-13T18:00+08:00"},"daytime":{"forecastStartTime":"2026-10-13T07:00+08:00","forecastEndTime":"2026-10-13T19:00+08:00","condition":{"code":"100"}},"nighttime":{"forecastStartTime":"2026-10-13T19:00+08:00","forecastEndTime":"2026-10-14T07:00+08:00","condition":{"code":"150"}}}]}
        """), location: location, now: now)
        XCTAssertEqual(snapshot.conditions, ["stormy", "windy"])
        XCTAssertEqual(snapshot.todayForecast?.count, 2)
        XCTAssertEqual(snapshot.todayForecast?.last?.endsAt, ISO8601DateFormatter().date(from: "2026-10-13T16:00:00Z"))
    }
    func testOpenWeatherFiltersForecastByLocationDay() throws {
        let stamp = now.timeIntervalSince1970
        let snapshot = try SnoopyWeatherClient.decode(provider: .openWeather, current: data("""
        {"dt":\(stamp),"timezone":28800,"weather":[{"id":600,"icon":"13d"}],"wind":{"speed":1},"sys":{"sunrise":\(stamp-21600),"sunset":\(stamp+21600)}}
        """), forecast: data("""
        {"city":{"timezone":28800},"list":[{"dt":\(stamp+10800),"weather":[{"id":800,"icon":"01d"}]},{"dt":\(stamp+86400),"weather":[{"id":501,"icon":"10d"}]}]}
        """), location: location, now: now)
        XCTAssertEqual(snapshot.conditions, ["snowy"])
        XCTAssertEqual(snapshot.todayForecast?.count, 1)
        XCTAssertEqual(snapshot.todayForecast?.first?.conditions, ["clear", "sunny"])
    }
    func testHostValidationPreventsCredentialsGoingToAnotherServer() throws {
        XCTAssertEqual(try SnoopyWeatherClient.normalizedQWeatherHost("https://abc.qweatherapi.com/"), "abc.qweatherapi.com")
        for host in ["http://abc.qweatherapi.com", "abc.qweatherapi.com.attacker.test", "https://user:pass@abc.qweatherapi.com", "abc.qweatherapi.com/path", "abc.qweatherapi.com?key=x"] {
            XCTAssertThrowsError(try SnoopyWeatherClient.normalizedQWeatherHost(host), host)
        }
    }
    func testConditionMappingsAndUnits() {
        XCTAssertEqual(SnoopyWeatherConditionMapper.openWeather(511), ["icy", "rainy"])
        XCTAssertEqual(SnoopyWeatherConditionMapper.openWeather(800, isDay: false), ["clear"])
        XCTAssertEqual(SnoopyWeatherConditionMapper.qweather(100, windMetersPerSecond: 9), ["clear", "sunny", "windy"])
        XCTAssertEqual(SnoopyWeatherConditionMapper.caiyun("PARTLY_CLOUDY_NIGHT"), ["cloudy"])
        XCTAssertEqual(SnoopyWeatherConditionMapper.caiyun("CLEAR_NIGHT"), ["clear"])
    }
    func testInvalidProviderPayloadAndCoordinatesFail() throws {
        XCTAssertThrowsError(try SnoopyWeatherClient.decode(provider: .caiyun, current: data("{\"status\":\"failed\",\"error\":\"secret\"}"), location: location))
        XCTAssertThrowsError(try SnoopyWeatherClient.decode(provider: .qweather, current: data("{}"), location: location))
        XCTAssertFalse(SnoopyWeatherLocation(name: "bad", latitude: .nan, longitude: 180).isValid)
        XCTAssertFalse(SnoopyWeatherLocation(name: "bad", latitude: 91, longitude: 181).isValid)
    }
    func testAllRefreshChoicesAndInvalidDefault() throws {
        for hours in [1, 3, 5, 8, 12, 7] {
            let snapshot = try SnoopyWeatherClient.decode(provider: .openMeteo, current: data("{\"current\":{\"weather_code\":0,\"is_day\":1}}"), location: location, refreshHours: hours, now: now)
            XCTAssertEqual(snapshot.expiresAt.timeIntervalSince(now), Double(hours == 7 ? 1 : hours) * 3600)
        }
    }
}

private final class WeatherURLProtocol: URLProtocol {
    static var responder: ((URLRequest) throws -> (Int, [String: String], Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, headers, data) = try Self.responder!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}

final class WeatherHTTPTests: XCTestCase {
    private func client() -> SnoopyWeatherClient {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [WeatherURLProtocol.self]
        return SnoopyWeatherClient(session: URLSession(configuration: config))
    }
    private var location: SnoopyWeatherLocation { SnoopyWeatherLocation(name: "Test", latitude: 31.2, longitude: 121.5) }
    override func tearDown() { WeatherURLProtocol.responder = nil; super.tearDown() }
    func testRateLimitHonorsRetryAfter() async throws {
        WeatherURLProtocol.responder = { _ in (429, ["Retry-After": "7200"], Data()) }
        do { _ = try await client().fetch(location: location); XCTFail("Expected rate limit") }
        catch let error as SnoopyWeatherError { XCTAssertEqual(error.retryDelay, 7200) }
    }
    func testAuthenticationErrorDoesNotEchoBodyOrSecret() async throws {
        WeatherURLProtocol.responder = { _ in (401, [:], Data("private-api-key".utf8)) }
        do { _ = try await client().fetch(location: location, provider: .caiyun, apiKey: "private-api-key"); XCTFail("Expected authorization failure") }
        catch let error as SnoopyWeatherError {
            XCTAssertEqual(error.localizedDescription, "API 凭据无效（HTTP 401）")
            XCTAssertFalse(error.localizedDescription.contains("private-api-key"))
            XCTAssertTrue(error.suspendsAutomaticRefresh)
        }
    }
    func testCaiyunInvalidTokenUsesHTTP400AndSuspendsRetry() async throws {
        WeatherURLProtocol.responder = { _ in (400, [:], Data("{\"error\":\"token is invalid: private-api-key\"}".utf8)) }
        do { _ = try await client().fetch(location: location, provider: .caiyun, apiKey: "private-api-key"); XCTFail("Expected rejected token") }
        catch let error as SnoopyWeatherError {
            XCTAssertEqual(error.localizedDescription, "API 凭据无效（HTTP 400）")
            XCTAssertTrue(error.suspendsAutomaticRefresh)
            XCTAssertFalse(error.localizedDescription.contains("private-api-key"))
        }
    }
    func testCaiyunCombinedForecastRequestsCompatibleDayAndHourCounts() async throws {
        WeatherURLProtocol.responder = { request in
            let query = Dictionary(uniqueKeysWithValues: URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") })
            let days = Int(query["dailysteps"] ?? "") ?? 0
            let hours = Int(query["hourlysteps"] ?? "") ?? 0
            guard days == 1, hours == 24 else {
                return (422, [:], Data("{\"status\":\"failed\",\"error\":\"dailysteps and hourlysteps parameters error\"}".utf8))
            }
            return (200, [:], Data("{\"status\":\"ok\",\"result\":{\"realtime\":{\"status\":\"ok\",\"skycon\":\"CLEAR_DAY\"}}}".utf8))
        }
        let snapshot = try await client().fetch(location: location, provider: .caiyun, apiKey: "fixture-key")
        XCTAssertEqual(snapshot.conditions, ["clear", "sunny"])
    }
    func testCaiyunAcceptsBase64PaddedToken() async throws {
        WeatherURLProtocol.responder = { request in
            guard request.url?.path.hasPrefix("/v2.6/Zml4dHVyZQ==/") == true else { return (400, [:], Data()) }
            return (200, [:], Data("{\"status\":\"ok\",\"result\":{\"realtime\":{\"status\":\"ok\",\"skycon\":\"CLEAR_DAY\"}}}".utf8))
        }
        let snapshot = try await client().fetch(location: location, provider: .caiyun, apiKey: "Zml4dHVyZQ==")
        XCTAssertEqual(snapshot.conditions, ["clear", "sunny"])
    }
    func testCaiyunRejectsTokenThatWouldLeaveThePath() async throws {
        WeatherURLProtocol.responder = { _ in (200, [:], Data()) }
        for token in ["a/b", "a?b", "a#b", "a%2Fb"] {
            do { _ = try await client().fetch(location: location, provider: .caiyun, apiKey: token); XCTFail("Expected \(token) to be rejected") }
            catch let error as SnoopyWeatherError { guard case .authorization = error else { return XCTFail("\(error)") } }
        }
    }
    func testQWeatherHostFailureShowsOnlyKnownReason() async throws {
        WeatherURLProtocol.responder = { _ in
            (403, [:], Data("{\"error\":{\"type\":\"https://dev.qweather.com/docs/resource/error-code/#invalid-host\",\"detail\":\"private-api-key\"}}".utf8))
        }
        do { _ = try await client().fetch(location: location, provider: .qweather, apiKey: "private-api-key", host: "h2a9cf3mhs.xy.qweatherapi.com"); XCTFail("Expected host rejection") }
        catch let error as SnoopyWeatherError {
            XCTAssertEqual(error.localizedDescription, "和风 API Host 不匹配（HTTP 403）")
            XCTAssertTrue(error.suspendsAutomaticRefresh)
            XCTAssertFalse(error.localizedDescription.contains("private-api-key"))
        }
    }
    func testServerFailureRemainsRetryable() async throws {
        WeatherURLProtocol.responder = { _ in (503, [:], Data("private-api-key".utf8)) }
        do { _ = try await client().fetch(location: location); XCTFail("Expected service failure") }
        catch let error as SnoopyWeatherError {
            XCTAssertEqual(error.localizedDescription, "天气服务暂不可用（HTTP 503）")
            XCTAssertFalse(error.suspendsAutomaticRefresh)
        }
    }
    func testTLSFailureDoesNotMasqueradeAsInvalidKeyOrExposeURL() async throws {
        WeatherURLProtocol.responder = { _ in
            throw URLError(.secureConnectionFailed, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://api.caiyunapp.com/v2.6/private-api-key/weather"])
        }
        do { _ = try await client().fetch(location: location); XCTFail("Expected TLS failure") }
        catch let error as SnoopyWeatherError {
            XCTAssertEqual(error.localizedDescription, "天气服务安全连接失败")
            XCTAssertFalse(error.localizedDescription.contains("private-api-key"))
            XCTAssertFalse(error.suspendsAutomaticRefresh)
        }
    }
    func testQWeatherUsesDedicatedHostAndHeader() async throws {
        WeatherURLProtocol.responder = { request in
            XCTAssertEqual(request.url?.host, "test.qweatherapi.com")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-QW-Api-Key"), "fixture-key")
            XCTAssertFalse(request.url!.absoluteString.contains("fixture-key"))
            let payload = request.url!.path.contains("/current/") ? "{\"condition\":{\"code\":\"100\"}}" : "{\"days\":[]}"
            return (200, [:], Data(payload.utf8))
        }
        let snapshot = try await client().fetch(location: location, provider: .qweather, apiKey: "fixture-key", host: "test.qweatherapi.com")
        XCTAssertEqual(snapshot.provider, .qweather)
    }
    func testSnapshotDoesNotMatchDifferentProviderOrPlace() {
        let snapshot = SnoopyWeatherSnapshot(conditions: ["rainy"], provider: .caiyun, locationIdentifier: location.identifier)
        XCTAssertTrue(snapshot.matches(provider: .caiyun, location: location))
        XCTAssertFalse(snapshot.matches(provider: .qweather, location: location))
        XCTAssertFalse(snapshot.matches(provider: .caiyun, location: SnoopyWeatherLocation(name: "Elsewhere", latitude: 40, longitude: 110)))
    }
    func testLongRefreshIntervalDoesNotExtendCurrentObservation() {
        let start = Date()
        let snapshot = SnoopyWeatherSnapshot(conditions: ["rainy"], observedAt: start, expiresAt: start.addingTimeInterval(12 * 3600))
        XCTAssertEqual(snapshot.schedulingConditions(at: start.addingTimeInterval(3599)), ["rainy"])
        XCTAssertEqual(snapshot.schedulingConditions(at: start.addingTimeInterval(3600)), [])
    }

    func testPlaceNamesFollowTheInterfaceLanguage() throws {
        // A place saved before names followed the interface has no language.
        let legacy = try JSONDecoder().decode(SnoopyWeatherLocation.self, from: Data(
            #"{"name":"上海市 · 浦东新区","latitude":31.23,"longitude":121.5,"source":"system"}"#.utf8))
        XCTAssertNil(legacy.language)
        XCTAssertFalse(legacy.nameMatchesInterfaceLanguage)
        let renamed = legacy.renamed("Shanghai · Pudong", language: SnoopyLocalization.language)
        XCTAssertTrue(renamed.nameMatchesInterfaceLanguage)
        XCTAssertEqual(renamed.identifier, legacy.identifier, "renaming must keep the cached weather")
        XCTAssertEqual(renamed.source, "system")
        let decoded = try JSONDecoder().decode(SnoopyWeatherLocation.self, from: JSONEncoder().encode(renamed))
        XCTAssertEqual(decoded, renamed)
        // Open-Meteo's place search has one Chinese; macOS gets the language itself.
        XCTAssertEqual(SnoopyLocalization.placeSearchLanguage,
                       SnoopyLocalization.language.hasPrefix("zh") ? "zh" : SnoopyLocalization.language)
        XCTAssertEqual(SnoopyLocalization.placeNameLocale.identifier, SnoopyLocalization.language)
    }

    func testShortNameKeepsTheMostSpecificPart() {
        func place(_ name: String, _ source: String?) -> String {
            SnoopyWeatherLocation(name: name, latitude: 31.2, longitude: 121.5, source: source).shortName
        }
        // Located: "City · District"; the district is shown, as macOS names them.
        XCTAssertEqual(place("上海市 · 浦东新区", "system"), "浦东新区")
        XCTAssertEqual(place("纽约 · 曼哈顿", "system"), "曼哈顿")
        XCTAssertEqual(place("港区 · 六本木", "system"), "六本木")
        XCTAssertEqual(place("London · City of Westminster", "system"), "City of Westminster")
        XCTAssertEqual(place("首尔特别市", "system"), "首尔特别市")
        XCTAssertEqual(place("31.23, 121.47", "system"), "31.23, 121.47")
        // Looked up by name: "Place · Region · Country"; the place is shown.
        XCTAssertEqual(place("Springfield · Illinois · United States", "manual"), "Springfield")
        // A district too long for the menu gives way to its city.
        XCTAssertEqual(place("Paris · Quartier de la Chaussée-d'Antin", "system"), "Paris")
        // Likewise a place too long falls back to its region.
        XCTAssertEqual(place("Llanfairpwllgwyngyllgogerychwyrndrobwll · Wales", "manual"), "Wales")
        // Nothing fits: the most specific part is cut.
        XCTAssertEqual(place("Llanfairpwllgwyngyllgogerychwyrndrobwll", "manual"), "Llanfairpwllgwyngyllgog…")
        XCTAssertEqual(place("内蒙古自治区 · 鄂尔多斯市伊金霍洛旗阿勒腾席热镇", "system"), "内蒙古自治区")
    }
}
