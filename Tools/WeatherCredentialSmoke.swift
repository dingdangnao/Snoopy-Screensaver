import Foundation
import Security

/// Real login-Keychain regression coverage using only a unique dummy service
/// and isolated preferences. Compile with core + App/WeatherRuntime.swift;
/// compile a second copy with -D LEGACY_CREDENTIAL_OWNER to simulate an update.
/// No credential values are accepted from arguments or printed.
@main struct WeatherCredentialSmoke {
    private static let provider = SnoopyWeatherProvider.caiyun
    private static let accountKey = "SnoopyCredentialAccount.caiyun"
    private static let first = "snoopy-fixture-only-first"
    private static let second = "snoopy-fixture-only-replacement"

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 3,
              args[2].hasPrefix("com.dingdangnao.snoopy.credential-smoke."),
              let suite = ProcessInfo.processInfo.environment["SNOOPY_PREFERENCES_SUITE"],
              suite.hasPrefix("com.dingdangnao.snoopy.credential-smoke.") else {
            throw fail("isolated service and preferences are required")
        }
        let service = args[2], mode = args[1]
        var result: [String: Any] = ["mode": mode, "credentialsPrinted": false]
        SecKeychainSetUserInteractionAllowed(false)
        switch mode {
        case "seed-legacy":
            #if LEGACY_CREDENTIAL_OWNER
            let query = itemQuery(service: service, account: provider.rawValue)
            var trusted: SecTrustedApplication?
            try require(SecTrustedApplicationCreateFromPath(nil, &trusted) == errSecSuccess, "trusted application")
            var access: SecAccess?
            try require(SecAccessCreate("Snoopy credential test" as CFString, [trusted!] as CFArray, &access) == errSecSuccess, "access")
            var item = query
            item[kSecValueData as String] = Data(first.utf8)
            item[kSecAttrAccess as String] = access
            try require(SecItemAdd(item as CFDictionary, nil) == errSecSuccess, "seed")
            SnoopyPreferences.defaults.removeObject(forKey: accountKey)
            SnoopyPreferences.setCredentialPresent(true, for: provider)
            SnoopyPreferences.defaults.synchronize()
            result["seeded"] = true
            #else
            throw fail("seed must use the legacy binary")
            #endif
        case "read-denied":
            do {
                _ = try WeatherCredentialStore.read(provider: provider, serviceName: service)
                throw fail("a different ad-hoc executable unexpectedly read the item")
            } catch SnoopyWeatherError.credentialAccess(let status) {
                result["status"] = status
                try require(!SnoopyPreferences.hasCredential(for: provider), "stale availability was not cleared")
                result["staleSavedFlagCleared"] = true
            }
        case "save-new", "replace":
            let previous = SnoopyPreferences.defaults.string(forKey: accountKey)
            try WeatherCredentialStore.save(provider: provider.rawValue, key: mode == "replace" ? second : first, serviceName: service)
            let current = SnoopyPreferences.defaults.string(forKey: accountKey)
            try require(current?.hasPrefix("caiyun.") == true && current != previous, "new account pointer")
            try require(SnoopyPreferences.hasCredential(for: provider), "new availability")
            var lookup = itemQuery(service: service, account: provider.rawValue)
            lookup[kSecReturnAttributes as String] = true
            try require(SecItemCopyMatching(lookup as CFDictionary, nil) == errSecSuccess, "legacy item was modified or removed")
            result["newPointerCommitted"] = true
            result["legacyItemPreserved"] = true
        case "read-first", "read-replacement":
            let value = try WeatherCredentialStore.read(provider: provider, serviceName: service)
            try require(value == (mode == "read-first" ? first : second), "wrong value returned")
            try require(SnoopyPreferences.hasCredential(for: provider), "readable item was not marked available")
            var allowed: DarwinBoolean = true
            SecKeychainGetUserInteractionAllowed(&allowed)
            try require(!allowed.boolValue, "read changed caller's interaction policy")
            result["readableAfterProcessRestart"] = true
            result["callerInteractionPolicyPreserved"] = true
        case "clear":
            try WeatherCredentialStore.save(provider: provider.rawValue, key: "", serviceName: service)
            try require(SnoopyPreferences.defaults.string(forKey: accountKey) == "", "clear tombstone missing")
            result["cleared"] = true
        case "read-missing":
            do {
                _ = try WeatherCredentialStore.read(provider: provider, serviceName: service)
                throw fail("cleared credential resurrected a legacy item")
            } catch SnoopyWeatherError.missingKey {
                try require(!SnoopyPreferences.hasCredential(for: provider), "cleared item marked saved")
                result["clearedCredentialDoesNotFallbackToLegacy"] = true
            }
        case "cleanup":
            for _ in 0..<20 {
                var item: SecKeychainItem?
                let lookup = SecKeychainFindGenericPassword(nil, UInt32(service.utf8.count), service, 0, nil, nil, nil, &item)
                if lookup == errSecItemNotFound { break }
                try require(lookup == errSecSuccess && item != nil, "cleanup lookup")
                try require(SecKeychainItemDelete(item!) == errSecSuccess, "cleanup deletion")
            }
            SnoopyPreferences.defaults.removePersistentDomain(forName: suite)
            SnoopyPreferences.defaults.synchronize()
            result["isolatedItemsRemoved"] = true
        default: throw fail("unknown mode")
        }
        result["passed"] = true
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]))
        FileHandle.standardOutput.write(Data([10]))
    }

    private static func itemQuery(service: String, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
    private static func require(_ value: Bool, _ message: String) throws { if !value { throw fail(message) } }
    private static func fail(_ message: String) -> Error {
        NSError(domain: "WeatherCredentialSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
