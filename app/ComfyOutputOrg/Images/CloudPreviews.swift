import Foundation
import QuickLookThumbnailing

/// Small previews of files that are only in iCloud, without downloading the originals.
///
/// iCloud stores a thumbnail beside files over 1 MB, and Quick Look fetches just that. For smaller files Quick Look uses
/// the file itself. If larger files start turning up on this Mac after a preview, something else is happening, so
/// previews pause until the next launch rather than quietly filling the disk.
actor CloudPreviews {
    typealias Fetch = @Sendable (_ path: String, _ pixels: Int) async throws -> DecodedImage
    struct Facts: Sendable { let isDataless: Bool; let size: Int64 }

    static let shared = CloudPreviews()
    static let smallFile: Int64 = 1_000_000
    static let allowedSurprises = 3
    static let maxPixels = 1024

    private(set) var isPaused = false
    private let facts: @Sendable (String) -> Facts?
    private let fetch: Fetch
    private var onPause: (@MainActor @Sendable () -> Void)?
    /// Larger files previewed lately that were still only in iCloud when last checked.
    private var watched: [String] = []
    /// Files the user asked to download. These are no surprise.
    private var requested: Set<String> = []
    private var surprises = 0

    init(facts: @escaping @Sendable (String) -> Facts? = CloudPreviews.facts, fetch: @escaping Fetch = CloudPreviews.quickLook) {
        self.facts = facts
        self.fetch = fetch
    }

    func whenPaused(_ action: @escaping @MainActor @Sendable () -> Void) { onPause = action }

    func willDownload(_ paths: [String]) {
        requested.formUnion(paths)
        watched.removeAll { requested.contains($0) }
    }

    /// Nil means the file is on this Mac after all, so it can be read directly.
    func preview(path: String, pixels: Int) async throws -> DecodedImage? {
        lookForSurprises()
        guard let before = facts(path) else { throw LocalFile.Failure.missing }
        guard before.isDataless else { return nil }
        guard !isPaused else { throw LocalFile.Failure.cloudOnly }
        if before.size >= Self.smallFile, !requested.contains(path), !watched.contains(path) { watched.append(path) }
        defer { lookForSurprises() }
        do {
            var image = try await fetch(path, min(pixels, Self.maxPixels))
            image.isPreview = true
            return image
        } catch {
            try Task.checkCancellation()
            throw LocalFile.Failure.cloudOnly
        }
    }

    private func lookForSurprises() {
        guard !isPaused else { return }
        let arrived = watched.filter { facts($0)?.isDataless == false }
        surprises += arrived.count
        watched = Array(watched.filter { !arrived.contains($0) }.suffix(40))
        if surprises >= Self.allowedSurprises {
            isPaused = true
            if let onPause { Task { await onPause() } }
        }
    }

    /// Reads only the file's listing, which never downloads anything.
    static let facts: @Sendable (String) -> Facts? = { path in
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return Facts(isDataless: LocalFile.isDataless(flags: info.st_flags), size: info.st_size)
    }

    private struct Request: @unchecked Sendable { let value: QLThumbnailGenerator.Request }

    static let quickLook: Fetch = { path, pixels in
        let request = Request(value: QLThumbnailGenerator.Request(
            fileAt: URL(fileURLWithPath: path), size: CGSize(width: pixels, height: pixels), scale: 1,
            representationTypes: [.lowQualityThumbnail, .thumbnail]))
        return try await firstAnswer(within: .seconds(30)) { answer in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request.value) { thumbnail, error in
                if let thumbnail, thumbnail.type != .icon {
                    answer(.success(DecodedImage(cgImage: thumbnail.cgImage)))
                } else {
                    answer(.failure(error ?? LocalFile.Failure.cloudOnly))
                }
            }
        } giveUp: {
            QLThumbnailGenerator.shared.cancel(request.value)
        }
    }

    /// Waits for `start` to answer, but never past cancellation or the time limit. Quick Look sometimes doesn't answer a
    /// request that was cancelled while its thumbnail was queued, and waiting for it would hold a preview slot forever.
    static func firstAnswer<Value: Sendable>(
        within limit: Duration,
        start: @Sendable (_ answer: @escaping @Sendable (Result<Value, any Error>) -> Void) -> Void,
        giveUp: @escaping @Sendable () -> Void
    ) async throws -> Value {
        let (answers, answer) = AsyncStream.makeStream(of: Result<Value, any Error>.self, bufferingPolicy: .bufferingOldest(1))
        try Task.checkCancellation()
        start { answer.yield($0); answer.finish() }
        let timer = Task {
            try await Task.sleep(for: limit)
            answer.yield(.failure(LocalFile.Failure.cloudOnly))
            answer.finish()
            giveUp()
        }
        defer { timer.cancel() }
        // Cancelling this task ends the loop at once, whether or not an answer ever comes.
        for await result in answers { return try result.get() }
        giveUp()
        throw CancellationError()
    }
}

/// Downloads originals from iCloud, a few at a time, only when the user asks. Can also remove the local copies again.
@MainActor
struct CloudDownload {
    struct Outcome: Equatable {
        var finished = 0
        var problems: [String] = []
        var stalled = false
    }

    var start: (String) throws -> Void = { try FileManager.default.startDownloadingUbiquitousItem(at: URL(fileURLWithPath: $0)) }
    var isLocal: (String) -> Bool = { CloudPreviews.facts($0)?.isDataless == false }
    var problem: (String) -> String? = { path in
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.ubiquitousItemDownloadingErrorKey])
        return values?.ubiquitousItemDownloadingError?.localizedDescription
    }
    /// Removes only the copy on this Mac. The original stays in iCloud.
    var removeLocalCopy: (String) throws -> Void = { path in
        let url = URL(fileURLWithPath: path)
        let values = try? url.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey, .ubiquitousItemHasUnresolvedConflictsKey])
        guard values?.ubiquitousItemIsUploaded != false, values?.ubiquitousItemHasUnresolvedConflicts != true else {
            throw CocoaError(.ubiquitousFileUnavailable)
        }
        try FileManager.default.evictUbiquitousItem(at: url)
    }
    /// Changes when a file is edited, so a copy with new work in it is never removed. Nil when the file is gone.
    var stamp: (String) -> String? = { path in
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return "\(info.st_size)|\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
    }
    var window = 8
    var pause = Duration.milliseconds(400)
    /// Gives up when nothing at all has arrived for this long, such as when offline.
    var patience = Duration.seconds(180)

    func run(_ paths: [String], isStopped: () -> Bool, progress: (Int) -> Void) async -> Outcome {
        var outcome = Outcome(), waiting = paths[...], active: [String] = []
        var lastArrival = ContinuousClock.now
        func fail(_ path: String, _ text: String) { outcome.problems.append("\((path as NSString).lastPathComponent): \(text)") }

        while !isStopped(), !(waiting.isEmpty && active.isEmpty) {
            while active.count < window, let path = waiting.popFirst() {
                do {
                    if !isLocal(path) { try start(path) }
                    active.append(path)
                } catch {
                    fail(path, error.localizedDescription)
                }
            }
            active.removeAll { path in
                if isLocal(path) {
                    outcome.finished += 1
                } else if let text = problem(path) {
                    fail(path, text)
                } else {
                    return false
                }
                lastArrival = .now
                return true
            }
            progress(outcome.finished + outcome.problems.count)
            if active.isEmpty { continue }
            if lastArrival.duration(to: .now) > patience {
                outcome.stalled = true
                break
            }
            try? await Task.sleep(for: pause)
        }
        return outcome
    }
}
