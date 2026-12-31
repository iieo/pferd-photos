import Foundation
import Security

/// The master key with the session token, the key of the search notes and that of the list of locked albums. Nothing else in the
/// app stores them. `AfterFirstUnlock` because the backup also runs while the phone is locked, `ThisDeviceOnly` keeps them out
/// of device backups and iCloud Keychain.
nonisolated enum Keychain {
    enum Item: String {
        case session = "backup-session", search = "search-notes", locks = "locked-albums"

        /// The list of locked albums is part of a device backup. Without its key nobody would know after restoring what was locked.
        fileprivate var access: CFString { self == .locks ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }
    }

    struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { String(localized: "Der Schlüsselbund dieses Geräts hat die Anmeldung nicht angenommen. Starte das Gerät neu und versuche es noch einmal.") }
    }

    private static func query(_ item: Item) -> [CFString: Any] { [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: item.rawValue,
        kSecAttrAccount: "current",
        kSecAttrSynchronizable: false,
        kSecUseDataProtectionKeychain: true,
    ] }

    static func save(_ secret: Data, as item: Item = .session) throws {
        // What is there stays when the new one is not accepted.
        let new: [CFString: Any] = [kSecValueData: secret, kSecAttrAccessible: item.access]
        var status = SecItemUpdate(query(item) as CFDictionary, new as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(query(item).merging(new) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    /// `nil` when nobody is signed in. Throws while the phone was not unlocked since its last start.
    static func read(_ item: Item = .session) throws -> Data? {
        var query = query(item)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        case let status: throw Failure(status: status)
        }
    }

    static func delete(_ item: Item = .session) { SecItemDelete(query(item) as CFDictionary) }
}
