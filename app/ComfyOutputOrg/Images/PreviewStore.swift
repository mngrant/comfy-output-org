import Foundation
import ImageIO

/// Small copies of the images, saved in the library's folder, so they show quickly and also when the original is only in iCloud.
///
/// One file per image, named after the image's id and the moment the image was last changed. Everything here can be made
/// again, so a preview that is missing, old or damaged is never an error: the image is read instead.
/// In an encrypted library both the files and their names are encrypted.
actor PreviewStore {
    struct Status: Equatable, Sendable {
        var count = 0
        var bytes: Int64 = 0
        /// Not saving, because the drive is nearly full or refuses.
        var isPaused = false
    }

    /// Spotlight skips folders with this ending, so previews don't turn up in searches.
    static let folderName = "previews.noindex"
    static let pixels = 1024
    /// iCloud sometimes has only a tiny picture. Saving that would keep the image blurry.
    static let smallestFromCloud = 500.0
    /// Left free, so previews never take the room the library itself needs, such as on a small disk image.
    static let spareSpace: Int64 = 200_000_000

    private struct Entry {
        var version: Int64
        /// Made from iCloud's own thumbnail. Replaced once the original is on this Mac.
        var isFromCloud: Bool
        var bytes: Int64 = 0
        var name = ""

        func stem(_ id: Int64) -> String { "\(id)-\(version)\(isFromCloud ? "c" : "")" }

        static func parse(_ name: String, _ seal: LibrarySeal?) -> (id: Int64, entry: Entry)? {
            guard let stem = seal.map({ $0.previewStem(name) }) ?? (name.hasSuffix(".heic") ? String(name.dropLast(5)) : nil) else { return nil }
            var parts = stem.split(separator: "-", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            let isFromCloud = parts[1].hasSuffix("c")
            if isFromCloud { parts[1].removeLast() }
            guard let id = Int64(parts[0]), let version = Int64(parts[1]) else { return nil }
            return (id, Entry(version: version, isFromCloud: isFromCloud, name: name))
        }
    }

    private let freeSpace: @Sendable (URL) -> Int64?
    private let gate = TaskGate(limit: 2)
    /// Nil while no library is open. Then nothing is read or saved.
    private var folder: URL?
    private var seal: LibrarySeal?
    private var isOn = false
    private var entries: [Int64: Entry] = [:]
    /// The images in the library. A preview of anything else is never saved, and is removed.
    private var versions: [Int64: Int64] = [:]
    private var making: [Int64: Task<Void, Never>] = [:]
    private var hasFailed = false

    init(freeSpace: @escaping @Sendable (URL) -> Int64? = PreviewStore.freeSpace) { self.freeSpace = freeSpace }

    static let freeSpace: @Sendable (URL) -> Int64? = { folder in
        var info = statfs()
        return statfs(folder.path, &info) == 0 ? Int64(info.f_bavail) * Int64(info.f_bsize) : nil
    }

    private static func stamp(_ version: Double) -> Int64 { Int64((version * 1000).rounded()) }

    // MARK: Opening and closing

    func open(_ library: URL, seal: LibrarySeal? = nil) {
        close()
        self.seal = seal
        let folder = library.appending(path: Self.folderName)
        self.folder = folder
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
            let name = file.lastPathComponent
            if name.hasSuffix(".tmp") { try? FileManager.default.removeItem(at: file) }  // a crash while saving
            guard let (id, parsed) = Entry.parse(name, seal) else { continue }
            var entry = parsed
            entry.bytes = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            if let other = entries[id] {
                let isBetter = (entry.version, entry.isFromCloud ? 0 : 1) > (other.version, other.isFromCloud ? 0 : 1)
                try? FileManager.default.removeItem(at: isBetter ? folder.appending(path: other.name) : file)
                if !isBetter { continue }
            }
            entries[id] = entry
        }
    }

    /// Once this returns, nothing more is saved, so the drive can be ejected or the library moved.
    func close() {
        folder = nil
        seal = nil
        entries = [:]
        versions = [:]
        hasFailed = false
    }

    /// Quick: `sweep` does the removing.
    func update(_ versions: [Int64: Double], isOn: Bool) {
        self.versions = versions.mapValues(Self.stamp)
        self.isOn = isOn
    }

    func turn(on: Bool) { isOn = on }

    /// Removes previews of images that changed, went to the Trash or left the library.
    func sweep() {
        for (id, entry) in entries where versions[id] != entry.version { remove(id) }
    }

    func clear() {
        for id in entries.keys { remove(id) }
        if let folder { rmdir(folder.path) }  // stays if there is anything else in it
        hasFailed = false
    }

    func remove(_ id: Int64) {
        guard let folder, let entry = entries.removeValue(forKey: id) else { return }
        try? FileManager.default.removeItem(at: folder.appending(path: entry.name))
    }

    var status: Status {
        Status(count: entries.count, bytes: entries.values.reduce(0) { $0 + $1.bytes }, isPaused: folder != nil && isOn && !hasRoom)
    }

    private var hasRoom: Bool {
        guard let folder, !hasFailed else { return false }
        return (freeSpace(folder.deletingLastPathComponent()) ?? 0) > Self.spareSpace
    }

    // MARK: Using and saving

    /// Read outside the store, so several can be read at once.
    struct File: Sendable {
        let url: URL
        let seal: LibrarySeal?

        func read() -> Data? {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return seal.map { try? $0.open(data, name: url.lastPathComponent) } ?? data
        }
    }

    func file(_ id: Int64, version: Double, acceptsCloud: Bool) -> File? {
        guard let folder, let entry = entries[id], entry.version == Self.stamp(version), acceptsCloud || !entry.isFromCloud else { return nil }
        return File(url: folder.appending(path: entry.name), seal: seal)
    }

    /// Whether saving a preview of this image would be new and allowed.
    func wants(_ id: Int64, version: Double, isFromCloud: Bool) -> Bool {
        let stamp = Self.stamp(version)
        guard isOn, folder != nil, versions[id] == stamp else { return false }
        if let entry = entries[id], entry.version == stamp, isFromCloud || !entry.isFromCloud { return false }
        return hasRoom
    }

    func save(_ data: Data, for id: Int64, version: Double, isFromCloud: Bool) {
        guard wants(id, version: version, isFromCloud: isFromCloud), let folder else { return }
        var entry = Entry(version: Self.stamp(version), isFromCloud: isFromCloud)
        let temporary = folder.appending(path: "\(UUID().uuidString).tmp")
        do {
            if !FileManager.default.fileExists(atPath: folder.path) {
                // Not the folders above it: if those are gone, so is the drive.
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            entry.name = try seal?.previewName(entry.stem(id)) ?? "\(entry.stem(id)).heic"
            let contents = try seal?.seal(data, name: entry.name) ?? data
            entry.bytes = Int64(contents.count)
            try contents.write(to: temporary)
            guard rename(temporary.path, folder.appending(path: entry.name).path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            if let old = entries[id], old.name != entry.name { remove(id) }
            entries[id] = entry
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            hasFailed = true  // until the library is opened again
        }
    }

    /// Reads the original once more, a couple at a time and out of the way of what is on screen. Never downloads anything.
    /// Returns when the preview is saved, also when another call was already making it.
    func make(_ id: Int64, path: String, status: FileStatus, version: Double) async {
        if let task = making[id] { return await task.value }
        guard wants(id, version: version, isFromCloud: false) else { return }
        let task = Task(priority: .utility) { await makeNow(id, path: path, status: status, version: version) }
        making[id] = task
        await task.value
        making[id] = nil
    }

    private func makeNow(_ id: Int64, path: String, status: FileStatus, version: Double) async {
        guard await gate.enter() else { return }
        let data = await Self.preview(of: path, status: status)
        await gate.leave()
        if let data { save(data, for: id, version: version, isFromCloud: false) }
    }

    @concurrent private static func preview(of path: String, status: FileStatus) async -> Data? {
        guard let image = try? await ImageStore.decode(path: path, status: status, pixels: pixels) else { return nil }
        return await encode(image)
    }

    /// Only the pixels. The prompt and workflow in the original aren't copied.
    @concurrent static func encode(_ image: DecodedImage) async -> Data? {
        let data = NSMutableData()
        guard let out = CGImageDestinationCreateWithData(data, "public.heic" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(out, image.cgImage, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        return CGImageDestinationFinalize(out) ? data as Data : nil
    }
}

/// One image's place among the saved previews.
struct SavedPreview: Sendable {
    let store: PreviewStore
    let id: Int64
}
