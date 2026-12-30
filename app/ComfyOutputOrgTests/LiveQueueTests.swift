import AppKit
import OSLog
import SwiftUI
import Testing
@testable import ComfyOutputOrg

/// SwiftUI's own list ended the app when it held a long queue whose order changed and the live view was then left.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct LiveQueueTests {
    @Test func leavingTheLiveViewWithALongQueueIsSafe() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { db in for id in 1...1300 { try db.addImage(Int64(id), subject: "Subject \(id % 7)") } }
        try library.writeEngine("""
        if [ $CMD = analyze ]; then echo '{"event":"start","command":"analyze","total":1200}'
        echo '{"event":"live","image_id":101,"path":"/nowhere/101.png","kind":"open","model":"m"}'
        while [ ! -e "\(library.folder.path)/end" ]; do sleep 0.1; done; fi
        echo '{"event":"result","analyzed":0,"failed":0,"skipped":0}'
        """)
        let model = library.model()
        await model.start()
        model.analyze(Array(101...1300))
        let window = OffscreenWindow(size: CGSize(width: 1360, height: 860))
        let host = NSHostingView(rootView: AnyView(RootView().environment(model)))
        defer { host.rootView = AnyView(EmptyView()); host.layoutSubtreeIfNeeded(); window.close() }
        window.contentView = host
        window.orderFrontRegardless()
        let start = Date.now
        func settle() async throws { try await Task.sleep(for: .milliseconds(200)) }
        try await settle()
        for round in 0..<4 {
            model.openLive()
            try await settle()
            #expect(model.viewer == .live && model.queue.count > 1000)
            if round == 1 { model.analyzeNext(900); try await settle(); model.removeFromQueue([500]); try await settle() }
            if round == 2 { model.moveInQueue(700, to: 105); model.openViewer(700, among: model.queue); try await settle(); model.openLive(); try await settle() }
            model.closeViewer()
            model.show(.smart([.passed, .notReviewed, .all, .failed][round]))
            try await settle()
        }
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let complaints = try store.getEntries(at: store.position(date: start), matching: NSPredicate(format: "composedMessage CONTAINS 'reentrant operation'"))
        #expect(complaints.map(\.date).isEmpty)
        try Data().write(to: library.folder.appending(path: "end"))
        while model.job != nil { try await Task.sleep(for: .milliseconds(10)) }
    }
}
