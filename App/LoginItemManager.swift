import AppKit
import CoreServices
import ServiceManagement

/// Registration belongs to the installed app, never to a temporary build or
/// the compatibility helper nested inside the screen saver.
enum LoginItemManager {
    static var isInstalledApplication: Bool {
        let application = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        let candidates = [
            AssetPackSupport.userHomeURL.appendingPathComponent("Applications/Snoopy.app"),
            URL(fileURLWithPath: "/Applications/Snoopy.app"),
        ]
        return candidates.contains { $0.standardizedFileURL.resolvingSymlinksInPath() == application }
    }

    /// A record left by an earlier build (once installed as SNOOPY.app) keeps
    /// the bundle identifier, so SMAppService finds no item for this app and
    /// refuses to register one (EPERM). Only resetting every login item clears
    /// that record, so such installations get an ordinary per-user agent.
    static let agentLabel = "com.dingdangnao.snoopy.companion.login"
    static var agentURL: URL {
        AssetPackSupport.userHomeURL.appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")
    }

    private static var agentIsInstalled: Bool {
        guard let data = try? Data(contentsOf: agentURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let arguments = plist["ProgramArguments"] as? [String] else { return false }
        let current = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath().path
        return arguments.contains {
            URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path == current
        }
    }

    static var status: String {
        guard isInstalledApplication else { return "unavailable" }
        switch SMAppService.mainApp.status {
        case .enabled: return "enabled"
        case .requiresApproval: return "requiresApproval"
        case .notRegistered, .notFound: return agentIsInstalled ? "enabled" : "notRegistered"
        @unknown default: return agentIsInstalled ? "enabled" : "unavailable"
        }
    }

    static func setEnabled(_ enabled: Bool) throws {
        guard isInstalledApplication else {
            throw NSError(domain: "Snoopy.LoginItem", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: L("请先安装 Snoopy")])
        }
        let service = SMAppService.mainApp
        if enabled {
            guard service.status != .enabled, service.status != .requiresApproval else {
                try? removeAgent()
                return
            }
            let statusBefore = service.status
            do {
                try service.register()
                try? removeAgent()
            } catch {
                // Only fall back to a LaunchAgent when SMAppService has no
                // record for this bundle (legacy SNOOPY.app collision), never
                // to override an explicit user denial in System Settings.
                if statusBefore == .notFound || service.status == .notFound {
                    try installAgent()
                } else {
                    throw error
                }
            }
        } else {
            if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            }
            try removeAgent()
        }
    }

    /// Best-effort cleanup during uninstall, even if the app was moved/renamed.
    static func unregisterForUninstall() {
        let service = SMAppService.mainApp
        if service.status == .enabled || service.status == .requiresApproval {
            try? service.unregister()
        }
        try? removeAgent()
    }

    private static func installAgent() throws {
        // open -g launches through LaunchServices without taking focus; the
        // argument tells the app it was started at login.
        let plist: [String: Any] = [
            "Label": agentLabel,
            "ProgramArguments": ["/usr/bin/open", "-g", Bundle.main.bundleURL.path, "--args", "--background"],
            "RunAtLoad": true,
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try FileManager.default.createDirectory(at: agentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: agentURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: agentURL.path)
    }

    private static func removeAgent() throws {
        do { try FileManager.default.removeItem(at: agentURL) }
        catch CocoaError.fileNoSuchFile { }
    }

    static func openSettings() { SMAppService.openSystemSettingsLoginItems() }

    static func isAutomaticLaunch(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventID == kAEOpenApplication else { return false }
        let properties = event.paramDescriptor(forKeyword: keyAEPropData)
        // LaunchServices versions encode this either as the property enum or
        // as a keyed launch property. Accept both forms without guessing from
        // saved preferences: an ordinary manual launch must still show UI.
        return [keyAELaunchedAsLogInItem, keyAELaunchedAsServiceItem].contains { key in
            event.paramDescriptor(forKeyword: key) != nil
                || properties?.enumCodeValue == key
                || properties?.paramDescriptor(forKeyword: key) != nil
        }
    }
}
