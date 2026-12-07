import AppKit
import Foundation
import Darwin

/// Non-secret, per-user coordination between Apple's saver host and our app.
enum SnoopyCompanionBridge {
    static let notification = Notification.Name("com.dingdangnao.snoopy.companion.command")
    static let stateNotification = Notification.Name("com.dingdangnao.snoopy.companion.state")
    static let settingsPresentedNotification = Notification.Name("com.dingdangnao.snoopy.companion.settingsPresented")
    /// Sound or volume changed in settings; playing views apply it at once.
    static let soundSettingsNotification = Notification.Name("com.dingdangnao.snoopy.soundSettingsChanged")

    /// Asks Snoopy wallpapers shown by the system (the wallpaper extension)
    /// to move on to their next scene.
    static let nextSceneNotification = Notification.Name("com.dingdangnao.snoopy.wallpaper.nextScene")

    static func postNextScene() {
        DistributedNotificationCenter.default().postNotificationName(
            nextSceneNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }

    static func postSoundSettingsChanged() {
        DistributedNotificationCenter.default().postNotificationName(
            soundSettingsNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }
    static let identifier = "com.dingdangnao.snoopy.companion"
    static var isCompanion: Bool { Bundle.main.bundleIdentifier == identifier }
    static var isDisabled: Bool { ProcessInfo.processInfo.environment["SNOOPY_DISABLE_COMPANION"] == "1" }
    static let runtimeRoot = (ProcessInfo.processInfo.environment["SNOOPY_RUNTIME_ROOT"].map { URL(fileURLWithPath: $0) }
        ?? AssetPackSupport.supportDirectory.appendingPathComponent("Runtime", isDirectory: true)
    )

    struct Usage: Codable {
        let id: String
        let pid: Int32
        let kind: String
        let createdAt: Date
    }
    struct Command: Codable {
        let command: String
        let createdAt: Date
    }

    static var applicationURL: URL? {
        if isCompanion { return Bundle.main.bundleURL }
        let owner = Bundle(for: BridgeBundleMarker.self)
        let candidates = [
            URL(fileURLWithPath: "/Applications/Snoopy.app"),
            AssetPackSupport.userHomeURL.appendingPathComponent("Applications/Snoopy.app"),
            owner.bundleURL.appendingPathComponent("Contents/Helpers/SnoopyCompanion.app"),
            AssetPackSupport.userHomeURL
                .appendingPathComponent("Library/Screen Savers/Snoopy.saver/Contents/Helpers/SnoopyCompanion.app"),
        ]
        return candidates.first {
            Bundle(url: $0)?.bundleIdentifier == identifier
                && FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent("Contents/MacOS/SnoopyCompanion").path)
        }
    }

    /// The system screen-saver host cannot write our Application Support
    /// directory. Launch Services carries this non-secret request directly to
    /// the app; acknowledgement means its existing settings window is visible.
    @MainActor
    static func openSettings(completion: @escaping (Bool) -> Void) {
        guard !isDisabled, let applicationURL else { completion(false); return }
        let requestID = UUID().uuidString
        var components = URLComponents()
        components.scheme = "snoopy-screensaver"
        components.host = "settings"
        components.queryItems = [URLQueryItem(name: "request", value: requestID)]
        guard let url = components.url else { completion(false); return }

        let center = DistributedNotificationCenter.default()
        var observer: NSObjectProtocol?
        var timeout: DispatchWorkItem?
        var finished = false
        let finish: @MainActor (Bool) -> Void = { success in
            guard !finished else { return }
            finished = true
            if let token = observer { center.removeObserver(token) }
            observer = nil
            timeout?.cancel()
            timeout = nil
            completion(success)
        }
        // Install the listener before opening the URL: an already running app
        // can present its settings and acknowledge immediately.
        observer = center.addObserver(forName: settingsPresentedNotification,
                                      object: requestID, queue: .main) { _ in
            MainActor.assumeIsolated { finish(true) }
        }
        let work = DispatchWorkItem { MainActor.assumeIsolated { finish(false) } }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 9, execute: work)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        NSWorkspace.shared.open([url], withApplicationAt: applicationURL,
                                configuration: configuration) { _, error in
            // Successful launch alone is insufficient; wait for the matching
            // settings-presented acknowledgement from the app.
            if error != nil { Task { @MainActor in finish(false) } }
        }
    }

    static func privateDirectory(_ name: String) throws -> URL {
        let url = runtimeRoot.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtimeRoot.path)
        return url
    }

    static func setUsage(id: String, active: Bool, kind: String) {
        // Wallpaper views are hosted in this app and are accounted for directly.
        // Apple's sandboxed saver host may only write inside its container, so
        // every attempt there is a guaranteed sandbox violation.
        guard !isCompanion, !isDisabled,
              ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil else { return }
        do {
            let directory = try privateDirectory("Usage")
            let url = directory.appendingPathComponent(safeName(id) + ".json")
            if active {
                let usage = Usage(id: id, pid: getpid(), kind: kind, createdAt: .now)
                try JSONEncoder().encode(usage).write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
            if active { send(command: "usageChanged") }
            else { DistributedNotificationCenter.default().postNotificationName(notification, object: "usageChanged", userInfo: nil, deliverImmediately: true) }
        } catch { /* No location, credential or path logging from host processes. */ }
    }

    static func activeUsage() -> [Usage] {
        guard let directory = try? privateDirectory("Usage"),
              let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return urls.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let usage = try? JSONDecoder().decode(Usage.self, from: data),
                  usage.createdAt.timeIntervalSinceNow > -120,
                  usage.pid > 0, kill(usage.pid, 0) == 0 else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return usage
        }
    }

    @discardableResult
    static func send(command: String) -> URL? {
        guard !isDisabled else { return nil }
        guard let directory = try? privateDirectory("Commands") else { return nil }
        let url = directory.appendingPathComponent(UUID().uuidString + ".json")
        guard let data = try? JSONEncoder().encode(Command(command: command, createdAt: .now)),
              (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        if isCompanion || NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: { !$0.isTerminated }) {
            DistributedNotificationCenter.default().postNotificationName(notification, object: nil, userInfo: nil, deliverImmediately: true)
        } else if let applicationURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.addsToRecentItems = false
            configuration.arguments = ["--background"]
            NSWorkspace.shared.openApplication(at: applicationURL, configuration: configuration) { _, _ in }
        }
        // Recover a notification racing the old app's idle exit. The durable
        // command remains until consumed, so this cannot execute it twice.
        if !isCompanion {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard FileManager.default.fileExists(atPath: url.path), let applicationURL else { return }
                if !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: { !$0.isTerminated }) {
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = false
                    configuration.addsToRecentItems = false
                    configuration.arguments = ["--background"]
                    NSWorkspace.shared.openApplication(at: applicationURL, configuration: configuration) { _, _ in }
                }
                DistributedNotificationCenter.default().postNotificationName(notification, object: nil, userInfo: nil, deliverImmediately: true)
            }
        }
        return url
    }

    static func takeCommands() -> [String] {
        guard let directory = try? privateDirectory("Commands"),
              let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        let commands: [(String, Command)] = urls.compactMap { url in
            defer { try? FileManager.default.removeItem(at: url) }
            guard let data = try? Data(contentsOf: url),
                  let value = try? JSONDecoder().decode(Command.self, from: data),
                  value.createdAt.timeIntervalSinceNow > -120 else { return nil }
            return (url.lastPathComponent, value)
        }
        return commands.sorted { lhs, rhs in
            lhs.1.createdAt == rhs.1.createdAt ? lhs.0 < rhs.0 : lhs.1.createdAt < rhs.1.createdAt
        }.map { $0.1.command }
    }

    static func storeCredential(provider: String, key: String) async throws {
        let payload = try JSONSerialization.data(withJSONObject: ["provider": provider, "key": key])
        let result = try await runCredentialProcess(arguments: ["--store-credential"], input: payload)
        guard result.status == 0 else {
            throw NSError(domain: "Snoopy", code: Int(result.status),
                          userInfo: [NSLocalizedDescriptionKey: result.json?["errorTitle"] as? String ?? L("API Key 保存失败")])
        }
        // A successful write in the saving process alone is insufficient. A
        // fresh process must read the committed pointer before the UI clears it.
        let expectedReadable = !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard try await credentialIsReadable(provider: provider) == expectedReadable else {
            throw NSError(domain: "Snoopy", code: 3, userInfo: [NSLocalizedDescriptionKey: L("API Key 保存后无法读取，请重试")])
        }
    }

    static func credentialIsReadable(provider: String) async throws -> Bool {
        guard !isDisabled else { return false }
        let result = try await runCredentialProcess(arguments: ["--check-credential", provider])
        guard (result.status == 0 || result.status == 3), let readable = result.json?["readable"] as? Bool else {
            throw NSError(domain: "Snoopy", code: Int(result.status),
                          userInfo: [NSLocalizedDescriptionKey: L("无法检查 API Key")])
        }
        return readable
    }

    private static func runCredentialProcess(arguments: [String], input payload: Data? = nil) async throws
        -> (status: Int32, json: [String: Any]?) {
        guard !isDisabled, let executable = applicationURL?.appendingPathComponent("Contents/MacOS/SnoopyCompanion") else {
            throw NSError(domain: "Snoopy", code: 1, userInfo: [NSLocalizedDescriptionKey: L("控制程序不可用")])
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let input = Pipe(), output = Pipe()
                process.executableURL = executable
                process.arguments = arguments
                process.standardInput = input
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    let timeout = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                    timeout.schedule(deadline: .now() + 45)
                    timeout.setEventHandler {
                        guard process.isRunning else { return }
                        process.terminate()
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
                            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                        }
                    }
                    timeout.resume()
                    defer { timeout.cancel() }
                    if let payload { try input.fileHandleForWriting.write(contentsOf: payload) }
                    try input.fileHandleForWriting.close()
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    continuation.resume(returning: (process.terminationStatus, json))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Opens the folder the unzipped AssetPack goes into. Creating and
    /// opening AssetPack itself had people drop AssetPack inside it.
    static func openAssetDirectory() {
        let directory = AssetPackSupport.placementDirectory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(directory)
        } catch { NSSound.beep() }
    }

    private static func safeName(_ value: String) -> String {
        value.filter { $0.isLetter || $0.isNumber || $0 == "-" }
    }
}

private final class BridgeBundleMarker: NSObject {}

/// The wallpapers WallpaperAgent (macOS 26+) shows on the desktop, lock
/// screen and screen saver, as its store records them.
enum SnoopySystemWallpaper {
    static let providerPrefix = "com.dingdangnao.snoopy."
    static var storeURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
    }

    /// The Wallpaper pane of System Settings, where Snoopy is chosen.
    static func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    /// The Screen Saver pane, where "Automatic" plays the wallpaper on.
    static func openScreenSaverSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.ScreenSaver-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    struct Selection: Equatable {
        var desktop = false
        var screenSaver = false
        var any: Bool { desktop || screenSaver }
    }

    /// Whether the desktop or the screen saver shows Snoopy.
    static var isSelected: Bool { selection.any }

    /// What the connected displays show, read from WallpaperAgent's store.
    static var selection: Selection {
        guard let data = try? Data(contentsOf: storeURL),
              let store = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return Selection() }
        let slots = SystemWallpaperStore.activeSlots(store: store, displays: connectedDisplayUUIDs)
        func showsSnoopy(_ slot: [String: Any]) -> Bool {
            SystemWallpaperStore.providers(slot).contains { $0.hasPrefix(providerPrefix) }
        }
        return Selection(desktop: slots.desktop.contains(where: showsSnoopy),
                         screenSaver: slots.idle.contains(where: showsSnoopy))
    }

    /// The UUIDs the store keys displays by, for every display connected now.
    static var connectedDisplayUUIDs: [String] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return [] }
        return displays.prefix(Int(count)).compactMap { display in
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else { return nil }
            return CFUUIDCreateString(nil, uuid) as String?
        }
    }
}
