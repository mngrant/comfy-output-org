import AppKit
import SwiftUI
import Testing
@testable import ComfyOutputOrg

/// The window's content must never ask for more height than the window has. If it does, macOS centers it,
/// and the top of the sidebar and the bars at the bottom end up outside the window.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct WindowFitTests {
    /// Opens the main window out of sight in its smallest and in a usual size, and lets the layout choose its own height.
    private func expectFit(_ model: AppModel, _ name: String) async throws {
        let window = OffscreenWindow(size: CGSize(width: 1360, height: 860))
        let host = NSHostingView(rootView: AnyView(RootView().environment(model)))
        defer { host.rootView = AnyView(EmptyView()); host.layoutSubtreeIfNeeded(); window.close() }
        window.contentView = host
        window.orderFrontRegardless()
        func columns(_ view: NSView) -> [NSView] { (view is NSSplitView ? [view] : []) + view.subviews.flatMap(columns) }
        for size in [CGSize(width: 1360, height: 860), CGSize(width: 960, height: 600)] {
            window.setContentSize(size)
            try await Task.sleep(for: .milliseconds(200))
            let frames = columns(host).map { $0.convert($0.bounds, to: nil) }
            #expect(!frames.isEmpty, "\(name)")
            for frame in frames {
                #expect(frame.minY >= -1 && frame.maxY <= size.height + 1, "\(name): \(frame.height) points high in a window of \(size.height)")
            }
        }
    }

    /// Waits as long as `isPending`, for 10 seconds at most.
    private func wait(_ line: Int = #line, _ isPending: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(10)
        while isPending() {
            guard ContinuousClock.now < limit else { Issue.record("Gave up waiting in line \(line)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func contentIsNeverTallerThanTheWindow() async throws {
        let long = try TestLibrary()
        defer { long.remove() }
        try long.create { db in
            for id in 1...61 { try db.addImage(Int64(id)) }
            try db.addAnalysis(61, grade: 60, letter: "D", verdict: "review")
            try db.execute("INSERT INTO postponed VALUES (61, 'hand')")
            try db.execute("INSERT INTO settings VALUES ('remote_enabled', '1'), ('remote_min_images', '2'), ('remote_whole', '1'), ('remote_max_minutes', '10'), ('app_gpu_pace_whole', '20')")
        }
        try long.writeEngine(RentedGPUTests.engine)
        func event(_ rest: String) -> String { #"{"event":"live","image_id":1,"path":"/nowhere/1.png",\#(rest)}"# + "\n" }
        try Data((event(#""kind":"open","model":"qwen3.8:27b-mxfp8""#) + event(#""kind":"plan","faces":[],"hands":[],"crops":[]"#) + event(#""kind":"look","step":1"#)).utf8)
            .write(to: long.folder.appending(path: "live.txt"))
        FileManager.default.createFile(atPath: long.folder.appending(path: "hold").path, contents: nil)
        let model = long.model(keys: MemoryKeyStore("key"))
        await model.start()
        try await expectFit(model, "idle")
        model.selectAll()
        try await expectFit(model, "selected")
        model.analyze(Array(1...60))
        try await wait { model.rented.question == nil }
        let question = try #require(model.rented.question)
        model.rented.answer(question, useGPU: true)
        try await wait { model.rented.status == nil }
        try await expectFit(model, "starting")
        try await wait { model.rented.status?.state != .ready || model.live?.current == nil }
        try await expectFit(model, "too short")
        model.openLive()
        try await expectFit(model, "live")
        model.closeViewer()
        guard case .short(_, let terms) = model.rented.outlook() else { throw CancellationError() }
        model.rented.rentAnother(terms)
        try await expectFit(model, "planned")
        model.rented.dontRentAnother()
        FileManager.default.createFile(atPath: long.folder.appending(path: "times-up").path, contents: nil)
        try await wait { !model.rented.isTimeUp }
        try await expectFit(model, "time up")
        model.openLive()
        try await expectFit(model, "live, time up")
        model.rented.keepMacFree(true)
        #expect(model.rented.isHolding)
        try await expectFit(model, "live, waiting")
        model.closeViewer()
        try await expectFit(model, "waiting")
        model.rented.keepMacFree(false)
        model.closeViewer()
        try FileManager.default.removeItem(at: long.folder.appending(path: "hold"))
        try await wait { model.job != nil }
        #expect(model.provisional == [61])
        try await expectFit(model, "done")
        await model.rented.end()
    }
}
