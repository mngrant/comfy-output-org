import AppKit
import ImageIO

/// CGImage is immutable, so sharing it between threads is safe.
struct DecodedImage: @unchecked Sendable {
    let cgImage: CGImage
    /// A small stand-in from iCloud. The original isn't on this Mac.
    var isPreview = false
    /// Upright size: rotation stored in the file is already applied.
    var size: CGSize { CGSize(width: cgImage.width, height: cgImage.height) }
}

/// Lets a few tasks through at a time. Waiting tasks leave the line when cancelled.
actor TaskGate {
    private var free: Int
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) { free = limit }

    /// Returns false when the task was cancelled while waiting. Call `leave` only after `true`.
    func enter() async -> Bool {
        if Task.isCancelled { return false }
        if free > 0 {
            free -= 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiting.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.drop(id) }
        }
    }

    func leave() {
        if waiting.isEmpty {
            free += 1
        } else {
            waiting.removeFirst().continuation.resume(returning: true)
        }
    }

    private func drop(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index).continuation.resume(returning: false)
        }
    }
}

/// Downsampled images with a memory limit. NSCache is thread-safe, hence @unchecked.
final class ImageStore: @unchecked Sendable {
    static let shared = ImageStore(previews: .shared)

    private final class Box {
        let image: DecodedImage
        init(_ image: DecodedImage) { self.image = image }
    }

    private let thumbnails = NSCache<NSString, Box>()
    private let large = NSCache<NSString, Box>()
    private let thumbnailGate = TaskGate(limit: 6)
    private let largeGate = TaskGate(limit: 2)
    /// Separate, so a slow connection never holds up images that are on this Mac.
    private let cloudGate = TaskGate(limit: 4)
    private let previews: CloudPreviews?
    private let isAway: @Sendable (String) -> Bool

    init(previews: CloudPreviews? = nil, isAway: @escaping @Sendable (String) -> Bool = { CloudPreviews.facts($0)?.isDataless == true }) {
        self.previews = previews
        self.isAway = isAway
        thumbnails.totalCostLimit = 500 << 20
        large.totalCostLimit = 900 << 20
    }

    /// Rounded up to a few sizes, so small slider moves reuse what is already loaded.
    static func bucket(_ pixels: CGFloat) -> Int {
        [192, 384, 640, 1024].first { CGFloat($0) >= pixels } ?? 1024
    }

    func cachedThumbnail(path: String, version: Double, pixels: Int) -> DecodedImage? {
        thumbnails.object(forKey: Self.key(path, version, pixels))?.image
    }

    /// With `saved`, a preview in the library is used when there is one, and otherwise saved for next time.
    func thumbnail(path: String, status: FileStatus, version: Double, pixels: Int, saved: SavedPreview? = nil, seal: LibrarySeal? = nil) async throws -> DecodedImage {
        try await orPreview(path: path, status: status, version: version, pixels: pixels, saved: saved) { status in
            try await load(path: path, status: status, version: version, pixels: pixels, cache: thumbnails, gate: thumbnailGate, saved: saved, seal: seal)
        }
    }

    /// For the viewer. Capped at 6000 pixels on the long side to keep memory in check.
    func full(path: String, status: FileStatus, version: Double, saved: SavedPreview? = nil, seal: LibrarySeal? = nil) async throws -> DecodedImage {
        try await orPreview(path: path, status: status, version: version, pixels: CloudPreviews.maxPixels, saved: saved) { status in
            try await load(path: path, status: status, version: version, pixels: 6000, cache: large, gate: largeGate, saved: saved, seal: seal)
        }
    }

    /// The image itself when it is on this Mac, otherwise a small preview from iCloud.
    private func orPreview(path: String, status: FileStatus, version: Double, pixels: Int, saved: SavedPreview?,
                           _ load: (FileStatus) async throws -> DecodedImage) async throws -> DecodedImage {
        do {
            return try await load(status)
        } catch LocalFile.Failure.cloudOnly {
            let key = "cloud|\(Self.key(path, version, pixels))" as NSString
            func keep(_ image: DecodedImage) -> DecodedImage {
                var image = image
                image.isPreview = true
                thumbnails.setObject(Box(image), forKey: key, cost: image.cgImage.bytesPerRow * image.cgImage.height)
                return image
            }
            if isAway(path) {
                if let hit = thumbnails.object(forKey: key) { return hit.image }
                guard await thumbnailGate.enter() else { throw CancellationError() }
                let image = await Self.decode(saved, version: version, pixels: pixels, acceptsCloud: true)
                await thumbnailGate.leave()
                if let image { return keep(image) }
            }
            guard let previews else { throw LocalFile.Failure.cloudOnly }
            guard await cloudGate.enter() else { throw CancellationError() }
            let saves = await saved?.store.wants(saved!.id, version: version, isFromCloud: true) ?? false
            let result: Result<DecodedImage?, any Error>
            do { result = .success(try await previews.preview(path: path, pixels: saves ? PreviewStore.pixels : pixels)) } catch { result = .failure(error) }
            await cloudGate.leave()
            // Downloaded since the last refresh, so read it.
            guard let image = try result.get() else { return try await load(.present) }
            guard saves, let saved, max(image.size.width, image.size.height) >= PreviewStore.smallestFromCloud,
                  let data = await PreviewStore.encode(image) else { return keep(image) }
            await saved.store.save(data, for: saved.id, version: version, isFromCloud: true)
            return keep(await Self.decode(data, pixels: pixels) ?? image)
        }
    }

    private static func key(_ path: String, _ version: Double, _ pixels: Int) -> NSString {
        "\(pixels)|\(version)|\(path)" as NSString
    }

    private func load(path: String, status: FileStatus, version: Double, pixels: Int,
                      cache: NSCache<NSString, Box>, gate: TaskGate, saved: SavedPreview?, seal: LibrarySeal?) async throws -> DecodedImage {
        let key = Self.key(path, version, pixels)
        if let hit = cache.object(forKey: key) { return hit.image }
        guard await gate.enter() else { throw CancellationError() }
        let result: Result<DecodedImage, any Error>
        do {
            try Task.checkCancellation()
            if let failure = LocalFile.check(path: path, status: status) { throw failure }
            if pixels <= PreviewStore.pixels, let image = await Self.decode(saved, version: version, pixels: pixels, acceptsCloud: false) {
                result = .success(image)
            } else {
                result = .success(try await Self.decode(path: path, status: status, pixels: pixels, seal: seal))
                if let saved {
                    Task(priority: .utility) { await saved.store.make(saved.id, path: path, status: status, version: version) }
                }
            }
        } catch {
            result = .failure(error)
        }
        await gate.leave()
        let image = try result.get()
        cache.setObject(Box(image), forKey: key, cost: image.cgImage.bytesPerRow * image.cgImage.height)
        return image
    }

    /// `seal` opens the copies of source photos in an encrypted library.
    @concurrent
    static func decode(path: String, status: FileStatus, pixels: Int, seal: LibrarySeal? = nil) async throws -> DecodedImage {
        var data = try LocalFile.read(path: path, status: status)
        if path.hasSuffix(LibrarySeal.ending) {
            guard let opened = try? seal?.open(data, name: (path as NSString).lastPathComponent) else { throw LocalFile.Failure.unreadable }
            data = opened
        }
        try Task.checkCancellation()
        guard let image = await decode(data, pixels: pixels) else { throw LocalFile.Failure.unreadable }
        return image
    }

    /// Nil when there is no saved preview. One that can't be read is removed, and made again later.
    @concurrent
    private static func decode(_ saved: SavedPreview?, version: Double, pixels: Int, acceptsCloud: Bool) async -> DecodedImage? {
        guard let saved, let file = await saved.store.file(saved.id, version: version, acceptsCloud: acceptsCloud) else { return nil }
        if let data = file.read(), let image = await decode(data, pixels: pixels) { return image }
        await saved.store.remove(saved.id)
        return nil
    }

    @concurrent
    private static func decode(_ data: Data, pixels: Int) async -> DecodedImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return DecodedImage(cgImage: image)
    }
}
