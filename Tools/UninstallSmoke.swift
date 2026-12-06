import AppKit
import Foundation

// Runs the uninstaller's file work on a made-up home folder:
//   xcrun swiftc -swift-version 5 -parse-as-library -framework AppKit -framework AVFoundation -framework ScreenSaver \
//     Sources/SnoopyTVCore/*.swift App/Uninstaller.swift Tools/UninstallSmoke.swift -o /tmp/UninstallSmoke
// Nothing outside a temporary folder is moved; one preference domain of its own is written and removed.
@main
struct UninstallSmoke {
    static func main() throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appendingPathComponent("snoopy-uninstall-\(UUID().uuidString)")
        let home = base.appendingPathComponent("home"), root = base.appendingPathComponent("root")
        let trash = base.appendingPathComponent("Trash")
        defer { try? manager.removeItem(at: base) }
        func bundle(_ url: URL, _ identifier: String) throws {
            try manager.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            let plist: NSDictionary = ["CFBundleIdentifier": identifier, "CFBundlePackageType": url.pathExtension == "app" ? "APPL" : "BNDL"]
            plist.write(to: url.appendingPathComponent("Contents/Info.plist"), atomically: true)
        }
        func file(_ url: URL) throws {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        try manager.createDirectory(at: trash, withIntermediateDirectories: true)
        try bundle(home.appendingPathComponent("Library/Screen Savers/Snoopy.saver"), SnoopyUninstaller.saverIdentifier)
        try bundle(home.appendingPathComponent("Library/Screen Savers/Other.saver"), "com.example.other")
        try bundle(home.appendingPathComponent("Applications/Snoopy copy.app"), SnoopyUninstaller.applicationIdentifier)
        try bundle(root.appendingPathComponent("Applications/Snoopy.app"), SnoopyUninstaller.applicationIdentifier)
        try bundle(root.appendingPathComponent("Applications/Other.app"), "com.example.app")
        let support = home.appendingPathComponent("Library/Application Support/Snoopy")
        let pack = support.appendingPathComponent("AssetPack")
        for name in ["AssetPack/asset-index.json", "Runtime/Commands/a.json", "Weather/cache.json", "Backups/Old.app/x", ".asset-install.lock"] {
            try file(support.appendingPathComponent(name))
        }
        let domain = "com.dingdangnao.snoopy.uninstall-smoke"
        UserDefaults.standard.setPersistentDomain(["SnoopyValue": 1], forName: domain)
        let library = home.appendingPathComponent("Library")
        let caches = ["Caches/\(SnoopyUninstaller.applicationIdentifier)/Cache.db",
                      "HTTPStorages/\(SnoopyUninstaller.applicationIdentifier)/httpstorages.sqlite",
                      "LaunchAgents/\(SnoopyUninstaller.loginAgentLabel).plist",
                      "Preferences/\(domain).plist"]
        for name in caches { try file(library.appendingPathComponent(name)) }
        try file(library.appendingPathComponent("Caches/com.example.other/keep"))

        var failures: [String] = []
        func check(_ condition: Bool, _ message: String) { if !condition { failures.append(message) } }
        for removesPack in [false, true] {
            var uninstaller = SnoopyUninstaller(home: home, supportDirectory: support, assetPack: pack,
                                                removesAssetPack: removesPack, preferenceDomains: [domain], runningBundle: nil)
            uninstaller.root = root
            uninstaller.touchesSystem = false
            uninstaller.moveToTrash = { url in
                try manager.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent))
            }
            let outcome = uninstaller.perform()
            check(outcome.failed.isEmpty, "failures: \(outcome.failed)")
            if !removesPack {
                check(Set(outcome.trashed.map(\.lastPathComponent)) == ["Snoopy.saver", "Snoopy copy.app", "Snoopy.app"],
                      "trashed \(outcome.trashed.map(\.lastPathComponent))")
                check(manager.fileExists(atPath: pack.appendingPathComponent("asset-index.json").path), "asset pack kept")
                check(manager.fileExists(atPath: support.path), "support folder kept around the pack")
                check(((try? manager.contentsOfDirectory(atPath: support.path)) ?? []) == ["AssetPack"], "only the pack left")
            } else {
                check(outcome.trashed.map(\.lastPathComponent) == ["AssetPack"], "pack trashed: \(outcome.trashed)")
                check(!manager.fileExists(atPath: support.path), "support folder removed")
            }
        }
        check(manager.fileExists(atPath: home.appendingPathComponent("Library/Screen Savers/Other.saver").path), "other saver kept")
        check(manager.fileExists(atPath: root.appendingPathComponent("Applications/Other.app").path), "other app kept")
        check(manager.fileExists(atPath: library.appendingPathComponent("Caches/com.example.other/keep").path), "other cache kept")
        for name in caches { check(!manager.fileExists(atPath: library.appendingPathComponent(name).path), "\(name) removed") }
        check(UserDefaults.standard.persistentDomain(forName: domain)?.isEmpty ?? true, "preference domain removed")
        // cfprefsd writes the emptied domain to the real Preferences folder
        // some seconds later; delete it once it has.
        let real = manager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/\(domain).plist")
        for _ in 0..<60 where manager.fileExists(atPath: real.path) {
            if (NSDictionary(contentsOf: real)?.count ?? 0) == 0 { try? manager.removeItem(at: real); break }
            usleep(250_000)
        }
        if failures.isEmpty { print("PASS uninstall smoke") } else { failures.forEach { print("FAIL", $0) }; exit(1) }
    }
}
