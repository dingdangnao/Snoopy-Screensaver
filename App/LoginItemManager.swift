import AppKit
import CoreServices
import ServiceManagement

/// Registration belongs to the installed app, never to a temporary build or
/// the compatibility helper nested inside the screen saver.
enum LoginItemManager {
    static var isInstalledApplication: Bool {
        let application = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        let candidates = [
            AssetPackSupport.userHomeURL.appendingPathComponent("Applications/SNOOPY.app"),
            URL(fileURLWithPath: "/Applications/SNOOPY.app"),
        ]
        return candidates.contains { $0.standardizedFileURL.resolvingSymlinksInPath() == application }
    }

    static var status: String {
        guard isInstalledApplication else { return "unavailable" }
        switch SMAppService.mainApp.status {
        case .enabled: return "enabled"
        case .notRegistered: return "notRegistered"
        case .requiresApproval: return "requiresApproval"
        case .notFound: return "notFound"
        @unknown default: return "unavailable"
        }
    }

    static func setEnabled(_ enabled: Bool) throws {
        guard isInstalledApplication else {
            throw NSError(domain: "SNOOPY.LoginItem", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: L("请先安装 SNOOPY")])
        }
        let service = SMAppService.mainApp
        if enabled {
            guard service.status != .enabled, service.status != .requiresApproval else { return }
            try service.register()
        } else {
            guard service.status != .notRegistered, service.status != .notFound else { return }
            try service.unregister()
        }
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
