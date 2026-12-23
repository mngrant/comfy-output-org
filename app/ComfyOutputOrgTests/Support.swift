import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import ComfyOutputOrg

private final class BundleMarker {}

/// A temporary library. Never the real one.
struct TestLibrary {
    let folder: URL
    var database: URL { folder.appending(path: "library.sqlite") }
    var engine: URL { folder.appending(path: "engine") }
    var executable: URL { EngineLocation.executable(in: engine) }

    init() throws {
        folder = URL.temporaryDirectory.appending(path: "imageorg-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    /// Built from the engine's own schema.sql, so a schema change breaks these tests.
    @discardableResult
    func create(at url: URL? = nil, _ fill: (SQLiteConnection) throws -> Void = { _ in }) throws -> SQLiteConnection {
        let schema = Bundle(for: BundleMarker.self).url(forResource: "schema", withExtension: "sql")!
        let connection = try SQLiteConnection(path: (url ?? database).path, create: true)
        try connection.execute(String(contentsOf: schema, encoding: .utf8))
        try connection.execute("PRAGMA user_version = 1")
        try connection.execute("INSERT INTO roots (id, path, added_at) VALUES (1, '\(folder.path)', 0)")
        try fill(connection)
        return connection
    }

    /// `body` is shell. `$CMD` is the command and `$IDS` the ids file. Every call is logged to calls.txt.
    func writeEngine(_ body: String) throws {
        let script = """
        #!/bin/bash
        DB="$2"; CMD="$3"; IDS=""; OUT=""; ARGS="$*"
        echo "$@" >> "\(folder.path)/calls.txt"
        while [ $# -gt 0 ]; do case "$1" in --ids-file) IDS="$2";; --out) OUT="$2";; esac; shift; done
        [ -n "$IDS" ] && cp "$IDS" "\(folder.path)/ids-$CMD.txt"
        \(body)
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    func text(_ name: String) -> String { (try? String(contentsOf: folder.appending(path: name), encoding: .utf8)) ?? "" }

    @MainActor
    func model(keys: any KeyStore = MemoryKeyStore(), podKeys: any KeyStore = MemoryKeyStore(), ring: MemoryKeyRing = MemoryKeyRing()) -> AppModel {
        let defaults = MemoryDefaults()
        defaults.set(engine.path, forKey: EngineLocation.defaultsKey)
        return AppModel(location: LibraryLocation(environment: ["IMAGEORG_HOME": folder.path]), defaults: defaults, keys: keys, podKeys: podKeys, libraryKeys: ring.store)
    }
}

/// Stands in for the Keychain.
final class MemoryKeyStore: KeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: String?

    init(_ key: String? = nil) { self.key = key }

    var hasKey: Bool { lock.withLock { key != nil } }
    func read() -> String? { lock.withLock { key } }
    func save(_ key: String) { lock.withLock { self.key = key } }
    func remove() { lock.withLock { key = nil } }
}

/// Stands in for the Keychain where it holds the keys of encrypted libraries.
final class MemoryKeyRing: @unchecked Sendable {
    private let lock = NSLock()
    private var stores: [String: MemoryKeyStore] = [:]
    var refuses = false

    struct Refusing: KeyStore {
        struct Refused: Error, LocalizedError { var errorDescription: String? { "The Keychain said no." } }
        var hasKey: Bool { false }
        func read() throws -> String? { throw Refused() }
        func save(_ key: String) throws { throw Refused() }
        func remove() throws { throw Refused() }
    }

    func store(_ id: String) -> any KeyStore {
        lock.withLock {
            if refuses { return Refusing() }
            if stores[id] == nil { stores[id] = MemoryKeyStore() }
            return stores[id]!
        }
    }

    var ids: [String] { lock.withLock { stores.filter { $0.value.hasKey }.map(\.key) } }
    func empty() { lock.withLock { stores = [:] } }
}

/// Preferences that are never written to disk, so tests leave nothing in ~/Library/Preferences.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]

    init() { super.init(suiteName: nil)! }

    override func register(defaults: [String: Any]) { values.merge(defaults) { current, _ in current } }
    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func double(forKey key: String) -> Double { values[key] as? Double ?? 0 }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
    var stored: String { "\(values)" }
    override func set(_ value: Double, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
}

extension SQLiteConnection {
    func addImage(_ id: Int64, path: String? = nil, status: String = "present", created: Double = 1_700_000_000,
                  model: String? = nil, subject: String? = nil, prompt: String? = nil, likenessTransfer: Bool = false) throws {
        let path = path ?? "/nowhere/\(id).png"
        try run("""
            INSERT INTO images (id, root_id, path, filename, folder, ext, mtime, created_at, status, model_name, subject,
                                positive_prompt, has_likeness_transfer, indexed_at)
            VALUES (?, 1, ?, ?, ?, 'png', ?, ?, ?, ?, ?, ?, ?, 0)
            """, [.int(id), .text(path), .text((path as NSString).lastPathComponent),
                  .text((path as NSString).deletingLastPathComponent), .double(created), .double(created), .text(status),
                  SQLValue(model), SQLValue(subject), SQLValue(prompt), .int(likenessTransfer ? 1 : 0)])
    }

    func addAnalysis(_ id: Int64, grade: Double, letter: String, verdict: String, likeness: String = "not_graded",
                     summary: String = "") throws {
        try run("""
            INSERT INTO analyses (image_id, engine_version, grade, letter, verdict, likeness_verdict, summary, analyzed_at)
            VALUES (?, 'test', ?, ?, ?, ?, ?, 0)
            """, [.int(id), .double(grade), .text(letter), .text(verdict), .text(likeness), .text(summary)])
    }

    func addIssue(_ id: Int64, severity: Int64, category: String = "hands", text: String = "Extra finger",
                  box: (Double, Double, Double, Double)? = nil) throws {
        let b: [SQLValue] = box.map { [.double($0.0), .double($0.1), .double($0.2), .double($0.3)] } ?? [.null, .null, .null, .null]
        try run("INSERT INTO issues (image_id, category, severity, description, detector, x, y, w, h) VALUES (?, ?, ?, ?, 'vision', ?, ?, ?, ?)",
                [.int(id), .text(category), .int(severity), .text(text)] + b)
    }
}

enum Synthetic {
    /// Left half one color, right half another. Shapes only, never a photo.
    static func write(_ url: URL, width: Int = 80, height: Int = 40, left: CGColor = CGColor(red: 1, green: 0, blue: 0, alpha: 1),
                      right: CGColor = CGColor(red: 0, green: 0, blue: 1, alpha: 1), orientation: Int = 1) throws {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(left)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(right)
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        let type = url.pathExtension == "jpg" ? UTType.jpeg : .png
        let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }
}

extension ImageItem {
    static func make(_ id: Int64, _ edit: (inout ImageItem) -> Void = { _ in }) -> ImageItem {
        var item = ImageItem(id: id)
        item.filename = "\(id).png"
        item.path = "/nowhere/\(id).png"
        item.folder = "/nowhere"
        item.createdAt = 1_700_000_000
        edit(&item)
        item.finalize()
        return item
    }
}

/// A real window that is never seen. macOS moves windows with a title bar back onto the screen, so it is transparent
/// and lets clicks through too. Its content can still be drawn to a picture.
final class OffscreenWindow: NSWindow {
    init(size: CGSize, styleMask: NSWindow.StyleMask = [.titled, .resizable, .fullSizeContentView]) {
        super.init(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: size), styleMask: styleMask, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        animationBehavior = .none
        alphaValue = 0
        ignoresMouseEvents = true
    }
}
