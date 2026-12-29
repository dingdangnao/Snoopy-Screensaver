import Foundation

public enum SnoopyWeatherError: LocalizedError, SnoopyLocalizedMessageConvertible {
    case invalidCity, locationNotFound, invalidResponse, missingKey, invalidHost, authorization
    case credentialAccess(status: Int32), credentialSave(status: Int32)
    case requestRejected(status: Int, reason: SnoopyWeatherRequestFailure)
    case rateLimited(retryAfter: TimeInterval?)
    case service(SnoopyLocalizedMessage)
    public var errorDescription: String? { localizedMessage.localized }
    public var localizedMessage: SnoopyLocalizedMessage {
        switch self {
        case .invalidCity: return LM("请填写城市")
        case .locationNotFound: return LM("未找到所在地")
        case .invalidResponse: return LM("天气数据不可用")
        case .missingKey: return LM("请填写 API Key")
        case .invalidHost: return LM("请填写和风 API Host")
        case .authorization: return LM("API Key 或接口权限不可用")
        case .credentialAccess: return LM("请在设置中重新保存 API Key")
        case .credentialSave: return LM("钥匙串保存失败")
        case .requestRejected(let status, let reason): return LM("%@（HTTP %@）", .message(reason.message), .text(String(status)))
        case .rateLimited: return LM("请求额度已用完")
        case .service(let message): return message
        }
    }
    public var retryDelay: TimeInterval {
        switch self {
        case .authorization, .missingKey, .invalidHost, .credentialAccess, .credentialSave: return 3600
        case .rateLimited(let retryAfter): return max(60, retryAfter ?? 1800)
        default: return 300
        }
    }
    public var suspendsAutomaticRefresh: Bool {
        switch self {
        case .authorization, .missingKey, .invalidHost, .credentialSave: return true
        // Access can recover after login/unlock. Keep a bounded retry rather
        // than leaving automatic refresh disabled until the settings change.
        case .credentialAccess: return false
        case .requestRejected(_, let reason): return reason != .unavailable
        default: return false
        }
    }
}

/// These messages are owned by the app; provider response text is never shown.
public enum SnoopyWeatherRequestFailure: Sendable {
    case authentication, permission, host, credit, parameters, endpoint, unavailable
    var message: SnoopyLocalizedMessage {
        switch self {
        case .authentication: return LM("API 凭据无效")
        case .permission: return LM("天气接口权限不可用")
        case .host: return LM("和风 API Host 不匹配")
        case .credit: return LM("天气账户余额不足")
        case .parameters: return LM("天气请求参数不可用")
        case .endpoint: return LM("天气接口不存在")
        case .unavailable: return LM("天气服务暂不可用")
        }
    }
}

/// The status lines the companion saves for the settings window and the menu.
public enum SnoopyWeatherStatus {
    public static let notUpdated = LM("尚未更新")
    public static let off = LM("已关闭")
    public static let updating = LM("正在更新…")
    public static let locatingAndUpdating = LM("正在定位并更新…")
    public static let cancelled = LM("更新已取消")
    public static let locationUpdated = LM("位置已更新")
    public static let usingCachedLocation = LM("使用缓存位置")
    private static let updated = LM("已更新")
    private static let inProgress = LM("更新中")

    public static func refreshing(_ provider: SnoopyWeatherProvider) -> SnoopyLocalizedMessage {
        .joined([provider.titleMessage, inProgress])
    }
    public static func updated(at date: Date, cachedLocation: Bool) -> SnoopyLocalizedMessage {
        .joined([updated, .time(date)] + (cachedLocation ? [LM("缓存位置")] : []))
    }
    public static func failed(_ provider: SnoopyWeatherProvider, _ reason: SnoopyLocalizedMessage) -> SnoopyLocalizedMessage {
        .joined([provider.titleMessage, reason])
    }
    /// Whether the status is a failure the menu should show, rather than
    /// progress, success or weather being off. Statuses saved by older
    /// versions have the same source text and are recognized as well.
    public static func reportsProblem(_ status: SnoopyLocalizedMessage) -> Bool {
        let text = status.source
        return !text.hasPrefix(updated.key)
            && ![notUpdated, off, updating, locatingAndUpdating,
                 cancelled, locationUpdated, usingCachedLocation].contains { $0.key == text }
            && !text.hasSuffix(SnoopyLocalizedMessage.statusSeparator + inProgress.key)
    }

    /// Whether the status asks for the API Key, or the QWeather API Host
    /// entered with it, to be filled in again in the settings. Until then
    /// there is no current weather to show.
    public static func needsCredentials(_ status: SnoopyLocalizedMessage) -> Bool {
        let reasons = [SnoopyWeatherError.missingKey, .authorization, .invalidHost,
                       .credentialAccess(status: 0), .credentialSave(status: 0)].map(\.localizedMessage)
            + [SnoopyWeatherRequestFailure.authentication, .host].map(\.message)
        let text = status.source
        return reasons.contains { text.contains($0.source) }
    }
}

public enum SnoopyWeatherConditionMapper {
    public static func conditions(wmoCode: Int, windSpeed: Double = 0, isDay: Bool = true) -> [String] {
        var values: Set<String>
        switch wmoCode {
        case 0, 1: values = isDay ? ["clear", "sunny"] : ["clear"]
        case 2, 3: values = ["cloudy"]
        case 45, 48: values = ["foggy"]
        case 51...55, 61...65, 80...82: values = ["rainy"]
        case 56, 57, 66, 67: values = ["icy", "rainy"]
        case 71...77, 85, 86: values = ["snowy"]
        case 95...99: values = ["stormy"]
        default: values = []
        }
        if windSpeed >= 29 { values.insert("windy") }
        return values.sorted()
    }
    public static func caiyun(_ code: String, windKPH: Double = 0) -> [String] {
        var values: Set<String> = []
        if code.contains("SNOW") { values.insert("snowy") }
        else if code.contains("STORM") || code.contains("THUNDER") { values.insert("stormy") }
        else if code.contains("RAIN") { values.insert("rainy") }
        else if code.contains("FOG") || code.contains("HAZE") || code.contains("DUST") || code.contains("SAND") { values.insert("foggy") }
        else if code.contains("CLOUDY") { values.insert("cloudy") }
        else if code == "CLEAR_DAY" { values = ["clear", "sunny"] }
        else if code == "CLEAR_NIGHT" { values = ["clear"] }
        if windKPH >= 29 || code == "WIND" { values.insert("windy") }
        return values.sorted()
    }
    public static func qweather(_ code: Int, windMetersPerSecond: Double = 0, isDay: Bool = true) -> [String] {
        var values: Set<String>
        switch code {
        case 100, 150: values = (code == 100 && isDay) ? ["clear", "sunny"] : ["clear"]
        case 101...104, 151...154: values = ["cloudy"]
        case 302...304: values = ["stormy"]
        case 313: values = ["rainy", "icy"]
        case 300...399: values = ["rainy"]
        case 404...406: values = ["rainy", "snowy"]
        case 400...499: values = ["snowy"]
        case 500...599: values = ["foggy"]
        default: values = []
        }
        if windMetersPerSecond * 3.6 >= 29 { values.insert("windy") }
        return values.sorted()
    }
    public static func openWeather(_ code: Int, windMetersPerSecond: Double = 0, isDay: Bool = true) -> [String] {
        var values: Set<String>
        switch code {
        case 200...299: values = ["stormy"]
        case 511: values = ["icy", "rainy"]
        case 300...599: values = ["rainy"]
        case 600...699: values = ["snowy"]
        case 781: values = ["stormy", "windy"]
        case 700...799: values = ["foggy"]
        case 800: values = isDay ? ["clear", "sunny"] : ["clear"]
        case 801...804: values = ["cloudy"]
        default: values = []
        }
        if windMetersPerSecond * 3.6 >= 29 { values.insert("windy") }
        return values.sorted()
    }
}

/// Injectable session keeps fixture tests independent from live provider keys.
public struct SnoopyWeatherClient: Sendable {
    private let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }
    public func resolve(city rawCity: String, language: String = SnoopyLocalization.placeSearchLanguage) async throws -> SnoopyWeatherLocation {
        let city = rawCity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard city.count >= 2 else { throw SnoopyWeatherError.invalidCity }
        let data = try await request(url("https://geocoding-api.open-meteo.com/v1/search", ["name": city, "count": "1", "language": language, "format": "json"]))
        let root = try object(data)
        guard let place = (root["results"] as? [[String: Any]])?.first,
              let lat = number(place["latitude"]), let lon = number(place["longitude"]) else { throw SnoopyWeatherError.locationNotFound }
        var seen = Set<String>()
        let name = [place["name"], place["admin1"], place["country"]].compactMap { $0 as? String }
            .filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: " · ")
        let storedLanguage = language == SnoopyLocalization.placeSearchLanguage ? SnoopyLocalization.language : language
        return SnoopyWeatherLocation(name: name.isEmpty ? city : name, latitude: lat, longitude: lon,
                                     timeZoneIdentifier: place["timezone"] as? String, obtainedAt: .now, source: "manual",
                                     language: storedLanguage)
    }
    public func fetch(location: SnoopyWeatherLocation, provider: SnoopyWeatherProvider = .openMeteo,
                      apiKey: String = "", host: String = "", refreshHours: Int = 1, configurationIdentifier: String? = nil) async throws -> SnoopyWeatherSnapshot {
        guard location.isValid else { throw SnoopyWeatherError.locationNotFound }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider.requiresKey && key.isEmpty { throw SnoopyWeatherError.missingKey }
        if key.rangeOfCharacter(from: .whitespacesAndNewlines) != nil { throw SnoopyWeatherError.authorization }
        let lat = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), location.latitude)
        let lon = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), location.longitude)
        let hours = SnoopyPreferences.refreshHourChoices.contains(refreshHours) ? refreshHours : 1
        let now = Date()
        var requestCalendar = Calendar(identifier: .gregorian)
        requestCalendar.timeZone = TimeZone(identifier: location.timeZoneIdentifier ?? "") ?? .current
        let requestDayEnd = requestCalendar.date(byAdding: .day, value: 1, to: requestCalendar.startOfDay(for: now))!
        // When the refresh window extends past local midnight, fetch two days
        // so overnight scheduling does not drop to an empty forecast at 00:00.
        let forecastDays = now.addingTimeInterval(Double(hours) * 3600) > requestDayEnd ? "2" : "1"
        let current: Data
        var daily: Data?
        switch provider {
        case .openMeteo:
            current = try await request(url("https://api.open-meteo.com/v1/forecast", [
                "latitude": lat, "longitude": lon, "current": "weather_code,wind_speed_10m,is_day",
                "hourly": "weather_code,wind_speed_10m,is_day", "daily": "weather_code,sunrise,sunset",
                "timezone": "auto", "forecast_days": forecastDays
            ]))
        case .caiyun:
            // The token is a path segment, so characters that would end or escape it
            // (`/`, `?`, `#`, `%`) are disallowed; `=` is Base64 padding and valid there.
            guard key.rangeOfCharacter(from: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-.=")).inverted) == nil else { throw SnoopyWeatherError.authorization }
            // Match the documented combined-endpoint day/hour pair. Although
            // each range allows 1, the live service rejects the 1-day/1-hour pair.
            current = try await request(url("https://api.caiyunapp.com/v2.6/\(key)/\(lon),\(lat)/weather",
                                            ["dailysteps": "1", "hourlysteps": "24", "alert": "false", "unit": "metric", "lang": "zh_CN"]), provider: provider)
        case .qweather:
            let cleanHost = try Self.normalizedQWeatherHost(host)
            let latitude = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), location.latitude)
            let longitude = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), location.longitude)
            async let nowData = request(url("https://\(cleanHost)/weather/v1/current/\(latitude)/\(longitude)", ["localTime": "true", "lang": "zh"]), keyHeader: key, provider: provider)
            async let dayData = request(url("https://\(cleanHost)/weather/v1/daily/\(latitude)/\(longitude)", ["days": forecastDays, "localTime": "true", "lang": "zh"]), keyHeader: key, provider: provider)
            (current, daily) = try await (nowData, dayData)
        case .openWeather:
            let query = ["lat": lat, "lon": lon, "appid": key, "units": "metric", "lang": "zh_cn"]
            async let nowData = request(url("https://api.openweathermap.org/data/2.5/weather", query))
            async let dayData = request(url("https://api.openweathermap.org/data/2.5/forecast", query))
            (current, daily) = try await (nowData, dayData)
        }
        return try Self.decode(provider: provider, current: current, forecast: daily, location: location, refreshHours: refreshHours, configurationIdentifier: configurationIdentifier)
    }
    public static func normalizedQWeatherHost(_ input: String) throws -> String {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let components = URLComponents(string: raw.contains("://") ? raw : "https://" + raw),
              components.scheme == "https", let host = components.host,
              host.hasSuffix(".qweatherapi.com"),
              host.count > ".qweatherapi.com".count, !host.hasPrefix("."),
              components.user == nil, components.password == nil,
              components.port == nil, components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/" else { throw SnoopyWeatherError.invalidHost }
        return host
    }
    private func url(_ base: String, _ query: [String: String]) throws -> URL {
        guard var c = URLComponents(string: base) else { throw SnoopyWeatherError.invalidResponse }
        c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let result = c.url else { throw SnoopyWeatherError.invalidResponse }
        return result
    }
    private func request(_ url: URL, keyHeader: String? = nil, provider: SnoopyWeatherProvider? = nil) async throws -> Data {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let keyHeader { req.setValue(keyHeader, forHTTPHeaderField: "X-QW-Api-Key") }
        do {
            let (data, response) = try await session.data(for: req)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw SnoopyWeatherError.invalidResponse }
            if http.statusCode == 429 {
                let retry = http.value(forHTTPHeaderField: "Retry-After")
                let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                let rawDelay = retry.flatMap(Double.init) ?? retry.flatMap { formatter.date(from: $0)?.timeIntervalSinceNow }
                let delay = rawDelay.flatMap { $0.isFinite ? min(24 * 3600, max(0, $0)) : nil }
                throw SnoopyWeatherError.rateLimited(retryAfter: delay)
            }
            guard (200..<300).contains(http.statusCode) else {
                throw Self.responseError(status: http.statusCode, data: data, provider: provider)
            }
            guard data.count <= 2_000_000 else { throw SnoopyWeatherError.invalidResponse }
            return data
        } catch is CancellationError { throw CancellationError() }
        catch let error as SnoopyWeatherError { throw error }
        catch {
            if Task.isCancelled { throw CancellationError() }
            if let error = error as? URLError {
                // NSError descriptions/userInfo can contain credential-bearing
                // URLs. Only use the system error code to select owned text.
                switch error.code {
                case .cancelled: throw CancellationError()
                case .timedOut: throw SnoopyWeatherError.service(LM("天气请求超时"))
                case .cannotFindHost, .dnsLookupFailed: throw SnoopyWeatherError.service(LM("天气域名解析失败"))
                case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                     .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                     .clientCertificateRejected, .clientCertificateRequired:
                    throw SnoopyWeatherError.service(LM("天气服务安全连接失败"))
                case .notConnectedToInternet: throw SnoopyWeatherError.service(LM("网络未连接"))
                case .cannotConnectToHost, .networkConnectionLost: throw SnoopyWeatherError.service(LM("天气服务连接失败"))
                default: break
                }
            }
            throw SnoopyWeatherError.service(LM("网络连接不可用"))
        }
    }

    private static func responseError(status: Int, data: Data, provider: SnoopyWeatherProvider?) -> SnoopyWeatherError {
        var reason: SnoopyWeatherRequestFailure
        switch status {
        case 401: reason = .authentication
        case 403: reason = .permission
        case 400 where provider == .caiyun: reason = .authentication
        case 400, 422: reason = .parameters
        case 404: reason = .endpoint
        default: reason = .unavailable
        }
        if provider == .qweather, data.count <= 64 * 1024,
           let root = try? object(data), let error = root["error"] as? [String: Any],
           let type = error["type"] as? String, let fragment = URLComponents(string: type)?.fragment {
            // Only recognize documented identifiers. Never interpolate detail,
            // title, request URLs or any other response-controlled string.
            switch fragment.lowercased() {
            case "invalid-host": reason = .host
            case "no-credit", "overdue": reason = .credit
            case "unauthorized": reason = .authentication
            case "security-restriction", "account-suspension", "forbidden": reason = .permission
            case "data-not-available": reason = .unavailable
            default: break
            }
        }
        return .requestRejected(status: status, reason: reason)
    }

    public static func decode(provider: SnoopyWeatherProvider, current: Data, forecast: Data? = nil,
                              location: SnoopyWeatherLocation, refreshHours: Int = 1, now: Date = .now, configurationIdentifier: String? = nil) throws -> SnoopyWeatherSnapshot {
        let root = try object(current)
        var conditions: [String] = []
        var observed = now
        var sunrise: Date?
        var sunset: Date?
        var periods: [SnoopyWeatherForecast] = []
        var zone = TimeZone(identifier: location.timeZoneIdentifier ?? "") ?? .current
        if let name = root["timezone"] as? String, let value = TimeZone(identifier: name) { zone = value }
        if let offset = integer(root["timezone"]), let value = TimeZone(secondsFromGMT: offset) { zone = value }
        let hours = SnoopyPreferences.refreshHourChoices.contains(refreshHours) ? refreshHours : 1
        let expiresAt = now.addingTimeInterval(Double(hours) * 3600)
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        let dateParser = WeatherDateParser(timeZone: zone)
        var dayStart = calendar.startOfDay(for: now)
        var dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart)!
        var forecastEnd = max(dayEnd, expiresAt)
        func append(_ start: Date?, _ end: Date?, _ values: [String]) {
            guard let start, let end, start < end, end > dayStart, start < forecastEnd, !values.isEmpty else { return }
            periods.append(SnoopyWeatherForecast(startsAt: max(start, dayStart), endsAt: min(end, forecastEnd), conditions: values))
        }
        switch provider {
        case .openMeteo:
            guard let c = root["current"] as? [String: Any], let code = integer(c["weather_code"]) else { throw SnoopyWeatherError.invalidResponse }
            observed = dateParser.parse(c["time"]) ?? now
            conditions = SnoopyWeatherConditionMapper.conditions(wmoCode: code, windSpeed: number(c["wind_speed_10m"]) ?? 0, isDay: number(c["is_day"]) != 0)
            let d = root["daily"] as? [String: Any] ?? [:]
            sunrise = dateParser.parse((d["sunrise"] as? [Any])?.first)
            sunset = dateParser.parse((d["sunset"] as? [Any])?.first)
            let h = root["hourly"] as? [String: Any] ?? [:]
            let times = h["time"] as? [Any] ?? []
            let codes = h["weather_code"] as? [Any] ?? []
            let winds = h["wind_speed_10m"] as? [Any] ?? []
            let days = h["is_day"] as? [Any] ?? []
            for i in 0..<min(times.count, codes.count) {
                guard let start = dateParser.parse(times[i]), let hourCode = integer(codes[i]) else { continue }
                let wind = i < winds.count ? (number(winds[i]) ?? 0) : 0
                let isDay = i < days.count ? (number(days[i]).map { $0 != 0 } ?? true) : true
                append(start, start.addingTimeInterval(3600), SnoopyWeatherConditionMapper.conditions(wmoCode: hourCode, windSpeed: wind, isDay: isDay))
            }
            if periods.isEmpty, let code = integer((d["weather_code"] as? [Any])?.first) {
                append(dayStart, dayEnd, SnoopyWeatherConditionMapper.conditions(wmoCode: code, isDay: false))
            }
        case .caiyun:
            guard root["status"] as? String == "ok" else { throw SnoopyWeatherError.authorization }
            let result = root["result"] as? [String: Any] ?? [:]
            guard let c = result["realtime"] as? [String: Any], c["status"] as? String == "ok", let code = c["skycon"] as? String else { throw SnoopyWeatherError.invalidResponse }
            observed = number(root["server_time"]).map(Date.init(timeIntervalSince1970:)) ?? now
            conditions = SnoopyWeatherConditionMapper.caiyun(code, windKPH: number((c["wind"] as? [String: Any])?["speed"]) ?? 0)
            let d = result["daily"] as? [String: Any] ?? [:]
            let astro = (d["astro"] as? [[String: Any]])?.first ?? [:]
            let calendarDate = String((astro["date"] as? String ?? "").prefix(10))
            if let time = (astro["sunrise"] as? [String: Any])?["time"] as? String { sunrise = dateParser.parse(calendarDate + "T" + time) }
            if let time = (astro["sunset"] as? [String: Any])?["time"] as? String { sunset = dateParser.parse(calendarDate + "T" + time) }
            func todayEntry(_ key: String) -> [String: Any]? {
                (d[key] as? [[String: Any]])?.first { entry in
                    guard let entryDate = dateParser.parse(entry["date"]) else { return false }
                    return calendar.isDate(entryDate, inSameDayAs: now)
                }
            }
            if let sky = todayEntry("skycon"), let value = sky["value"] as? String {
                append(dayStart, dayEnd, SnoopyWeatherConditionMapper.caiyun(value))
            }
            // Use day/night forecasts for today where present, replacing the all-day fallback.
            let day = todayEntry("skycon_08h_20h")?["value"] as? String
            let night = todayEntry("skycon_20h_32h")?["value"] as? String
            var overnightHourly: [SnoopyWeatherForecast] = []
            if forecastEnd > dayEnd, let hourly = result["hourly"] as? [String: Any],
               let skycons = hourly["skycon"] as? [[String: Any]] {
                let winds = hourly["wind"] as? [[String: Any]] ?? []
                for (index, entry) in skycons.enumerated() {
                    guard let start = dateParser.parse(entry["datetime"]),
                          let value = entry["value"] as? String,
                          start >= dayEnd, start < forecastEnd else { continue }
                    let windSpeed = index < winds.count ? (number(winds[index]["speed"]) ?? 0) : 0
                    let end = min(start.addingTimeInterval(3600), forecastEnd)
                    let mapped = SnoopyWeatherConditionMapper.caiyun(value, windKPH: windSpeed)
                    if !mapped.isEmpty {
                        overnightHourly.append(SnoopyWeatherForecast(startsAt: start, endsAt: end, conditions: mapped))
                    }
                }
            }
            if let day, let night,
               let daytimeStart = calendar.date(bySettingHour: 8, minute: 0, second: 0, of: now),
               let nighttimeStart = calendar.date(bySettingHour: 20, minute: 0, second: 0, of: now) {
                let allDay = periods.first?.conditions ?? []
                periods.removeAll(); append(dayStart, daytimeStart, allDay)
                append(daytimeStart, nighttimeStart, SnoopyWeatherConditionMapper.caiyun(day))
                // `skycon_20h_32h` covers 20:00 today through 08:00 tomorrow;
                // clamp to `dayEnd` when post-midnight hourly slots replace it.
                let nightEnd = overnightHourly.isEmpty ? nighttimeStart.addingTimeInterval(12 * 3600) : dayEnd
                append(nighttimeStart, nightEnd, SnoopyWeatherConditionMapper.caiyun(night))
            }
            periods.append(contentsOf: overnightHourly)
        case .qweather:
            guard let code = Int((root["condition"] as? [String: Any])?["code"] as? String ?? "") else { throw SnoopyWeatherError.invalidResponse }
            let speed = number(((root["wind"] as? [String: Any])?["speed"] as? [String: Any])?["value"]) ?? 0
            let daily = try forecast.map(object) ?? [:]
            for d in daily["days"] as? [[String: Any]] ?? [] {
                guard let start = dateParser.parse(d["forecastStartTime"]), let end = dateParser.parse(d["forecastEndTime"]), end > now, start < forecastEnd else { continue }
                let astro = d["astro"] as? [String: Any] ?? [:]
                if sunrise == nil { sunrise = dateParser.parse(astro["sunrise"]) }
                if sunset == nil { sunset = dateParser.parse(astro["sunset"]) }
                for name in ["daytime", "nighttime"] {
                    guard let p = d[name] as? [String: Any], let c = Int((p["condition"] as? [String: Any])?["code"] as? String ?? "") else { continue }
                    let wind = number(((p["wind"] as? [String: Any])?["speed"] as? [String: Any])?["value"]) ?? 0
                    append(dateParser.parse(p["forecastStartTime"]), dateParser.parse(p["forecastEndTime"]), SnoopyWeatherConditionMapper.qweather(c, windMetersPerSecond: wind, isDay: name == "daytime"))
                }
            }
            conditions = SnoopyWeatherConditionMapper.qweather(code, windMetersPerSecond: speed, isDay: (sunrise.map { now >= $0 } ?? true) && (sunset.map { now < $0 } ?? true))
        case .openWeather:
            guard let weather = (root["weather"] as? [[String: Any]])?.first, let code = integer(weather["id"]) else { throw SnoopyWeatherError.invalidResponse }
            observed = number(root["dt"]).map(Date.init(timeIntervalSince1970:)) ?? now
            let sys = root["sys"] as? [String: Any] ?? [:]
            sunrise = number(sys["sunrise"]).map(Date.init(timeIntervalSince1970:)); sunset = number(sys["sunset"]).map(Date.init(timeIntervalSince1970:))
            conditions = SnoopyWeatherConditionMapper.openWeather(code, windMetersPerSecond: number((root["wind"] as? [String: Any])?["speed"]) ?? 0, isDay: !(weather["icon"] as? String ?? "d").hasSuffix("n"))
            let daily = try forecast.map(object) ?? [:]
            if let offset = integer((daily["city"] as? [String: Any])?["timezone"]), let tz = TimeZone(secondsFromGMT: offset) {
                calendar.timeZone = tz; dayStart = calendar.startOfDay(for: now); dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart)!; forecastEnd = max(dayEnd, expiresAt)
            }
            for entry in daily["list"] as? [[String: Any]] ?? [] {
                guard let stamp = number(entry["dt"]), let w = (entry["weather"] as? [[String: Any]])?.first, let c = integer(w["id"]) else { continue }
                let start = Date(timeIntervalSince1970: stamp)
                append(start, start.addingTimeInterval(3 * 3600), SnoopyWeatherConditionMapper.openWeather(c, windMetersPerSecond: number((entry["wind"] as? [String: Any])?["speed"]) ?? 0, isDay: !(w["icon"] as? String ?? "d").hasSuffix("n")))
            }
        }
        guard !conditions.isEmpty else { throw SnoopyWeatherError.invalidResponse }
        return SnoopyWeatherSnapshot(conditions: conditions, observedAt: observed, expiresAt: expiresAt,
                                     sunrise: sunrise, sunset: sunset, source: provider.titleMessage.source, locationName: location.name,
                                     fetchedAt: now, provider: provider, locationIdentifier: location.identifier,
                                     todayForecast: periods.sorted { $0.startsAt < $1.startsAt }, configurationIdentifier: configurationIdentifier)
    }
}

private func object(_ data: Data) throws -> [String: Any] {
    guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw SnoopyWeatherError.invalidResponse }
    return value
}
private func number(_ value: Any?) -> Double? {
    if let value = value as? NSNumber {
        // Reject JSON booleans (`__NSCFBoolean`), which bridge to NSNumber.
        if CFGetTypeID(value) == CFBooleanGetTypeID() { return nil }
        let double = value.doubleValue
        return double.isFinite ? double : nil
    }
    if let value = value as? String, let double = Double(value), double.isFinite {
        return double
    }
    return nil
}

private func integer(_ value: Any?) -> Int? {
    guard let double = number(value),
          double >= Double(Int.min), double < Double(Int.max) else { return nil }
    return Int(double)
}

/// Reuses `ISO8601DateFormatter` and `DateFormatter` instances across all
/// timestamps in a single weather payload instead of reallocating them per entry.
private final class WeatherDateParser {
    private let iso = ISO8601DateFormatter()
    private let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let formatters: [DateFormatter]

    init(timeZone: TimeZone) {
        let locale = Locale(identifier: "en_US_POSIX")
        let calendar = Calendar(identifier: .gregorian)
        self.formatters = ["yyyy-MM-dd'T'HH:mmXXXXX", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd"].map {
            let f = DateFormatter()
            f.locale = locale
            f.calendar = calendar
            f.timeZone = timeZone
            f.dateFormat = $0
            return f
        }
    }

    func parse(_ value: Any?) -> Date? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        if let result = iso.date(from: text) { return result }
        if let result = isoFractional.date(from: text) { return result }
        for formatter in formatters {
            if let result = formatter.date(from: text) { return result }
        }
        return nil
    }
}
