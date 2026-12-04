import XCTest
@testable import SnoopyTVCore

final class UpdateTests: XCTestCase {
    private func version(_ text: String) throws -> SnoopyVersion { try XCTUnwrap(SnoopyVersion(text), text) }

    func testVersionsParseTheTagsOfPublishedReleases() throws {
        XCTAssertEqual(try version("2.0.003").numbers, [2, 0, 3])
        XCTAssertNil(try version("2.0.003").prerelease)
        XCTAssertEqual(try version("v1.0.3").numbers, [1, 0, 3])
        XCTAssertEqual(try version("2.0-beta1").numbers, [2, 0])
        XCTAssertEqual(try version("2.0-beta1").prerelease, "beta1")
        XCTAssertEqual(try version(" 2.1b2 ").prerelease, "b2")
        XCTAssertEqual(try version("2.0.003").description, "2.0.003")
        for invalid in ["", "v", "beta", "2..1", "2.0.", ".2", "2.0 beta", "2.0-β"] {
            XCTAssertNil(SnoopyVersion(invalid), invalid)
        }
    }

    func testVersionsCompareByNumberThenPrerelease() throws {
        let ordered = ["1.0", "1.0.3", "2.0-beta1", "2.0-beta2", "2.0-beta10", "2.0", "2.0.002", "2.0.003", "2.0.10", "2.1", "10.0"]
        for (lower, higher) in zip(ordered, ordered.dropFirst()) {
            XCTAssertLessThan(try version(lower), try version(higher), "\(lower) < \(higher)")
            XCTAssertFalse(try version(higher) < version(lower), "\(higher) < \(lower)")
        }
        XCTAssertEqual(try version("2.0.3"), try version("2.0.003"))
        XCTAssertEqual(try version("2.0"), try version("2.0.0"))
        XCTAssertEqual(Set([try version("2"), try version("2.0.0")]).count, 1)
        XCTAssertNotEqual(try version("2.0"), try version("2.0-beta1"))
        XCTAssertFalse(try version("2.0") < version("2.0.0"))
    }

    private static let latestJSON = #"""
    {
      "html_url": "https://github.com/dingdangnao/Snoopy-Screensaver/releases/tag/2.0.003",
      "tag_name": "2.0.003", "name": "Snoopy 2.0 Beta 3", "draft": false, "prerelease": false,
      "body": "# Snoopy 2.0 Beta 3\r\n\r\n版本号 2.0.003\r\n\r\n## 更新内容\r\n\r\n- **修复**：开机启动\r\n\r\n## 下载\r\n\r\n<br>\r\n\r\n- 百度网盘\r\n\r\n---\r\n\r\n# Snoopy 2.0 Beta 3 (English)\r\n\r\nVersion 2.0.003\r\n\r\n## What's new\r\n\r\n- **Fixed**: Launch at Login\r\n\r\n## Download\r\n\r\n- Google Drive\r\n",
      "assets": [{
        "name": "Snoopy-2.0.003.pkg", "size": 8876976,
        "digest": "sha256:d6d2cc757537dd7e642228ff79a06307173843990149cf5be8fa76dfc4bcd473",
        "browser_download_url": "https://github.com/dingdangnao/Snoopy-Screensaver/releases/download/2.0.003/Snoopy-2.0.003.pkg"
      }]
    }
    """#

    private func latest() throws -> SnoopyRelease {
        try JSONDecoder().decode(SnoopyRelease.self, from: Data(Self.latestJSON.utf8))
    }

    func testTheLatestReleaseOffersItsVerifiedInstaller() throws {
        let release = try latest()
        XCTAssertEqual(release.version, try version("2.0.003"))
        let asset = try XCTUnwrap(release.verifiableInstaller)
        XCTAssertEqual(asset.name, "Snoopy-2.0.003.pkg")
        XCTAssertEqual(asset.sha256, "d6d2cc757537dd7e642228ff79a06307173843990149cf5be8fa76dfc4bcd473")

        XCTAssertEqual(SnoopyUpdate.evaluate(release, currentVersion: "2.0.002", skippedVersion: nil), .available(release))
        XCTAssertEqual(SnoopyUpdate.evaluate(release, currentVersion: "2.0-beta1", skippedVersion: "2.0.002"), .available(release))
        XCTAssertEqual(SnoopyUpdate.evaluate(release, currentVersion: "2.0.002", skippedVersion: "2.0.3"), .skipped(release))
        XCTAssertEqual(SnoopyUpdate.evaluate(release, currentVersion: "2.0.003", skippedVersion: nil), .upToDate)
        XCTAssertEqual(SnoopyUpdate.evaluate(release, currentVersion: "2.0.004", skippedVersion: nil), .upToDate)
        XCTAssertEqual(SnoopyUpdate.evaluate(release, currentVersion: "unknown", skippedVersion: nil), .upToDate)
    }

    func testDraftsPrereleasesAndUnverifiableAssetsAreNotInstalled() throws {
        let page = URL(string: "https://github.com/dingdangnao/Snoopy-Screensaver/releases/tag/2.1")!
        let download = URL(string: "https://github.com/dingdangnao/Snoopy-Screensaver/releases/download/2.1/x")!
        let digest = "sha256:" + String(repeating: "ab", count: 32)
        XCTAssertEqual(SnoopyUpdate.evaluate(SnoopyRelease(tagName: "2.1", pageURL: page, prerelease: true),
                                             currentVersion: "2.0", skippedVersion: nil), .upToDate)
        XCTAssertEqual(SnoopyUpdate.evaluate(SnoopyRelease(tagName: "2.1", pageURL: page, draft: true),
                                             currentVersion: "2.0", skippedVersion: nil), .upToDate)
        XCTAssertEqual(SnoopyUpdate.evaluate(SnoopyRelease(tagName: "nightly", pageURL: page),
                                             currentVersion: "2.0", skippedVersion: nil), .upToDate)

        func installer(_ assets: [SnoopyRelease.Asset]) -> String? {
            SnoopyRelease(tagName: "2.1", pageURL: page, assets: assets).verifiableInstaller?.name
        }
        let pack = SnoopyRelease.Asset(name: "Snoopy-AssetPack-2.0-Beta.pkg", size: 9, downloadURL: download, digest: digest)
        let other = SnoopyRelease.Asset(name: "Snoopy-2.1-update.pkg", size: 9, downloadURL: download, digest: digest)
        let exact = SnoopyRelease.Asset(name: "Snoopy-2.1.pkg", size: 9, downloadURL: download, digest: digest)
        XCTAssertEqual(installer([pack, other]), "Snoopy-2.1-update.pkg")
        XCTAssertEqual(installer([other, exact]), "Snoopy-2.1.pkg")
        XCTAssertNil(installer([pack]))
        XCTAssertNil(installer([other, SnoopyRelease.Asset(name: "Snoopy-2.1-intel.pkg", size: 9, downloadURL: download, digest: digest)]))
        XCTAssertNil(installer([SnoopyRelease.Asset(name: "Snoopy-2.1.zip", size: 9, downloadURL: download, digest: digest)]))
        XCTAssertNil(installer([SnoopyRelease.Asset(name: "Snoopy-2.1.pkg", size: 9, downloadURL: download, digest: nil)]))
        XCTAssertNil(installer([SnoopyRelease.Asset(name: "Snoopy-2.1.pkg", size: 9, downloadURL: download, digest: "sha1:abcd")]))
        XCTAssertNil(installer([SnoopyRelease.Asset(name: "Snoopy-2.1.pkg", size: 9,
                                                    downloadURL: URL(string: "http://example.com/Snoopy-2.1.pkg")!, digest: digest)]))
        XCTAssertNil(installer([SnoopyRelease.Asset(name: "Snoopy-2.1.pkg", size: SnoopyUpdate.maximumInstallerSize + 1,
                                                    downloadURL: download, digest: digest)]))
    }

    func testAutomaticChecksRunOncePerDay() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(SnoopyUpdate.isAutomaticCheckDue(lastCheck: nil, now: now))
        XCTAssertFalse(SnoopyUpdate.isAutomaticCheckDue(lastCheck: now.addingTimeInterval(-3600), now: now))
        XCTAssertTrue(SnoopyUpdate.isAutomaticCheckDue(lastCheck: now.addingTimeInterval(-SnoopyUpdate.automaticCheckInterval), now: now))
        XCTAssertTrue(SnoopyUpdate.isAutomaticCheckDue(lastCheck: now.addingTimeInterval(3600), now: now))
    }

    func testReleaseNotesFollowTheReaderAndLeaveOutDownloads() throws {
        let body = try XCTUnwrap(try latest().body)
        XCTAssertEqual(SnoopyUpdate.releaseNotes(body, language: "zh-Hans"), "版本号 2.0.003\n\n## 更新内容\n\n- **修复**：开机启动")
        XCTAssertEqual(SnoopyUpdate.releaseNotes(body, language: "zh-Hant"), SnoopyUpdate.releaseNotes(body, language: "zh-Hans"))
        let english = "Version 2.0.003\n\n## What's new\n\n- **Fixed**: Launch at Login"
        for language in ["en", "ja", "ko"] { XCTAssertEqual(SnoopyUpdate.releaseNotes(body, language: language), english) }
        // Notes in one language only are shown to everyone.
        XCTAssertEqual(SnoopyUpdate.releaseNotes("## Fixes\n- one\n\n\n- two\n", language: "zh-Hans"), "## Fixes\n- one\n\n- two")
        XCTAssertEqual(SnoopyUpdate.releaseNotes("## Fixes\n- one", language: "ja"), "## Fixes\n- one")
        XCTAssertEqual(SnoopyUpdate.releaseNotes("", language: "en"), "")
    }

    func testDigestIsCheckedAgainstTheFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("snoopy-digest-\(UUID().uuidString)")
        try Data("snoopy".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let url = URL(string: "https://example.com/Snoopy-1.pkg")!
        let wrong = SnoopyRelease.Asset(name: "Snoopy-1.pkg", size: 6, downloadURL: url,
                                        digest: "sha256:A6E8D0B7CFAA7A9E7ADBCC0F7F0E36FD2A1D9B0B4ED8C0E1B5A2D6B8F1C4E8B2")
        // The SHA-256 of "snoopy", computed independently of the code under test.
        let expected = "sha256:" + Self.sha256Snoopy
        XCTAssertTrue(try SnoopyUpdate.verifyDigest(of: file, matches: SnoopyRelease.Asset(name: "Snoopy-1.pkg", size: 6, downloadURL: url, digest: expected)))
        XCTAssertTrue(try SnoopyUpdate.verifyDigest(of: file, matches: SnoopyRelease.Asset(name: "Snoopy-1.pkg", size: 6, downloadURL: url, digest: expected.uppercased())))
        XCTAssertFalse(try SnoopyUpdate.verifyDigest(of: file, matches: wrong))
        XCTAssertFalse(try SnoopyUpdate.verifyDigest(of: file, matches: SnoopyRelease.Asset(name: "Snoopy-1.pkg", size: 6, downloadURL: url, digest: nil)))
    }

    private static let sha256Snoopy = "6d5ef1fdb68c5ab10b7c90f1796f711153c1134f75c778280bc67b1bf1d3e21c"

    private static let pkgutilOutput = """
    Package "Snoopy-2.0.003.pkg":
       Status: signed by a developer certificate issued by Apple for distribution
       Notarization: trusted by the Apple notary service
       Signed with a trusted timestamp on: 2026-12-04 05:59:25 +0000
       Certificate Chain:
        1. Developer ID Installer: AOGO Co., Ltd. (HUR49FVWF4)
           Expires: 2028-01-03 05:24:02 +0000
           ------------------------------------------------------------------------
        2. Developer ID Certification Authority
           Expires: 2031-09-17 00:00:00 +0000
           ------------------------------------------------------------------------
        3. Apple Root CA
           Expires: 2035-02-09 21:40:36 +0000

    """

    func testInstallerSignatureIsReadFromPkgutil() {
        XCTAssertEqual(SnoopyUpdate.installerSignature(pkgutilOutput: Self.pkgutilOutput),
                       SnoopyUpdate.InstallerSignature(teamIdentifier: SnoopyUpdate.publisherTeamIdentifier, notarized: true))
        let unnotarized = Self.pkgutilOutput.replacingOccurrences(of: "   Notarization: trusted by the Apple notary service\n", with: "")
        XCTAssertEqual(SnoopyUpdate.installerSignature(pkgutilOutput: unnotarized)?.notarized, false)
        let untrusted = Self.pkgutilOutput.replacingOccurrences(of: "issued by Apple for distribution", with: "not trusted by the system")
        XCTAssertNil(SnoopyUpdate.installerSignature(pkgutilOutput: untrusted))
        let application = Self.pkgutilOutput.replacingOccurrences(of: "Developer ID Installer", with: "Developer ID Application")
        XCTAssertNil(SnoopyUpdate.installerSignature(pkgutilOutput: application))
        XCTAssertNil(SnoopyUpdate.installerSignature(pkgutilOutput: "Package \"x.pkg\":\n   Status: no signature\n"))
    }
}
