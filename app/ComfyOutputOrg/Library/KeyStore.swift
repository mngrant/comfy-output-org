import Foundation
import Security

/// Where one key is kept: the Runpod key, or the key of an encrypted library. Tests use one in memory.
protocol KeyStore: Sendable {
    /// Doesn't read the key itself, so macOS never asks for permission.
    var hasKey: Bool { get }
    func read() throws -> String?
    func save(_ key: String) throws
    func remove() throws
}

struct KeychainKeyStore: KeyStore {
    struct Failure: Error, LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "The Keychain didn’t allow it (\(status)). Unlock your Mac’s login keychain, then try again." }
    }

    var service = "runpod"
    var account = "Runpod API key"
    var label = "Runpod API key"

    /// Every encrypted library has its own key.
    static func library(_ id: String) -> KeychainKeyStore { KeychainKeyStore(service: "library", account: id, label: "Library key") }

    private var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "\(Bundle.main.bundleIdentifier ?? "comfy-output-org").\(service)", kSecAttrAccount: account]
    }

    /// Tests run inside the app and must never reach the real Keychain.
    private func check() throws { if ComfyOutputOrgApp.isTesting { throw Failure(status: errSecNotAvailable) } }

    var hasKey: Bool {
        (try? check()) != nil && SecItemCopyMatching(item.merging([kSecReturnAttributes: true]) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    func read() throws -> String? {
        try check()
        var found: CFTypeRef?
        let status = SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data else { throw Failure(status: status) }
        return String(data: data, encoding: .utf8)
    }

    func save(_ key: String) throws {
        try check()
        let data = Data(key.utf8)
        var status = SecItemUpdate(item as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            let new: [CFString: Any] = [kSecValueData: data, kSecAttrLabel: "Comfy Output Org: \(label)", kSecAttrSynchronizable: false]
            status = SecItemAdd(item.merging(new) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    func remove() throws {
        try check()
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}
