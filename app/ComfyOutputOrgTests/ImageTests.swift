import AppKit
import Foundation
import SwiftUI
import Testing
@testable import ComfyOutputOrg

struct LocalFileTests {
    @Test func cloudOnlyIsNeverRead() async throws {
        #expect(LocalFile.isDataless(flags: 0x4000_0000))
        #expect(LocalFile.isDataless(flags: 0x4000_0020))
        #expect(!LocalFile.isDataless(flags: 0x20))
        // Marked in the library: the disk isn't even asked.
        #expect(LocalFile.check(path: "/x", status: .cloudOnly) { _ in Issue.record("looked at the file"); return 0 } == .cloudOnly)
        // Marked by macOS since the last refresh.
        #expect(LocalFile.check(path: "/x", status: .present) { _ in 0x4000_0000 } == .cloudOnly)
        #expect(LocalFile.check(path: "/x", status: .present) { _ in nil } == .missing)
        #expect(LocalFile.check(path: "/x", status: .present) { _ in 0 } == nil)

        let folder = try TestLibrary()
        defer { folder.remove() }
        let file = folder.folder.appending(path: "a.png")
        try Synthetic.write(file)
        #expect(throws: LocalFile.Failure.cloudOnly) { try LocalFile.read(path: file.path, status: .cloudOnly) }
        await #expect(throws: LocalFile.Failure.cloudOnly) {
            try await ImageStore().thumbnail(path: file.path, status: .cloudOnly, version: 0, pixels: 192)
        }
        #expect(try LocalFile.read(path: file.path, status: .present) == Data(contentsOf: file))
        #expect(throws: LocalFile.Failure.missing) { try LocalFile.read(path: "/nowhere.png", status: .present) }
    }

    @Test func macOSAcceptsTheNoDownloadPolicy() {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let before = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
        #expect(setiopolicy_np(type, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0)
        #expect(getiopolicy_np(type, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        #expect(setiopolicy_np(type, IOPOL_SCOPE_THREAD, max(before, 0)) == 0)
    }
}

struct CloudTests {
    private static func block() throws -> DecodedImage {
        let library = try TestLibrary()
        defer { library.remove() }
        let file = library.folder.appending(path: "a.png")
        try Synthetic.write(file)
        let source = CGImageSourceCreateWithURL(file as CFURL, nil)!
        return DecodedImage(cgImage: CGImageSourceCreateImageAtIndex(source, 0, nil)!)
    }

    /// Which made-up files are on this Mac.
    private final class Disk: @unchecked Sendable {
        private let lock = NSLock()
        private var local: Set<String> = []
        private var log: [String] = []
        func arrive(_ path: String) { lock.withLock { _ = local.insert(path) } }
        func isLocal(_ path: String) -> Bool { lock.withLock { local.contains(path) } }
        func note(_ path: String) { lock.withLock { log.append(path) } }
        var notes: [String] { lock.withLock { log } }
    }

    @Test func previewsAreMarkedAndLocalFilesAreReadDirectly() async throws {
        let disk = Disk(), block = try Self.block()
        disk.arrive("/here.png")
        let previews = CloudPreviews(facts: { .init(isDataless: !disk.isLocal($0), size: 4_000_000) },
                                     fetch: { path, pixels in disk.note("\(path) \(pixels)"); return block })
        #expect(try await previews.preview(path: "/away.png", pixels: 6000)?.isPreview == true)
        #expect(try await previews.preview(path: "/here.png", pixels: 192) == nil)
        #expect(disk.notes == ["/away.png 1024"])
    }

    @Test func previewsPauseWhenFullFilesArrive() async throws {
        let disk = Disk(), block = try Self.block()
        let previews = CloudPreviews(facts: { .init(isDataless: !disk.isLocal($0), size: $0.contains("small") ? 500_000 : 4_000_000) },
                                     fetch: { path, _ in disk.arrive(path); return block })
        for n in 1...5 { _ = try await previews.preview(path: "/small\(n).png", pixels: 192) }
        await previews.willDownload(["/asked1", "/asked2", "/asked3"])
        for n in 1...3 { _ = try await previews.preview(path: "/asked\(n)", pixels: 192) }
        #expect(await previews.isPaused == false)  // small files and requested ones are expected
        for n in 1...3 { _ = try await previews.preview(path: "/big\(n).png", pixels: 192) }
        #expect(await previews.isPaused)
        await #expect(throws: LocalFile.Failure.cloudOnly) { try await previews.preview(path: "/big4.png", pixels: 192) }
        #expect(!disk.isLocal("/big4.png"))
    }

    @Test func failedPreviewsShowTheCloudIcon() async {
        let previews = CloudPreviews(facts: { _ in .init(isDataless: true, size: 4_000_000) }, fetch: { _, _ in throw CocoaError(.fileReadUnknown) })
        await #expect(throws: LocalFile.Failure.cloudOnly) { try await previews.preview(path: "/a", pixels: 192) }
    }

    /// Quick Look can leave a cancelled request unanswered. That must not use up the few preview slots.
    @Test(.timeLimit(.minutes(1))) func unansweredPreviewsDoNotBlockLaterOnes() async throws {
        let disk = Disk(), block = try Self.block()
        let previews = CloudPreviews(facts: { _ in .init(isDataless: true, size: 4_000_000) }, fetch: { path, _ in
            try await CloudPreviews.firstAnswer(within: .seconds(50)) { answer in
                disk.note(path)
                if path == "/fine.png" { answer(.success(block)) }
            } giveUp: { disk.note("gave up") }
        })
        let store = ImageStore(previews: previews)
        let stuck = (1...8).map { n in
            Task { try await store.thumbnail(path: "/stuck\(n).png", status: .cloudOnly, version: 1, pixels: 192) }
        }
        while disk.notes.count < 4 { try await Task.sleep(for: .milliseconds(5)) }
        stuck.forEach { $0.cancel() }
        #expect(try await store.thumbnail(path: "/fine.png", status: .cloudOnly, version: 1, pixels: 192).isPreview)
        for task in stuck { await #expect(throws: (any Error).self) { try await task.value } }
        #expect(disk.notes.filter { $0 == "gave up" }.count == disk.notes.filter { $0.hasPrefix("/stuck") }.count)
    }

    @Test(.timeLimit(.minutes(1))) func previewsThatNeverAnswerTimeOut() async {
        let disk = Disk()
        await #expect(throws: LocalFile.Failure.cloudOnly) {
            try await CloudPreviews.firstAnswer(within: .milliseconds(20)) { (_: @escaping @Sendable (Result<Int, any Error>) -> Void) in
            } giveUp: { disk.note("gave up") }
        }
    }

    /// Uses a file made here, on this disk. Checks that Quick Look returns the picture and not a file icon.
    @Test(.timeLimit(.minutes(1))) func quickLookReturnsThePicture() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let file = library.folder.appending(path: "wide.png")
        try Synthetic.write(file, width: 1000, height: 500)
        let image = try await CloudPreviews.quickLook(file.path, 192)
        #expect(abs(image.size.width / image.size.height - 2) < 0.05)
    }

    @MainActor @Test func downloadsAFewAtATimeAndReportsProblems() async {
        let disk = Disk()
        var active = 0, most = 0, progress = 0
        var download = CloudDownload()
        download.window = 2
        download.pause = .milliseconds(5)
        download.start = { path in
            if path == "/refused" { throw CocoaError(.fileReadNoPermission) }
            active += 1
            most = max(most, active)
            Task { try? await Task.sleep(for: .milliseconds(10)); active -= 1; disk.arrive(path) }
        }
        download.isLocal = { disk.isLocal($0) }
        download.problem = { _ in nil }
        let outcome = await download.run(["/a", "/refused", "/b", "/c", "/d"], isStopped: { false }, progress: { progress = $0 })
        #expect(outcome.finished == 4 && outcome.problems.count == 1 && !outcome.stalled)
        #expect(most == 2 && progress == 5)

        download.start = { _ in }
        download.patience = .milliseconds(30)
        #expect(await download.run(["/never"], isStopped: { false }, progress: { _ in }).stalled)
        #expect(await download.run(["/never"], isStopped: { true }, progress: { _ in }) == CloudDownload.Outcome())
    }
}

struct ImageStoreTests {
    @Test func downsamplesAndReportsBadFiles() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let good = library.folder.appending(path: "good.png"), bad = library.folder.appending(path: "bad.png")
        try Synthetic.write(good, width: 1000, height: 500)
        try Data("not an image".utf8).write(to: bad)
        let store = ImageStore()
        let image = try await store.thumbnail(path: good.path, status: .present, version: 1, pixels: 192)
        #expect(image.size == CGSize(width: 192, height: 96))
        #expect(store.cachedThumbnail(path: good.path, version: 1, pixels: 192) != nil)
        #expect(store.cachedThumbnail(path: good.path, version: 2, pixels: 192) == nil)  // a changed file loads again
        await #expect(throws: LocalFile.Failure.unreadable) {
            try await store.thumbnail(path: bad.path, status: .present, version: 1, pixels: 192)
        }
    }

    /// Stored sideways: raw left half red. Upright (rotated 90° clockwise), red is at the top, and so are its boxes.
    @Test func boxesFollowTheUprightImage() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let file = library.folder.appending(path: "turned.jpg")
        try Synthetic.write(file, width: 80, height: 40, orientation: 6)
        let image = try await ImageStore.decode(path: file.path, status: .present, pixels: 6000)
        #expect(image.size == CGSize(width: 40, height: 80))
        let top = NormalizedBox(x: 0, y: 0, width: 1, height: 0.4)
        let rect = try #require(top.rect(in: CGRect(origin: .zero, size: image.size)))
        let pixels = NSBitmapImageRep(cgImage: image.cgImage)
        let inside = try #require(pixels.colorAt(x: Int(rect.midX), y: Int(rect.midY))?.usingColorSpace(.sRGB))
        #expect(inside.redComponent > 0.8 && inside.blueComponent < 0.2)
        let below = try #require(pixels.colorAt(x: 20, y: 70)?.usingColorSpace(.sRGB))
        #expect(below.blueComponent > 0.8)
    }

    @Test(.timeLimit(.minutes(1))) func gateLimitsAndLetsCancelledTasksLeave() async {
        let gate = TaskGate(limit: 1)
        #expect(await gate.enter())
        let waiting = Task { await gate.enter() }
        try? await Task.sleep(for: .milliseconds(30))
        waiting.cancel()
        #expect(await waiting.value == false)
        await gate.leave()
        #expect(await gate.enter())  // the cancelled task didn't keep the place
    }
}

struct GeometryTests {
    private let image = CGSize(width: 200, height: 100), pane = CGSize(width: 400, height: 400)

    @Test func boxMapsIntoTheDrawnImage() {
        let frame = ZoomState().frame(image: image, container: pane)
        #expect(frame == CGRect(x: 0, y: 100, width: 400, height: 200))
        #expect(NormalizedBox(x: 0.25, y: 0.5, width: 0.5, height: 0.25).rect(in: frame) == CGRect(x: 100, y: 200, width: 200, height: 50))
        #expect(NormalizedBox(x: 0.5, y: -0.5, width: 1, height: 1).rect(in: frame) == CGRect(x: 200, y: 100, width: 200, height: 100))
        #expect(NormalizedBox(x: 1.2, y: 0, width: 0.1, height: 0.1).rect(in: frame) == nil)
        #expect(NormalizedBox(x: .nan, y: 0, width: 1, height: 1).rect(in: frame) == nil)
    }

    @Test func zoomKeepsThePointUnderThePointer() {
        var zoom = ZoomState()
        let point = CGPoint(x: 120, y: 180)
        func spot(_ frame: CGRect) -> CGPoint { CGPoint(x: (point.x - frame.minX) / frame.width, y: (point.y - frame.minY) / frame.height) }
        let before = spot(zoom.frame(image: image, container: pane))
        zoom.zoom(by: 4, at: point, image: image, container: pane)
        let after = spot(zoom.frame(image: image, container: pane))
        #expect(abs(before.x - after.x) < 0.001 && abs(before.y - after.y) < 0.001)
        zoom.pan(by: CGSize(width: 9999, height: 0), image: image, container: pane)
        #expect(abs(zoom.frame(image: image, container: pane).minX) < 0.001)  // stops at the edge
        zoom.zoom(by: 0.0001, at: point, image: image, container: pane)
        #expect(zoom.isFit && zoom.pan == .zero)
    }
}

struct KeyCommandTests {
    private func key(_ text: String, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = [], _ focus: KeyCommand.FocusKind = .none) -> KeyCommand? {
        KeyCommand(characters: text, keyCode: code, modifiers: flags, focus: focus)
    }

    @Test func keysMapToActions() {
        #expect(key("k") == .decide(.keep))
        #expect(key("s") == .saveRecipe(rejects: false) && key("r") == .saveRecipe(rejects: true) && key("r", 15, .command) == nil)
        #expect(key("x") == .decide(.reject))
        #expect(key("u") == .decide(Decision.none))
        #expect(key("3") == .rate(3))
        #expect(key("6") == nil)
        #expect(key(" ", 49) == .toggleViewer)
        #expect(key("\r", 36) == .toggleViewer)
        #expect(key("\u{1B}", 53) == .closeViewer)
        #expect(key("", 124, .shift) == .move(.right, extend: true))
        #expect(key("a", 0, .command) == .selectAll)
        #expect(key("k", 40, .command) == nil)
        // The same with the left hand alone.
        #expect(key("d") == .decide(.keep) && key("z") == .decide(Decision.none) && key("z", 6, .command) == nil)
        #expect(key("a") == .move(.left, extend: false) && key("f") == .move(.right, extend: false))
    }

    @Test func typingNeverTriggersThem() {
        for (text, code) in [("k", 40), ("x", 7), ("3", 20), (" ", 49), ("\r", 36), ("", 123), ("\u{1B}", 53)] {
            #expect(key(text, UInt16(code), [], .text) == nil)
        }
        #expect(key("a", 0, .command, .text) == nil)
        #expect(key("", 125, [], .list) == nil)  // the sidebar keeps its arrow keys
        #expect(key("k", 40, [], .list) == .decide(.keep))
        // With a large image open, the arrow keys go through the images, whatever was clicked last.
        func viewing(_ code: UInt16, _ focus: KeyCommand.FocusKind) -> KeyCommand? { KeyCommand(characters: "", keyCode: code, modifiers: [], focus: focus, isViewing: true) }
        #expect(viewing(124, .list) == .move(.right, extend: false) && viewing(123, .otherControl) == .move(.left, extend: false))
        #expect(viewing(49, .list) == .toggleViewer && viewing(49, .otherControl) == nil && viewing(124, .text) == nil)
    }
}

@MainActor
struct ViewerClickTests {
    /// Real clicks, because a zoomed image that is only cut off on screen still takes the clicks meant for the bar above it.
    @Test func issueBoxesButtonWorksWhileZoomed() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let file = library.folder.appending(path: "tall.png")
        try Synthetic.write(file, width: 400, height: 640)
        try library.create { try $0.addImage(1, path: file.path) }
        let model = library.model()
        await model.start()
        model.openViewer(1)

        let size = CGSize(width: 900, height: 600)
        let window = OffscreenWindow(size: size, styleMask: [.borderless])
        window.contentView = NSHostingView(rootView: ViewerView().environment(model).frame(width: size.width, height: size.height))
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .seconds(1))

        func click(_ point: CGPoint, count: Int = 1) async throws {
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1))
            }
            // A native button waits for the release inside its own press, so the release has to be queued first.
            NSApp.postEvent(try event(.leftMouseUp), atStart: false)
            window.sendEvent(try event(.leftMouseDown))
            if let up = NSApp.nextEvent(matching: .leftMouseUp, until: .now, inMode: .default, dequeue: true) { window.sendEvent(up) }
            try await Task.sleep(for: .milliseconds(60))
        }

        let before = model.showIssueBoxes
        var button: CGPoint?
        for x in stride(from: size.width - 150, to: size.width - 330, by: -20) where button == nil {
            try await click(CGPoint(x: x, y: size.height - 17))
            if model.showIssueBoxes != before { button = CGPoint(x: x, y: size.height - 17) }
        }
        let spot = try #require(button, "The button was not found at normal size")

        func find(_ view: NSView) -> NSView? { "\(type(of: view))" == "CatcherView" ? view : view.subviews.lazy.compactMap(find).first }
        let content = try #require(window.contentView), pane = try #require(find(content))
        func edgeIsImage() throws -> Bool {
            let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let color = try #require(bitmap.colorAt(x: 10, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            return color.redComponent - color.greenComponent > 0.4
        }
        #expect(try !edgeIsImage())
        pane.mouseUp(with: try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: CGPoint(x: size.width / 2, y: size.height / 2), modifierFlags: [], timestamp: 0,
                                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 2, pressure: 0)))
        try await Task.sleep(for: .milliseconds(300))
        #expect(try edgeIsImage(), "The image did not zoom")
        try await click(spot)
        #expect(model.showIssueBoxes == before)
        try await click(spot)
        #expect(model.showIssueBoxes != before)
    }
}
