import Foundation

#if os(iOS)
    import UIKit
#else
    import Security
#endif

/// This device among those that share a sync folder. The stored keys keep their first names: under another ID the device
/// would take the manifest it published itself for another device's.
public enum DeviceIdentity {
    public static var name: String {
        #if os(macOS)
            Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        #else
            UIDevice.current.name
        #endif
    }

    #if os(macOS)
        public static let id: UUID? = load()

        // Never seed this from standard defaults, which can arrive from another Mac.
        private static func load() -> UUID {
            let item: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: Bundle.main.bundleIdentifier ?? "ghotriw.Koro",
                kSecAttrAccount as String: "sync.peerUUID",
                kSecUseDataProtectionKeychain as String: true,
            ]
            var query = item
            query[kSecReturnData as String] = true
            var result: CFTypeRef?
            var status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound {
                let id = UUID()
                var attributes = item
                attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                attributes[kSecValueData as String] = Data(id.uuidString.utf8)
                status = SecItemAdd(attributes as CFDictionary, nil)
                if status == errSecSuccess { return id }
                // Another process may have created the item after our lookup.
                if status == errSecDuplicateItem {
                    status = SecItemCopyMatching(query as CFDictionary, &result)
                }
            }
            if status == errSecSuccess, let data = result as? Data,
                let id = UUID(uuidString: String(decoding: data, as: UTF8.self))
            {
                return id
            }

            // Ad-hoc builds have no Keychain access group. Keep their ID local to
            // this host, even when the ordinary application preferences are copied.
            print("Koro device identity: Keychain status \(status), using host preferences")
            let key = "koro.hostPeerUUID" as CFString
            if let value = CFPreferencesCopyValue(
                key, kCFPreferencesCurrentApplication,
                kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) as? String,
                let id = UUID(uuidString: value)
            {
                return id
            }
            let id = UUID()
            CFPreferencesSetValue(
                key, id.uuidString as CFString, kCFPreferencesCurrentApplication,
                kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
            return id
        }
    #else
        public static var id: UUID? {
            id(vendor: UIDevice.current.identifierForVendor, in: .standard)
        }
    #endif

    /// The stored ID, or a new one when there is none or it came from another device with a backup, which the vendor's ID
    /// tells. The system may not know that one, nor give the defaults, before the device is first unlocked after a
    /// restart: nothing is stored then, and without a stored ID there is none yet.
    public static func id(vendor: UUID?, in defaults: UserDefaults) -> UUID? {
        let vendorKey = "koro.vendorID"
        let idKey = "koro.peerUUID"
        let stored = defaults.string(forKey: idKey).flatMap(UUID.init(uuidString:))
        guard let vendor else { return stored }
        if let stored, defaults.string(forKey: vendorKey) == vendor.uuidString { return stored }
        let fresh = UUID()
        defaults.set(fresh.uuidString, forKey: idKey)
        defaults.set(vendor.uuidString, forKey: vendorKey)
        return fresh
    }
}
