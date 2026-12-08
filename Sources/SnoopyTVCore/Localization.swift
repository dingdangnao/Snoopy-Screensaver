import Foundation

/// User-visible text is written in Simplified Chinese at the call site and
/// translated from the `.lproj` tables of the bundle that contains this code:
/// the saver bundle inside a screen saver host, the application itself in the
/// companion. Without tables (tests, standalone tools) the text is returned
/// unchanged.
public func L(_ text: String) -> String { SnoopyLocalization.string(text) }

/// Marks text that is translated where it is shown instead of where it is
/// produced, so that it can be persisted or handed to another process.
public func LM(_ key: String, _ arguments: SnoopyLocalizedMessage.Argument...) -> SnoopyLocalizedMessage {
    SnoopyLocalizedMessage(key: key, arguments: arguments)
}

public enum SnoopyLocalization {
    private final class Anchor {}

    /// The language of the text written in the sources.
    public static let sourceLanguage = "zh-Hans"

    /// The bundle whose `.lproj` folders hold the tables.
    /// `SNOOPY_LOCALIZATION_RESOURCES` points standalone tools at a folder of
    /// `.lproj` directories; combine it with `-AppleLanguages '(ja)'`.
    public static let bundle: Bundle = {
        if let path = ProcessInfo.processInfo.environment["SNOOPY_LOCALIZATION_RESOURCES"], !path.isEmpty,
           let resources = Bundle(path: path) { return resources }
        return Bundle(for: Anchor.self)
    }()

    /// The language of the table in use; the source language without tables.
    public static let language: String = table?.language ?? sourceLanguage

    private static let table: (language: String, strings: Bundle)? = {
        let available = bundle.localizations.filter {
            bundle.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: $0) != nil
        }
        guard let language = preferredLanguage(available: available, preferences: Locale.preferredLanguages),
              let strings = bundle.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)) else { return nil }
        return (language, strings)
    }()

    /// Place names follow the interface: the locale for the system's
    /// reverse geocoding, and the code for Open-Meteo's place search, which
    /// has one Chinese.
    public static var placeNameLocale: Locale { Locale(identifier: language) }
    public static var placeSearchLanguage: String { language.hasPrefix("zh") ? "zh" : language }

    public static func string(_ text: String) -> String {
        table?.strings.localizedString(forKey: text, value: text, table: nil) ?? text
    }

    /// The user's language order decides, and English stands in for every
    /// language without a table. `Bundle.localizedString` cannot be used for
    /// this: it gives a loaded bundle the language of its host, and the
    /// system's screen saver host is localized in English only.
    public static func preferredLanguage(available: [String], preferences: [String]) -> String? {
        guard !available.isEmpty else { return nil }
        let fallback = available.contains("en") ? "en" : available[0]
        return Bundle.preferredLocalizations(from: [fallback] + available.filter { $0 != fallback },
                                             forPreferences: preferences).first ?? fallback
    }
}

/// A text and its arguments, kept in the source language until it is shown.
public struct SnoopyLocalizedMessage: Codable, Equatable, Sendable, ExpressibleByStringLiteral {
    public enum Argument: Codable, Equatable, Sendable {
        /// Shown as written: names, values and text that is already final.
        case text(String)
        case message(SnoopyLocalizedMessage)
        /// A time of day, formatted for the reader.
        case time(Date)
    }

    /// The source text; a format with one `%@` per argument.
    public var key: String
    public var arguments: [Argument]

    public init(key: String, arguments: [Argument] = []) { self.key = key; self.arguments = arguments }
    public init(stringLiteral value: String) { self.init(key: value) }

    /// Text that is shown as written.
    public static func verbatim(_ text: String) -> SnoopyLocalizedMessage {
        SnoopyLocalizedMessage(key: "%@", arguments: [.text(text)])
    }

    /// An error's own message when it has one, otherwise its description.
    public static func describing(_ error: Error) -> SnoopyLocalizedMessage {
        (error as? SnoopyLocalizedMessageConvertible)?.localizedMessage ?? .verbatim(error.localizedDescription)
    }

    /// A time of day, formatted for the reader.
    public static func time(_ date: Date) -> SnoopyLocalizedMessage {
        SnoopyLocalizedMessage(key: "%@", arguments: [.time(date)])
    }

    /// Parts separated by a middle dot, as status lines are written.
    public static func joined(_ parts: [SnoopyLocalizedMessage]) -> SnoopyLocalizedMessage {
        SnoopyLocalizedMessage(key: parts.map { _ in "%@" }.joined(separator: statusSeparator),
                               arguments: parts.map { .message($0) })
    }

    /// Status lines saved by versions that stored the displayed text.
    public static func legacyStatus(_ text: String) -> SnoopyLocalizedMessage {
        joined(text.components(separatedBy: statusSeparator).map { SnoopyLocalizedMessage(key: $0) })
    }

    public static let statusSeparator = " · "

    /// The text in the reader's language.
    public var localized: String { rendered(L) }
    /// The text as written in the sources.
    public var source: String { rendered { $0 } }

    func rendered(_ translate: (String) -> String) -> String {
        let format = translate(key)
        guard !arguments.isEmpty else { return format }
        let values = arguments.map { argument -> String in
            switch argument {
            case .text(let text): return text
            case .message(let message): return message.rendered(translate)
            case .time(let date): return DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
            }
        }
        return Self.substituteFormat(format, arguments: values)
    }

    /// Safe pure-Swift `%@`, `%N$@`, and `%%` substitution. Avoids C-varargs
    /// `String(format:arguments:)` crashes when a persisted or translated
    /// string contains unexpected specifiers or too few arguments.
    private static func substituteFormat(_ format: String, arguments: [String]) -> String {
        var result = ""
        result.reserveCapacity(format.count + arguments.reduce(0) { $0 + $1.count })
        var index = format.startIndex
        var nextSequential = 0
        while index < format.endIndex {
            let ch = format[index]
            guard ch == "%" else {
                result.append(ch)
                index = format.index(after: index)
                continue
            }
            let afterPercent = format.index(after: index)
            guard afterPercent < format.endIndex else {
                result.append("%")
                break
            }
            let next = format[afterPercent]
            if next == "%" {
                result.append("%")
                index = format.index(after: afterPercent)
            } else if next == "@" {
                if nextSequential < arguments.count {
                    result.append(arguments[nextSequential])
                    nextSequential += 1
                } else {
                    result.append("%@")
                }
                index = format.index(after: afterPercent)
            } else if next.isASCII && next.isNumber {
                var cursor = afterPercent
                while cursor < format.endIndex, format[cursor].isASCII, format[cursor].isNumber {
                    cursor = format.index(after: cursor)
                }
                if cursor < format.endIndex, format[cursor] == "$",
                   case let afterDollar = format.index(after: cursor),
                   afterDollar < format.endIndex, format[afterDollar] == "@",
                   let position = Int(format[afterPercent..<cursor]),
                   position >= 1, position <= arguments.count {
                    result.append(arguments[position - 1])
                    index = format.index(after: afterDollar)
                } else {
                    result.append("%")
                    index = afterPercent
                }
            } else {
                result.append("%")
                index = afterPercent
            }
        }
        return result
    }
}

/// Errors whose description can be translated where it is shown.
public protocol SnoopyLocalizedMessageConvertible {
    var localizedMessage: SnoopyLocalizedMessage { get }
}
