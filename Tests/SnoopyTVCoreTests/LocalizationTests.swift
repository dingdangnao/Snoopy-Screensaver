import XCTest
@testable import SnoopyTVCore

/// Keeps the sources and the `.lproj` tables in step. The tables are read
/// from the repository; the test bundle itself carries none, so `L` returns
/// the Simplified Chinese source text everywhere else in the test suite.
final class LocalizationTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let languages = ["en", "ja", "ko", "zh-Hans", "zh-Hant"]
    private static let sourceDirectories = ["App", "ScreenSaver", "Sources"]

    /// Chinese literals that are not user-visible text: "File.swift: literal".
    private static let untranslatedLiterals: Set<String> = [
        // Headings of the release notes that the updater leaves out.
        "UpdateSupport.swift: 下载", "UpdateSupport.swift: 下載",
    ]

    private static func sourceFiles() throws -> [URL] {
        try sourceDirectories.flatMap { directory -> [URL] in
            let base = root.appendingPathComponent(directory)
            let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil))
            return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        }.sorted { $0.path < $1.path }
    }

    private static func tableURL(_ language: String, _ name: String = "Localizable") -> URL {
        root.appendingPathComponent("Resources/\(language).lproj/\(name).strings")
    }

    private static func table(_ language: String, _ name: String = "Localizable") throws -> [String: String] {
        let data = try Data(contentsOf: tableURL(language, name))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String],
                             "\(language)/\(name).strings is not a strings table")
    }

    /// The text of a Swift string literal without interpolation.
    private static func unescaped(_ literal: String) -> String {
        var result = "", escaped = false
        for character in literal {
            if escaped {
                result.append(character == "n" ? "\n" : character == "t" ? "\t" : character)
                escaped = false
            } else if character == "\\" { escaped = true } else { result.append(character) }
        }
        return result
    }

    private static let literal = #""((?:[^"\\]|\\.)*)""#

    /// Every key passed to `L("…")` or `LM("…")`, with one place it is used.
    private static func sourceKeys() throws -> [String: String] {
        let pattern = try NSRegularExpression(pattern: #"\bLM?\("# + literal)
        var keys: [String: String] = [:]
        for file in try sourceFiles() {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let key = unescaped(String(text[Range(match.range(at: 1), in: text)!]))
                if keys[key] == nil { keys[key] = file.lastPathComponent }
            }
        }
        return keys
    }

    /// Conversion types by argument position: "%@ … %ld" and "%2$ld … %1$@" both give ["@", "ld"].
    private static func specifiers(_ format: String) throws -> [String] {
        let pattern = try NSRegularExpression(pattern: #"%(?:(\d+)\$)?[-+0 #]*\d*(?:\.\d+)?(@|l{0,2}[dux]|[fsc])|%%|%"#)
        var positional: [Int: String] = [:], sequential: [String] = []
        for match in pattern.matches(in: format, range: NSRange(format.startIndex..., in: format)) {
            let text = String(format[Range(match.range, in: format)!])
            if text == "%%" { continue }
            guard let type = Range(match.range(at: 2), in: format).map({ String(format[$0]) }) else { return ["invalid: \(text)"] }
            if let position = Range(match.range(at: 1), in: format).flatMap({ Int(format[$0]) }) {
                if let existing = positional[position], existing != type { return ["conflict at \(position)"] }
                positional[position] = type
            } else { sequential.append(type) }
        }
        guard !positional.isEmpty else { return sequential }
        guard sequential.isEmpty, Set(positional.keys) == Set(1...positional.count) else { return ["mixed or incomplete positions"] }
        return (1...positional.count).map { positional[$0]! }
    }

    func testEverySourceKeyIsTranslatedAndNoTableKeyIsUnused() throws {
        let used = try Self.sourceKeys()
        XCTAssertGreaterThan(used.count, 100, "the source scan found too few keys")
        for language in Self.languages {
            let table = try Self.table(language)
            for (key, file) in used where table[key] == nil {
                XCTFail("\(language): missing \"\(key)\" used in \(file)")
            }
            for key in table.keys where used[key] == nil {
                XCTFail("\(language): \"\(key)\" is not used by the sources")
            }
        }
    }

    func testTablesAreValidAndShareOneKeySet() throws {
        let duplicate = try NSRegularExpression(pattern: "^" + Self.literal + #"\s*="#, options: .anchorsMatchLines)
        for name in ["Localizable", "InfoPlist"] {
            let reference = Set(try Self.table("en", name).keys)
            XCTAssertFalse(reference.isEmpty)
            for language in Self.languages {
                let table = try Self.table(language, name)
                XCTAssertEqual(Set(table.keys), reference, "\(language)/\(name).strings has a different key set")
                XCTAssertFalse(table.values.contains { $0.isEmpty }, "\(language)/\(name).strings has an empty value")
                let text = try String(contentsOf: Self.tableURL(language, name), encoding: .utf8)
                let written = duplicate.matches(in: text, range: NSRange(text.startIndex..., in: text)).count
                XCTAssertEqual(written, table.count, "\(language)/\(name).strings repeats a key")
            }
        }
        // The source language is the key itself; a differing value would change the Chinese interface.
        for (key, value) in try Self.table("zh-Hans") { XCTAssertEqual(value, key) }
    }

    func testTranslationsKeepTheFormatSpecifiersOfTheirKey() throws {
        for language in Self.languages {
            for (key, value) in try Self.table(language) {
                XCTAssertEqual(try Self.specifiers(value), try Self.specifiers(key), "\(language): \"\(key)\" = \"\(value)\"")
            }
        }
        XCTAssertEqual(try Self.specifiers("%2$ld of %1$@"), ["@", "ld"])
        XCTAssertEqual(try Self.specifiers("100%% %@"), ["@"])
        XCTAssertNotEqual(try Self.specifiers("50% off"), [])
    }

    func testProductNameIsCapitalizedInEveryTable() throws {
        for language in Self.languages {
            for name in ["Localizable", "InfoPlist"] {
                for (key, value) in try Self.table(language, name) {
                    var rest = Substring(value)
                    while let found = rest.range(of: "snoopy", options: .caseInsensitive) {
                        XCTAssertEqual(String(rest[found]), "Snoopy", "\(language)/\(name).strings: \"\(key)\" = \"\(value)\"")
                        rest = rest[found.upperBound...]
                    }
                    if key.contains("Snoopy") { XCTAssertTrue(value.contains("Snoopy"), "\(language): \"\(key)\" lost the product name") }
                }
            }
            XCTAssertEqual(try Self.table(language, "InfoPlist")["CFBundleDisplayName"], "Snoopy")
        }
    }

    /// A heuristic: a string literal with Chinese characters is user-visible
    /// text unless it is logged, commented out or listed above.
    func testChineseLiteralsAreLocalized() throws {
        let pattern = try NSRegularExpression(pattern: Self.literal)
        let chinese = try NSRegularExpression(pattern: #"[\u3400-\u9FFF\uF900-\uFAFF]"#)
        var unused = Self.untranslatedLiterals
        for file in try Self.sourceFiles() {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                if code.hasPrefix("//") || code.contains("NSLog(") || code.contains("os_log(") { continue }
                for match in pattern.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                    let range = Range(match.range, in: line)!
                    let value = String(line[range])
                    guard chinese.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil else { continue }
                    let before = line[..<range.lowerBound]
                    if before.hasSuffix("L(") || before.hasSuffix("LM(") { continue }
                    let entry = "\(file.lastPathComponent): \(value.dropFirst().dropLast())"
                    if unused.remove(entry) != nil || Self.untranslatedLiterals.contains(entry) { continue }
                    XCTFail("\(file.lastPathComponent):\(index + 1): \(value) is not wrapped in L(…)")
                }
            }
        }
        XCTAssertEqual(unused, [], "allow-list entries without a matching literal")
    }

    func testLanguageFollowsTheUserAndFallsBackToEnglish() {
        let expected: [(preferences: [String], language: String)] = [
            (["zh-Hans-CN"], "zh-Hans"), (["zh-CN"], "zh-Hans"), (["zh-SG"], "zh-Hans"), (["zh"], "zh-Hans"),
            (["zh-Hant-TW"], "zh-Hant"), (["zh-TW"], "zh-Hant"), (["zh-HK"], "zh-Hant"), (["zh-Hant-HK"], "zh-Hant"),
            (["zh-MO"], "zh-Hant"), (["yue-Hant-HK"], "zh-Hant"),
            (["ja-JP"], "ja"), (["ko-KR"], "ko"), (["en-US"], "en"), (["en-GB"], "en"),
            (["fr-FR"], "en"), (["de"], "en"), (["th"], "en"), ([], "en"),
            (["fr-FR", "en-FR", "zh-Hans-FR"], "en"), (["fr-FR", "ja-FR"], "ja"), (["zh-Hans-US", "zh-Hant-US", "en-US"], "zh-Hans"),
        ]
        for order in [Self.languages, Self.languages.reversed()] {
            for (preferences, language) in expected {
                XCTAssertEqual(SnoopyLocalization.preferredLanguage(available: order, preferences: preferences), language,
                               "\(preferences) with tables \(order)")
            }
        }
        XCTAssertNil(SnoopyLocalization.preferredLanguage(available: [], preferences: ["ja"]))
        // Without tables the source text is shown, which the other tests rely on.
        XCTAssertEqual(SnoopyLocalization.language, SnoopyLocalization.sourceLanguage)
        XCTAssertEqual(L("保存"), "保存")
    }

    func testProjectAndBundlesDeclareEveryLanguage() throws {
        let project = try String(contentsOf: Self.root.appendingPathComponent("SnoopyTVScreenSaver.xcodeproj/project.pbxproj"), encoding: .utf8)
        let regions = try XCTUnwrap(project.range(of: "knownRegions = (")).upperBound
        let known = project[regions...].prefix { $0 != ")" }
        for language in Self.languages {
            XCTAssertTrue(known.contains(language), "knownRegions lacks \(language)")
            for name in ["Localizable", "InfoPlist"] {
                XCTAssertTrue(project.contains("\(language).lproj/\(name).strings"), "the Xcode project does not copy \(language)/\(name).strings")
            }
        }
        // English is the fallback of both bundles for languages without a table.
        for plist in ["App/Info.plist", "ScreenSaver/Info.plist"] {
            let data = try Data(contentsOf: Self.root.appendingPathComponent(plist))
            let values = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertEqual(values["CFBundleDevelopmentRegion"] as? String, "en", plist)
        }
        let companion = try String(contentsOf: Self.root.appendingPathComponent("scripts/build_companion.sh"), encoding: .utf8)
        XCTAssertTrue(companion.contains("Resources/*.lproj"), "the companion build does not copy the tables")
    }

    func testSavedStatusIsTranslatedByItsReader() throws {
        let english = try Self.table("en"), japanese = try Self.table("ja")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let time = DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
        let updated = SnoopyWeatherStatus.updated(at: date, cachedLocation: true)
        XCTAssertEqual(updated.source, "已更新 · \(time) · 缓存位置")
        let failure = SnoopyWeatherStatus.failed(.qweather, SnoopyWeatherError.requestRejected(status: 403, reason: .host).localizedMessage)
        XCTAssertEqual(failure.source, "和风天气 · 和风 API Host 不匹配（HTTP 403）")

        // What one process saves, another shows in its own language.
        let saved = try JSONEncoder().encode([updated, failure])
        let read = try JSONDecoder().decode([SnoopyLocalizedMessage].self, from: saved)
        XCTAssertEqual(read, [updated, failure])
        XCTAssertEqual(read[0].rendered { english[$0] ?? $0 }, "Updated · \(time) · Last known location")
        XCTAssertEqual(read[1].rendered { english[$0] ?? $0 }, "QWeather · QWeather API Host doesn’t match (HTTP 403)")
        XCTAssertEqual(read[1].rendered { japanese[$0] ?? $0 }, "QWeather · QWeatherのAPIホストが一致しません（HTTP 403）")

        // Text saved by versions that stored the displayed line is recognized part by part.
        let legacy = SnoopyLocalizedMessage.legacyStatus("Open-Meteo · 天气服务暂不可用")
        XCTAssertEqual(legacy.source, "Open-Meteo · 天气服务暂不可用")
        XCTAssertEqual(legacy.rendered { english[$0] ?? $0 }, "Open-Meteo · Service unavailable")
        XCTAssertTrue(SnoopyWeatherStatus.reportsProblem(legacy))
        XCTAssertTrue(SnoopyWeatherStatus.reportsProblem(failure))
        for quiet in [updated, SnoopyWeatherStatus.refreshing(.caiyun), SnoopyWeatherStatus.notUpdated, SnoopyWeatherStatus.off,
                      SnoopyWeatherStatus.updating, SnoopyWeatherStatus.locatingAndUpdating,
                      .legacyStatus("已更新 · 10:00"), .legacyStatus("彩云天气 · 更新中")] {
            XCTAssertFalse(SnoopyWeatherStatus.reportsProblem(quiet), quiet.source)
        }
        // The menu leaves the weather out while the key has to be entered again.
        for provider in [SnoopyWeatherProvider.qweather, .caiyun] {
            for error in [SnoopyWeatherError.missingKey, .authorization, .invalidHost, .credentialAccess(status: -25308),
                          .credentialSave(status: -25299), .requestRejected(status: 401, reason: .authentication),
                          .requestRejected(status: 403, reason: .host)] {
                let status = SnoopyWeatherStatus.failed(provider, error.localizedMessage)
                XCTAssertTrue(SnoopyWeatherStatus.needsCredentials(status), status.source)
                XCTAssertTrue(SnoopyWeatherStatus.reportsProblem(status), status.source)
            }
            for error in [SnoopyWeatherError.rateLimited(retryAfter: nil), .invalidResponse,
                          .requestRejected(status: 503, reason: .unavailable)] {
                XCTAssertFalse(SnoopyWeatherStatus.needsCredentials(SnoopyWeatherStatus.failed(provider, error.localizedMessage)))
            }
        }
        XCTAssertTrue(SnoopyWeatherStatus.needsCredentials(.legacyStatus("和风天气 · 请填写 API Key")))
        XCTAssertFalse(SnoopyWeatherStatus.needsCredentials(updated))
        XCTAssertFalse(SnoopyWeatherStatus.needsCredentials(SnoopyWeatherStatus.notUpdated))

        // A percent sign in text that is shown as written is not a format.
        XCTAssertEqual(SnoopyLocalizedMessage.verbatim("100% %@").source, "100% %@")
        XCTAssertEqual(SnoopyLocalizedMessage.legacyStatus("50% · %d").source, "50% · %d")
    }
}
