import AppKit
import CoreServices

/// Verify the login launch event without registering a real system login item.
@main
enum CompanionLaunchPolicySmoke {
    static func main() throws {
        let manual = event()
        try require(!LoginItemManager.isAutomaticLaunch(nil), "missing event is a manual launch")
        try require(!LoginItemManager.isAutomaticLaunch(manual), "ordinary open must show settings")
        let login = event()
        login.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyAEPropData)
        try require(LoginItemManager.isAutomaticLaunch(login), "login item must stay in background")
        let service = event()
        service.setParam(NSAppleEventDescriptor(boolean: true), forKeyword: keyAELaunchedAsServiceItem)
        try require(LoginItemManager.isAutomaticLaunch(service), "service launch must stay in background")
        let keyedLogin = event()
        let properties = NSAppleEventDescriptor.record()
        properties.setDescriptor(NSAppleEventDescriptor(boolean: true), forKeyword: keyAELaunchedAsLogInItem)
        keyedLogin.setParam(properties, forKeyword: keyAEPropData)
        try require(LoginItemManager.isAutomaticLaunch(keyedLogin), "keyed login property must be accepted")
        let unrelated = NSAppleEventDescriptor.appleEvent(withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEReopenApplication), targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        unrelated.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyAEPropData)
        try require(!LoginItemManager.isAutomaticLaunch(unrelated), "reopening is not a login launch")
        try require(!LoginItemManager.isInstalledApplication && LoginItemManager.status == "unavailable",
                    "test executable must never register a real login item")
        print("launch policy OK: manual, login, service, keyed login, reopen, installation guard")
    }

    private static func event() -> NSAppleEventDescriptor {
        NSAppleEventDescriptor.appleEvent(withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication), targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw NSError(domain: "CompanionLaunchPolicySmoke", code: 1,
                                            userInfo: [NSLocalizedDescriptionKey: message]) }
    }
}
