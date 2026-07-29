import Foundation
import Security
import CryptoKit

public struct KeyStore: Sendable {
    public var authToken: Data?
    public var sealPrivateKey: Curve25519.KeyAgreement.PrivateKey?
    public var deviceID: String?

    public init(
        authToken: Data? = nil,
        sealPrivateKey: Curve25519.KeyAgreement.PrivateKey? = nil,
        deviceID: String? = nil
    ) {
        self.authToken = authToken
        self.sealPrivateKey = sealPrivateKey
        self.deviceID = deviceID
    }

    private static let service = "org.transfermeit.client"

    public static func load() throws -> KeyStore {
        var store = KeyStore()
        store.authToken = try readItem(account: "authToken")
        if let keyData = try readItem(account: "sealPrivateKey") {
            store.sealPrivateKey = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: keyData)
        }
        if let idData = try readItem(account: "deviceID") {
            store.deviceID = String(data: idData, encoding: .utf8)
        }
        return store
    }

    public func save() throws {
        try Self.writeItem(account: "authToken", data: authToken)
        try Self.writeItem(account: "sealPrivateKey", data: sealPrivateKey?.rawRepresentation)
        try Self.writeItem(account: "deviceID", data: deviceID.map { Data($0.utf8) })
    }

    public func delete() throws {
        for account in ["authToken", "sealPrivateKey", "deviceID"] {
            try Self.deleteItem(account: account)
        }
    }

    private static func readItem(account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        default: throw TransferKitError.keychain(status)
        }
    }

    private static func writeItem(account: String, data: Data?) throws {
        guard let data else {
            try deleteItem(account: account)
            return
        }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let existing = SecItemCopyMatching(base as CFDictionary, nil)
        switch existing {
        case errSecSuccess:
            let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            guard status == errSecSuccess else { throw TransferKitError.keychain(status) }
        case errSecItemNotFound:
            var attributes = base
            attributes[kSecValueData as String] = data
            let status = SecItemAdd(attributes as CFDictionary, nil)
            guard status == errSecSuccess else { throw TransferKitError.keychain(status) }
        default:
            throw TransferKitError.keychain(existing)
        }
    }

    private static func deleteItem(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw TransferKitError.keychain(status)
        }
    }
}
