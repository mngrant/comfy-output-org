import CryptoKit
import Foundation

/// The one secret of an encrypted library: 32 random bytes. The Keychain keeps it, and the user keeps a copy as the recovery key.
struct LibraryKey: Sendable, Equatable {
    /// Says which key it is. Not secret.
    let id: String
    let bytes: Data

    static func random() -> LibraryKey {
        LibraryKey(id: UUID().uuidString, bytes: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    }

    var hex: String { bytes.map { String(format: "%02x", $0) }.joined() }

    private static let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    /// Thirteen groups of four, without characters that are easily mixed up.
    var recoveryText: String {
        var text = "", value = 0, bits = 0
        for byte in bytes {
            value = value << 8 | Int(byte)
            bits += 8
            while bits >= 5 { bits -= 5; text.append(Self.letters[value >> bits & 31]) }
            value &= (1 << bits) - 1
        }
        if bits > 0 { text.append(Self.letters[value << (5 - bits) & 31]) }
        return stride(from: 0, to: text.count, by: 4).map { String(text.dropFirst($0).prefix(4)) }.joined(separator: "-")
    }

    /// Nil when it can't be a recovery key. Spaces, dashes, line breaks and small letters don't matter.
    init?(id: String, recoveryText: String) {
        var bytes = Data(), value = 0, bits = 0
        for letter in recoveryText.uppercased() where !letter.isWhitespace && letter != "-" {
            guard let number = Self.letters.firstIndex(of: letter) else { return nil }
            value = value << 5 | number
            bits += 5
            if bits >= 8 { bits -= 8; bytes.append(UInt8(value >> bits & 255)) }
            value &= (1 << bits) - 1
        }
        guard bytes.count == 32, value == 0, bits < 5 else { return nil }
        self.init(id: id, bytes: bytes)
    }

    init(id: String, bytes: Data) {
        self.id = id
        self.bytes = bytes
    }
}

/// Opens and closes everything in an encrypted library. SQLCipher encrypts the database, AES-256-GCM every other file.
/// The engine's side is sealed.py, and both must agree to the byte. See “Encrypted library” in docs/CONTRACT.md.
struct LibrarySeal: Sendable {
    /// `encryption.json` in the library's folder: that it is encrypted, and with which key. Nothing in it is secret.
    struct Info: Codable, Equatable, Sendable {
        var version = 1
        var keyID: String
        /// Tells the right key from a wrong one.
        var check: String

        enum CodingKeys: String, CodingKey { case version, check, keyID = "key_id" }
    }

    struct Damaged: Error {}

    static let infoName = "encryption.json"
    static let ending = ".sealed"
    private static let magic = Data("COOSEAL1".utf8)

    let key: LibraryKey
    let info: Info
    /// SQLCipher's way of writing a key that isn't a password.
    let database: String
    private let files: SymmetricKey
    private let previews: SymmetricKey

    init(_ key: LibraryKey) {
        func part(_ use: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key.bytes), info: Data(use.utf8), outputByteCount: 32)
        }
        func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
        self.key = key
        database = "x'\(part("database").withUnsafeBytes { hex($0) })'"
        files = part("files")
        previews = part("preview names")
        info = Info(keyID: key.id, check: hex(HMAC<SHA256>.authenticationCode(for: Data(key.id.utf8), using: part("check"))))
    }

    /// Nil when the library in this folder isn't encrypted.
    static func info(in folder: URL) throws -> Info? {
        let data: Data
        do { data = try Data(contentsOf: folder.appending(path: infoName)) } catch CocoaError.fileReadNoSuchFile { return nil }
        guard let info = try? JSONDecoder().decode(Info.self, from: data), info.version == 1 else { throw Damaged() }
        return info
    }

    func seal(_ data: Data, name: String) throws -> Data {
        try Self.magic + AES.GCM.seal(data, using: files, authenticating: Data(name.utf8)).combined!
    }

    func open(_ data: Data, name: String) throws -> Data {
        guard data.starts(with: Self.magic) else { throw Damaged() }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: data.dropFirst(Self.magic.count)), using: files, authenticating: Data(name.utf8))
    }

    /// A preview's name holds its image and date, so those are encrypted too.
    func previewName(_ stem: String) throws -> String {
        try AES.GCM.seal(Data(stem.utf8), using: previews).combined!.map { String(format: "%02x", $0) }.joined() + Self.ending
    }

    func previewStem(_ name: String) -> String? {
        guard name.hasSuffix(Self.ending) else { return nil }
        let hex = Array(name.dropLast(Self.ending.count).utf8)
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes = Data()
        for i in stride(from: 0, to: hex.count, by: 2) {
            guard let byte = UInt8(String(decoding: hex[i...i + 1], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
        }
        guard let box = try? AES.GCM.SealedBox(combined: bytes), let stem = try? AES.GCM.open(box, using: previews) else { return nil }
        return String(decoding: stem, as: UTF8.self)
    }
}
