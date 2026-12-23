import Foundation
import Testing
@testable import ComfyOutputOrg

/// The app and the real Python engine together, on made-up color blocks in a temporary library.
/// Never analyzes, so no vision model is used. Skipped when the engine isn't set up.
/// Uses the project's engine, or the one in TEST_RUNNER_IMAGEORG_TEST_ENGINE when that is set for xcodebuild.
@MainActor
struct RealEngineTests {
    nonisolated static var engine: URL? {
        let chosen = ProcessInfo.processInfo.environment["IMAGEORG_TEST_ENGINE"].map { URL(fileURLWithPath: $0) }
        return (chosen ?? EngineLocation.builtIn).flatMap { FileManager.default.isExecutableFile(atPath: EngineLocation.executable(in: $0).path) ? $0 : nil }
    }

    @Test(.enabled(if: engine != nil), .timeLimit(.minutes(2))) func wholeJourney() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let files = FileManager.default
        // The engine stores real paths, and /var is a link to /private/var.
        let base = try #require(realpath(library.folder.path, nil).map { String(cString: $0) })
        let pictures = URL(fileURLWithPath: base).appending(path: "pictures"), sorted = URL(fileURLWithPath: base).appending(path: "pictures/sorted")
        try files.createDirectory(at: pictures.appending(path: "a"), withIntermediateDirectories: true)
        try files.createDirectory(at: sorted, withIntermediateDirectories: true)
        func picture(_ n: Int) -> URL { pictures.appending(path: "a/synthetic-\(n).png") }
        for n in 1...3 { try Synthetic.write(picture(n), width: 60 + n * 10) }
        let original = try Data(contentsOf: picture(1))
        func exists(_ url: URL) -> Bool { files.fileExists(atPath: url.path) }
        func sidecar(_ url: URL) -> URL { URL(fileURLWithPath: url.path + ".imageorg.json") }

        // init and index
        let model = library.model()
        model.engineDirectory = try #require(Self.engine)
        model.backgroundDelay = .milliseconds(50)
        Task { await model.start() }
        for _ in 0..<600 where model.phase == .starting { try await Task.sleep(for: .milliseconds(100)) }
        if model.phase == .starting { model.stopJob() }
        try #require(model.phase == .ready, "The engine didn't start. If macOS asked to let Comfy Output Org use your Desktop, choose Allow, then run the tests again.")
        await model.settle()
        #expect(model.setting("sidecar_location") == "off")  // new libraries save none unless asked
        model.setSetting("sidecar_location", "beside")
        await model.index([pictures.path])
        try #require(model.alert == nil, "\(model.alert?.text ?? "")")
        #expect(model.items.count == 3 && model.roots.map(\.path) == [pictures.path])
        func id(_ n: Int) throws -> Int64 { try #require(model.items.first { $0.filename == "synthetic-\(n).png" }).id }
        let one = try id(1), two = try id(2)

        // Reviews reach the sidecar files on their own, for the edited images only.
        model.review(ReviewChange(decision: .keep, subjectOverride: .some("Ana")), for: [one], named: "Keep")
        model.review(ReviewChange(decision: .reject), for: [two], named: "Reject")
        await model.prepareToQuit()
        let written = try String(contentsOf: sidecar(picture(1)), encoding: .utf8)
        #expect(written.contains("Ana") && written.contains("keep"))
        #expect(exists(sidecar(picture(2))) && !exists(sidecar(picture(3))))

        // plan, apply, undo
        let plan = try await model.makePlan(template: "{subject}", destination: sorted.path, ids: [one]).get()
        let moved = sorted.appending(path: "Ana/synthetic-1.png")
        #expect(plan.moves.map(\.dst) == [moved.path])
        #expect(exists(picture(1)) && !exists(moved))
        await model.applyPlan()
        #expect(!exists(picture(1)) && !exists(sidecar(picture(1))) && exists(sidecar(moved)))
        #expect(try Data(contentsOf: moved) == original)
        #expect(model.item(one)?.path == moved.path)
        await model.undoFiles(batch: try #require(model.notice?.undoBatch))
        #expect(try Data(contentsOf: picture(1)) == original)
        #expect(!exists(moved) && model.item(one)?.path == picture(1).path)

        // Trash one rejected file and take it back out.
        await model.trash([one, two])
        #expect(exists(picture(1)) && !exists(picture(2)))
        #expect(model.item(two) == nil)
        await model.undoFiles(batch: try #require(model.notice?.undoBatch))
        #expect(exists(picture(2)) && model.item(two)?.review.decision == .reject, "\(model.notice?.details ?? [])")

        // Organize and remove an extra copy in one pass, then put both back.
        let copy = pictures.appending(path: "a/again.png")
        try files.copyItem(at: picture(3), to: copy)
        await model.index([pictures.path])
        let three = try id(3), again = try #require(model.items.first { $0.filename == "again.png" }).id
        let both = try await model.makePlan(template: "All", destination: sorted.path, ids: [three, again], removingCopies: true).get()
        #expect(both.moves.count == 1 && both.copies.count == 1)
        await model.applyPlan()
        #expect(!exists(copy) && !exists(picture(3)) && model.notice?.text.contains("1 extra copy") == true)
        #expect([three, again].compactMap { model.item($0) }.count == 1)
        await model.undoFiles(batch: try #require(model.notice?.undoBatch))
        #expect(exists(copy) && exists(picture(3)), "\(model.notice?.details ?? [])")
        try files.removeItem(at: copy)
        await model.index([pictures.path])

        // New levels change an existing verdict.
        let connection = try SQLiteConnection(path: library.database.path)
        try connection.addAnalysis(one, grade: 50, letter: "D", verdict: "review")
        try connection.addIssue(one, severity: 2)
        model.setSetting("pass_at", "2")
        model.setSetting("fail_below", "1")
        let clock = ContinuousClock(), start = clock.now
        while model.item(one)?.verdict != .pass, clock.now - start < .seconds(30) { try await Task.sleep(for: .milliseconds(50)) }
        print("Regrade took \(clock.now - start)")
        #expect(model.item(one)?.verdict == .pass)

        // Forgetting the folder leaves every file.
        await model.removeRoot(try #require(model.roots.first))
        #expect(model.roots.isEmpty && model.items.isEmpty)
        for n in 1...3 { #expect(exists(picture(n))) }
        #expect(model.alert == nil, "\(model.alert?.text ?? "")")
    }
}
