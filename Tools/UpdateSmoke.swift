import Foundation

/// Checks the published release feed the way the companion does, downloads
/// the installer it would offer and verifies it, without opening Installer.
///   UpdateSmoke [current version] [download folder]
/// `SNOOPY_UPDATE_FEED_URL` replaces the GitHub feed. The installer must come
/// from the team that signed this program, or from `SNOOPY_UPDATE_TEAM`.
@main
enum UpdateSmoke {
    static func main() async {
        let arguments = CommandLine.arguments
        let current = arguments.count > 1 ? arguments[1] : "0"
        let folder = URL(fileURLWithPath: arguments.count > 2 ? arguments[2] : NSTemporaryDirectory())
            .appendingPathComponent("UpdateSmoke-\(UUID().uuidString)", isDirectory: true)
        let feed = ProcessInfo.processInfo.environment["SNOOPY_UPDATE_FEED_URL"].flatMap(URL.init(string:))
            ?? SnoopyUpdate.latestReleaseURL
        do {
            var request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Snoopy-UpdateSmoke", forHTTPHeaderField: "User-Agent")
            let (data, _) = try await URLSession.shared.data(for: request)
            let release = try JSONDecoder().decode(SnoopyRelease.self, from: data)
            print("latest: \(release.tagName) prerelease=\(release.prerelease) draft=\(release.draft)")
            guard case .available(let offered) = SnoopyUpdate.evaluate(release, currentVersion: current, skippedVersion: nil) else {
                print("result: up to date with \(current)")
                return
            }
            guard let asset = offered.verifiableInstaller else {
                print("result: newer, but no verifiable installer; the app opens \(offered.pageURL)")
                exit(2)
            }
            print("installer: \(asset.name) \(asset.size) bytes \(asset.sha256 ?? "-")")
            for language in ["zh-Hans", "en"] {
                let notes = SnoopyUpdate.releaseNotes(offered.body ?? "", language: language)
                print("notes[\(language)]: \(notes.components(separatedBy: "\n").count) lines, first: \(notes.components(separatedBy: "\n").first ?? "")")
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let (location, response) = try await URLSession.shared.download(from: asset.downloadURL)
            let package = folder.appendingPathComponent(asset.name)
            try FileManager.default.moveItem(at: location, to: package)
            print("downloaded: HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
            let team = ProcessInfo.processInfo.environment["SNOOPY_UPDATE_TEAM"] ?? SnoopyUpdate.publisherTeamIdentifier
            try SnoopyUpdate.verifyInstaller(at: package, asset: asset, teamIdentifier: team)
            print("result: verified, would open \(asset.name) in Installer")
        } catch {
            print("failed: \(error)")
            exit(1)
        }
    }
}
