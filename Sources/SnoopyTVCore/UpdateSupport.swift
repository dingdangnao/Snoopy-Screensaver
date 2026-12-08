import CryptoKit
import Foundation
import Security

/// A release version as written in the tags of the GitHub releases:
/// `2.0.003`, `2.0-beta1`, `v1.0.3`. Numbers compare by value, missing
/// numbers count as zero, and a version with a suffix (`-beta1`) comes before
/// the same numbers without one.
public struct SnoopyVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let numbers: [Int]
    public let prerelease: String?
    public let description: String

    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var rest = Substring(trimmed)
        if rest.first == "v" || rest.first == "V" { rest = rest.dropFirst() }
        // Ignore SemVer build metadata (`+...`) for precedence and equality.
        if let plus = rest.firstIndex(of: "+") {
            let build = rest[rest.index(after: plus)...]
            guard !build.isEmpty, build.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }) else {
                return nil
            }
            rest = rest[..<plus]
        }
        let numeric = rest.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
        let numbers = numeric.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !numbers.isEmpty, !numbers.contains(nil) else { return nil }
        let suffix = rest.dropFirst(numeric.count).drop { "-_".contains($0) }
        guard suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }) else { return nil }
        self.numbers = numbers.map { $0! }
        self.prerelease = suffix.isEmpty ? nil : suffix.lowercased()
        self.description = trimmed
    }

    private var significantNumbers: ArraySlice<Int> {
        guard let last = numbers.lastIndex(where: { $0 != 0 }) else { return numbers[0..<0] }
        return numbers[...last]
    }

    /// Tokenizes a prerelease string into alternating numeric/non-numeric
    /// segments so `==`, `hash(into:)`, and `<` obey the Comparable contract
    /// independently of `Locale.current` (e.g., `beta01 == beta1 < beta2 < beta10`).
    private enum PrereleaseToken: Hashable, Comparable {
        case number(Int)
        case text(String)

        static func < (lhs: PrereleaseToken, rhs: PrereleaseToken) -> Bool {
            switch (lhs, rhs) {
            case let (.number(a), .number(b)): return a < b
            case let (.text(a), .text(b)): return a < b
            case (.number, .text): return true
            case (.text, .number): return false
            }
        }
    }

    private var prereleaseTokens: [PrereleaseToken]? {
        guard let prerelease else { return nil }
        var tokens: [PrereleaseToken] = []
        var index = prerelease.startIndex
        while index < prerelease.endIndex {
            let isDigit = prerelease[index].isNumber
            var end = prerelease.index(after: index)
            while end < prerelease.endIndex && prerelease[end].isNumber == isDigit {
                end = prerelease.index(after: end)
            }
            let slice = prerelease[index..<end]
            if isDigit, let value = Int(slice) {
                tokens.append(.number(value))
            } else {
                tokens.append(.text(String(slice)))
            }
            index = end
        }
        return tokens
    }

    public static func == (lhs: SnoopyVersion, rhs: SnoopyVersion) -> Bool {
        lhs.significantNumbers == rhs.significantNumbers && lhs.prereleaseTokens == rhs.prereleaseTokens
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(Array(significantNumbers))
        hasher.combine(prereleaseTokens)
    }

    public static func < (lhs: SnoopyVersion, rhs: SnoopyVersion) -> Bool {
        for index in 0..<max(lhs.numbers.count, rhs.numbers.count) {
            let left = index < lhs.numbers.count ? lhs.numbers[index] : 0
            let right = index < rhs.numbers.count ? rhs.numbers[index] : 0
            if left != right { return left < right }
        }
        switch (lhs.prereleaseTokens, rhs.prereleaseTokens) {
        case (nil, _): return false
        case (_?, nil): return true
        case let (left?, right?):
            for (a, b) in zip(left, right) where a != b { return a < b }
            return left.count < right.count
        }
    }
}

/// A release as the GitHub API describes it (`/repos/{owner}/{repo}/releases/latest`).
public struct SnoopyRelease: Decodable, Equatable, Sendable {
    public struct Asset: Decodable, Equatable, Sendable {
        public let name: String
        public let size: Int
        public let downloadURL: URL
        /// `sha256:<hex>`, computed by GitHub when the asset was uploaded.
        public let digest: String?

        enum CodingKeys: String, CodingKey {
            case name, size, digest
            case downloadURL = "browser_download_url"
        }

        public init(name: String, size: Int, downloadURL: URL, digest: String?) {
            self.name = name; self.size = size; self.downloadURL = downloadURL; self.digest = digest
        }

        /// The lowercase hexadecimal SHA-256 of the asset, when GitHub gave one.
        public var sha256: String? {
            guard let digest, digest.lowercased().hasPrefix("sha256:") else { return nil }
            let hex = digest.dropFirst("sha256:".count).lowercased()
            return hex.count == 64 && hex.allSatisfy(\.isHexDigit) ? hex : nil
        }
    }

    public let tagName: String
    public let name: String?
    public let body: String?
    public let pageURL: URL
    public let prerelease: Bool
    public let draft: Bool
    public let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case name, body, prerelease, draft, assets
        case tagName = "tag_name"
        case pageURL = "html_url"
    }

    public init(tagName: String, name: String? = nil, body: String? = nil, pageURL: URL,
                prerelease: Bool = false, draft: Bool = false, assets: [Asset] = []) {
        self.tagName = tagName; self.name = name; self.body = body; self.pageURL = pageURL
        self.prerelease = prerelease; self.draft = draft; self.assets = assets
    }

    public var version: SnoopyVersion? { SnoopyVersion(tagName) }

    /// The installer of this release: `Snoopy-<tag>.pkg`, otherwise the only
    /// other program package. Asset packs are never installed by the updater.
    public var installerAsset: Asset? {
        let expected = "snoopy-\(tagName.lowercased()).pkg"
        if let exact = assets.first(where: { $0.name.lowercased() == expected }) { return exact }
        let packages = assets.filter {
            let name = $0.name.lowercased()
            return name.hasPrefix("snoopy-") && name.hasSuffix(".pkg") && !name.contains("assetpack")
        }
        return packages.count == 1 ? packages[0] : nil
    }

    /// An installer that can be downloaded and verified before it is opened.
    public var verifiableInstaller: Asset? {
        guard let asset = installerAsset, asset.sha256 != nil, asset.downloadURL.scheme == "https",
              asset.size > 0, asset.size <= SnoopyUpdate.maximumInstallerSize else { return nil }
        return asset
    }
}

public enum SnoopyUpdate {
    public static let repository = "dingdangnao/Snoopy-Screensaver"
    /// The newest release that is neither a draft nor marked as a prerelease.
    public static let latestReleaseURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    public static let releasesPageURL = URL(string: "https://github.com/\(repository)/releases")!
    /// The team that signed the running program. A published installer must
    /// come from the same team; an ad-hoc build has none and only links to the
    /// release page.
    public static let publisherTeamIdentifier: String? = signingTeamIdentifier()
    public static let automaticCheckInterval: TimeInterval = 24 * 60 * 60
    public static let maximumInstallerSize = 512 * 1024 * 1024

    public enum Outcome: Equatable, Sendable {
        case upToDate
        case available(SnoopyRelease)
        /// Newer, but the user chose to skip this version. Shown only when asked.
        case skipped(SnoopyRelease)
    }

    public static func evaluate(_ release: SnoopyRelease, currentVersion: String, skippedVersion: String?) -> Outcome {
        guard !release.draft, !release.prerelease, let latest = release.version,
              let current = SnoopyVersion(currentVersion), current < latest else { return .upToDate }
        if let skippedVersion, let skipped = SnoopyVersion(skippedVersion), skipped == latest { return .skipped(release) }
        return .available(release)
    }

    public static func isAutomaticCheckDue(lastCheck: Date?, now: Date) -> Bool {
        guard let lastCheck else { return true }
        // A clock set back must not postpone checks indefinitely.
        return now.timeIntervalSince(lastCheck) >= automaticCheckInterval || lastCheck > now
    }

    /// The part of the release notes for the reader. Notes hold one section
    /// per language, separated by `---`: Chinese first, then one headed
    /// "(English)". The title and the download instructions are left out,
    /// since the alert shows the version and the updater installs it.
    public static func releaseNotes(_ body: String, language: String) -> String {
        let lines = body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var sections: [[String]] = [[]]
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).range(of: #"^(-{3,}|\*{3,}|_{3,})$"#, options: .regularExpression) != nil {
                sections.append([])
            } else {
                sections[sections.count - 1].append(line)
            }
        }
        sections = sections.filter { $0.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty } }
        guard !sections.isEmpty else { return "" }
        let isEnglishSection: ([String]) -> Bool = { section in
            section.contains { $0.hasPrefix("#") && $0.lowercased().contains("english") }
        }
        let chosen: [String]
        if language.hasPrefix("zh") {
            chosen = sections.first { !isEnglishSection($0) } ?? sections[0]
        } else {
            chosen = sections.first(where: isEnglishSection) ?? sections[sections.count - 1]
        }
        var result: [String] = []
        var skippingSection = false
        for line in chosen {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("# ") { continue }
            if trimmed.hasPrefix("## ") {
                let heading = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                skippingSection = downloadHeadings.contains { heading.hasPrefix($0) }
            }
            if skippingSection || trimmed.lowercased().range(of: #"^<br\s*/?>$"#, options: .regularExpression) != nil { continue }
            if trimmed.isEmpty && (result.last?.isEmpty ?? true) { continue }
            result.append(trimmed.isEmpty ? "" : line)
        }
        while result.last?.isEmpty == true { result.removeLast() }
        return result.joined(separator: "\n")
    }

    private static let downloadHeadings = ["download", "下载", "下載"]

    /// Whether `file` has the SHA-256 that `asset` declares.
    public static func verifyDigest(of file: URL, matches asset: SnoopyRelease.Asset) throws -> Bool {
        guard let expected = asset.sha256 else { return false }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let done = try autoreleasepool { () -> Bool in
                guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return true }
                hasher.update(data: chunk)
                return false
            }
            if done { break }
        }
        let actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return actual == expected
    }

    public enum VerificationError: Error, Equatable {
        case digest, signature
    }

    /// The published digest, then a Developer ID Installer signature of the
    /// publisher's team with a notarization ticket. Blocks while it reads the file.
    public static func verifyInstaller(at package: URL, asset: SnoopyRelease.Asset,
                                       teamIdentifier: String? = publisherTeamIdentifier) throws {
        guard let teamIdentifier else { throw VerificationError.signature }
        guard (try? verifyDigest(of: package, matches: asset)) == true else { throw VerificationError.digest }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
        process.arguments = ["--check-signature", package.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw VerificationError.signature }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let signature = installerSignature(pkgutilOutput: String(decoding: data, as: UTF8.self)),
              signature.teamIdentifier == teamIdentifier, signature.notarized else {
            throw VerificationError.signature
        }
    }

    /// The signer of an installer package as `pkgutil --check-signature`
    /// reports it: a Developer ID Installer certificate issued by Apple.
    public struct InstallerSignature: Equatable, Sendable {
        public let teamIdentifier: String
        public let notarized: Bool
    }

    /// The team identifier in the code signature of the running program.
    public static func signingTeamIdentifier() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let team = (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty else { return nil }
        return team
    }

    public static func installerSignature(pkgutilOutput output: String) -> InstallerSignature? {
        let lines = output.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.contains("Status: signed by a developer certificate issued by Apple for distribution"),
              let leaf = lines.first(where: { $0.hasPrefix("1. Developer ID Installer: ") }),
              leaf.hasSuffix(")"), let open = leaf.lastIndex(of: "(") else { return nil }
        let team = String(leaf[leaf.index(after: open)..<leaf.index(before: leaf.endIndex)])
        guard team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else { return nil }
        let notarized = lines.contains { $0.hasPrefix("Notarization: trusted by the Apple notary service") }
        return InstallerSignature(teamIdentifier: team, notarized: notarized)
    }
}
