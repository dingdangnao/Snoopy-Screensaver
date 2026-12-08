import AppKit
import Foundation

/// Removes Snoopy from this Mac when settings ask for it. Programs and the
/// asset pack go to the Trash; settings, caches and runtime files are deleted.
/// Apple's wallpaper store is never written: once the extension is gone and
/// WallpaperAgent restarts, the system no longer offers Snoopy.
struct SnoopyUninstaller {
    static let applicationIdentifier = "com.dingdangnao.snoopy.companion"
    static let saverIdentifier = "com.dingdangnao.screensaver.snoopy"
    static let extensionIdentifier = "com.dingdangnao.snoopy.wallpaper"
    static let loginAgentLabel = "com.dingdangnao.snoopy.companion.login"

    /// The user's home and the volume root; a smoke test points both elsewhere.
    var home: URL
    var root = URL(fileURLWithPath: "/", isDirectory: true)
    var supportDirectory: URL
    var assetPack: URL
    var removesAssetPack: Bool
    var preferenceDomains: [String]
    /// The bundle of the running app, when it lies outside the usual places.
    var runningBundle: URL?
    /// Ends processes, unregisters bundles and restarts WallpaperAgent.
    var touchesSystem = true
    var moveToTrash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    struct Outcome {
        var trashed: [URL] = []
        var failed: [URL] = []
    }

    static func current(removingAssetPack: Bool) -> SnoopyUninstaller {
        let running = Bundle.main.bundleIdentifier == applicationIdentifier ? Bundle.main.bundleURL : nil
        return SnoopyUninstaller(
            home: AssetPackSupport.userHomeURL,
            supportDirectory: AssetPackSupport.supportDirectory,
            assetPack: AssetPackSupport.runtimeRoot,
            removesAssetPack: removingAssetPack,
            preferenceDomains: [SnoopyPreferences.suiteName, applicationIdentifier, saverIdentifier],
            runningBundle: running)
    }

    /// Installed copies of the app and the screen saver, found by identifier
    /// so that a renamed copy goes too and nothing else does.
    var bundles: [URL] {
        let manager = FileManager.default
        let folders = [home.appendingPathComponent("Library/Screen Savers", isDirectory: true),
                       root.appendingPathComponent("Library/Screen Savers", isDirectory: true),
                       home.appendingPathComponent("Applications", isDirectory: true),
                       root.appendingPathComponent("Applications", isDirectory: true)]
        var found: [URL] = []
        for folder in folders {
            for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? []
            where name.hasSuffix(".app") || name.hasSuffix(".saver") {
                let url = folder.appendingPathComponent(name, isDirectory: true)
                if Self.isSnoopy(url) { found.append(url) }
            }
        }
        // A nested companion (the saver's helper) goes with its saver.
        if let runningBundle, Self.isSnoopy(runningBundle) {
            let resolvedRunning = runningBundle.standardizedFileURL.resolvingSymlinksInPath().path
            let covered = found.contains { bundle in
                let resolved = bundle.standardizedFileURL.resolvingSymlinksInPath().path
                return resolved == resolvedRunning || resolvedRunning.hasPrefix(resolved + "/")
            }
            if !covered { found.append(runningBundle) }
        }
        var seen = Set<String>()
        return found.filter { seen.insert($0.resolvingSymlinksInPath().path).inserted }
    }

    static func isSnoopy(_ bundle: URL) -> Bool {
        let identifier = Bundle(url: bundle)?.bundleIdentifier
            ?? (NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))?["CFBundleIdentifier"] as? String)
        return identifier == applicationIdentifier || identifier == saverIdentifier
    }

    /// Files that are only settings, caches or runtime state.
    var leftovers: [URL] {
        let library = home.appendingPathComponent("Library", isDirectory: true)
        var urls: [URL] = []
        let manager = FileManager.default
        for name in (try? manager.contentsOfDirectory(atPath: supportDirectory.path)) ?? [] {
            let url = supportDirectory.appendingPathComponent(name)
            if url.standardizedFileURL == assetPack.standardizedFileURL { continue }
            urls.append(url)
        }
        urls += [
            library.appendingPathComponent("Caches/\(Self.applicationIdentifier)"),
            library.appendingPathComponent("HTTPStorages/\(Self.applicationIdentifier)"),
            library.appendingPathComponent("HTTPStorages/\(Self.applicationIdentifier).binarycookies"),
            library.appendingPathComponent("Saved Application State/\(Self.applicationIdentifier).savedState"),
            library.appendingPathComponent("LaunchAgents/\(Self.loginAgentLabel).plist"),
            library.appendingPathComponent("Containers/\(Self.extensionIdentifier)"),
        ]
        urls += preferenceDomains.map { library.appendingPathComponent("Preferences/\($0).plist") }
        let byHostDir = library.appendingPathComponent("Preferences/ByHost", isDirectory: true)
        for name in (try? manager.contentsOfDirectory(atPath: byHostDir.path)) ?? []
        where name.hasPrefix("\(Self.saverIdentifier).") && name.hasSuffix(".plist") {
            urls.append(byHostDir.appendingPathComponent(name))
        }
        return urls
    }

    /// Ends what runs from Snoopy's bundles, then removes them.
    func perform() -> Outcome {
        var outcome = Outcome()
        // Started first: cfprefsd takes some seconds to write the emptied files.
        clearPreferences()
        let bundles = self.bundles
        if touchesSystem {
            let current = ProcessInfo.processInfo.processIdentifier
            for application in NSRunningApplication.runningApplications(withBundleIdentifier: Self.applicationIdentifier)
            where application.processIdentifier != current {
                application.forceTerminate()
            }
            // The extension and the screen saver host keep Snoopy's code loaded.
            Self.run("/usr/bin/pkill", ["-x", "-u", String(getuid()), "SnoopyWallpaper"])
            Self.run("/usr/bin/pkill", ["-x", "-u", String(getuid()), "legacyScreenSaver"])
            for bundle in bundles {
                for appex in Self.extensions(in: bundle) { Self.run("/usr/bin/pluginkit", ["-r", appex.path]) }
                Self.run(Self.lsregister, ["-u", bundle.path])
            }
        }
        for bundle in bundles {
            if trash(bundle) { outcome.trashed.append(bundle) } else { outcome.failed.append(bundle) }
        }
        if removesAssetPack, FileManager.default.fileExists(atPath: assetPack.path) {
            if trash(assetPack) { outcome.trashed.append(assetPack) } else { outcome.failed.append(assetPack) }
        }
        if touchesSystem {
            // Restart WallpaperAgent BEFORE removing leftovers so it cannot
            // respawn SnoopyWallpaper and recreate the deleted container.
            Self.run("/usr/bin/pkill", ["-x", "-u", String(getuid()), "WallpaperAgent"])
            Self.run("/usr/bin/pkill", ["-x", "-u", String(getuid()), "SnoopyWallpaper"])
        }
        removeLeftovers()
        return outcome
    }

    /// Safe to repeat: runs again right before the app exits, in case
    /// something wrote a file while the final message was open.
    func removeLeftovers() {
        clearPreferences()
        let manager = FileManager.default
        let preferenceFiles = Set(self.preferenceFiles.map(\.path))
        for url in leftovers where !preferenceFiles.contains(url.path)
            && (manager.fileExists(atPath: url.path) || (try? url.checkResourceIsReachable()) == true) {
            try? manager.removeItem(at: url)
        }
        removePreferenceFiles()
        // An emptied support folder goes too; a kept asset pack keeps it.
        _ = rmdir(supportDirectory.path)
    }

    private var preferenceFiles: [URL] {
        preferenceDomains.map { home.appendingPathComponent("Library/Preferences/\($0).plist") }
    }

    /// Empties the domains that still hold values. cfprefsd writes the
    /// emptied file some seconds later; deleting it before then would only
    /// see it come back.
    private func clearPreferences() {
        for domain in preferenceDomains where !(UserDefaults.standard.persistentDomain(forName: domain)?.isEmpty ?? true) {
            UserDefaults.standard.removePersistentDomain(forName: domain)
            CFPreferencesAppSynchronize(domain as CFString)
        }
    }

    /// Deletes each preference file once cfprefsd has emptied it.
    private func removePreferenceFiles() {
        let manager = FileManager.default
        var pending = preferenceFiles
        let deadline = Date().addingTimeInterval(15)
        while !pending.isEmpty {
            pending.removeAll { url in
                guard manager.fileExists(atPath: url.path) else { return true }
                guard (NSDictionary(contentsOf: url)?.count ?? 0) == 0 || Date() > deadline else { return false }
                try? manager.removeItem(at: url)
                return true
            }
            if !pending.isEmpty { usleep(250_000) }
        }
    }

    private func trash(_ url: URL) -> Bool {
        let manager = FileManager.default
        if (try? moveToTrash(url)) != nil { return true }
        return !manager.fileExists(atPath: url.path)
    }

    private static func extensions(in bundle: URL) -> [URL] {
        let manager = FileManager.default
        var folders = [bundle.appendingPathComponent("Contents/Extensions")]
        let helpers = bundle.appendingPathComponent("Contents/Helpers")
        for name in (try? manager.contentsOfDirectory(atPath: helpers.path)) ?? [] where name.hasSuffix(".app") {
            folders.append(helpers.appendingPathComponent(name).appendingPathComponent("Contents/Extensions"))
        }
        return folders.flatMap { folder in
            ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0.hasSuffix(".appex") }
                .map { folder.appendingPathComponent($0) }
        }
    }

    private static let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    @discardableResult
    private static func run(_ tool: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
