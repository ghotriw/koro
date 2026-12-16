#if os(macOS)
    import Foundation
    import Security

    enum MacPeerIdentity {
        // Never seed this from standard defaults, which can arrive from another Mac.
        static func load() -> UUID {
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
            print("Koro peer identity: Keychain status \(status), using host preferences")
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
    }
#endif
