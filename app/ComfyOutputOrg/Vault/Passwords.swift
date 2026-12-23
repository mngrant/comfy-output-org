import AppKit
import Foundation
import Security

/// Keeps the library's password. A protocol, so tests never touch the real Keychain.
protocol PasswordStoring: Sendable {
    func password(for library: String) throws -> String?
    func save(_ password: String, for library: String) throws
    func remove(for library: String) throws
}

struct KeychainFailure: Error, LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        "The password couldn’t be read from or saved in this Mac’s Keychain (\((SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"))."
    }
}

/// This Mac's Keychain. The item never syncs to other devices.
///
/// The newer kind of Keychain item can be tied to this device, but needs an app signed with a developer team. Without
/// one, the item goes in the login Keychain, where macOS asks again after each rebuild.
struct KeychainPasswords: PasswordStoring {
    var service = "\(Bundle.main.bundleIdentifier ?? "imageorg").library"

    private func query(_ library: String, deviceOnly: Bool) -> [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: library,
                                      kSecAttrSynchronizable: false]
        if deviceOnly { query[kSecUseDataProtectionKeychain] = true }
        return query
    }

    private static func isUnavailable(_ status: OSStatus) -> Bool { status == errSecMissingEntitlement || status == errSecNotAvailable }

    func password(for library: String) throws -> String? {
        for deviceOnly in [true, false] {
            var query = query(library, deviceOnly: deviceOnly), result: CFTypeRef?
            query[kSecReturnData] = true
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess { return (result as? Data).map { String(decoding: $0, as: UTF8.self) } }
            if status != errSecItemNotFound, !(deviceOnly && Self.isUnavailable(status)) { throw KeychainFailure(status: status) }
        }
        return nil
    }

    func save(_ password: String, for library: String) throws {
        try remove(for: library)
        var last = errSecSuccess
        for deviceOnly in [true, false] {
            var item = query(library, deviceOnly: deviceOnly)
            item[kSecValueData] = Data(password.utf8)
            item[kSecAttrLabel] = "Comfy Output Org library"
            if deviceOnly { item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly }
            last = SecItemAdd(item as CFDictionary, nil)
            if last == errSecSuccess { return }
            if !(deviceOnly && Self.isUnavailable(last)) { break }
        }
        throw KeychainFailure(status: last)
    }

    func remove(for library: String) throws {
        for deviceOnly in [true, false] {
            let status = SecItemDelete(query(library, deviceOnly: deviceOnly) as CFDictionary)
            if status != errSecSuccess, status != errSecItemNotFound, !(deviceOnly && Self.isUnavailable(status)) { throw KeychainFailure(status: status) }
        }
    }
}

enum RecoveryPassword {
    /// No 0, O, 1 or I, which look alike on paper. 32 choices, so every random byte is used evenly.
    static let letters = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")

    /// 30 characters, about 150 bits: far beyond guessing.
    static func make() -> String {
        var bytes = [UInt8](repeating: 0, count: 30)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "macOS has no random numbers")
        return grouped(bytes.map { letters[Int($0) % letters.count] })
    }

    /// Accepts what people type: small letters, spaces, other dashes or none.
    static func tidy(_ typed: String) -> String { grouped(typed.uppercased().filter { $0.isLetter || $0.isNumber }) }

    private static func grouped(_ characters: some Collection<Character>) -> String {
        let all = Array(characters)
        return stride(from: 0, to: all.count, by: 5).map { String(all[$0..<min($0 + 5, all.count)]) }.joined(separator: "-")
    }
}

/// Copies the recovery password without leaving it around: it stays on this Mac, and is cleared after a minute and at quit.
@MainActor @Observable
final class SecretClipboard {
    /// True until it is cleared.
    private(set) var isHolding = false
    @ObservationIgnored private let board: NSPasteboard
    @ObservationIgnored private let keeps: Duration
    @ObservationIgnored private var change: Int?
    @ObservationIgnored private var timer: Task<Void, Never>?

    init(board: NSPasteboard = .general, keeps: Duration = .seconds(60)) {
        self.board = board
        self.keeps = keeps
    }

    func copy(_ secret: String) {
        timer?.cancel()
        board.prepareForNewContents(with: .currentHostOnly)  // or Universal Clipboard offers it to the user's other devices
        board.setString(secret, forType: .string)
        // Clipboard managers that follow this convention don't keep it.
        board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        change = board.changeCount
        isHolding = true
        timer = Task { [weak self, keeps] in
            try? await Task.sleep(for: keeps)
            if !Task.isCancelled { self?.clear() }
        }
    }

    /// Does nothing when something else was copied since.
    func clear() {
        timer?.cancel()
        if let change, board.changeCount == change { board.clearContents() }
        change = nil
        isHolding = false
    }
}
