import Foundation
import Testing
@testable import ComfyOutputOrg

struct JSONLParserTests {
    private let text = """
    {"event":"start","command":"index","total":null}
    {"event":"progress","done":1,"total":2,"path":"/a/é 🎨.png","image_id":12}

    not json
    {"event":"result","added":2}
    """ + "\n"

    @Test(arguments: [1, 2, 3, 7, 64, 10_000])
    func anyChunkSizeGivesTheSameEvents(size: Int) {
        var parser = JSONLParser()
        let data = Data(text.utf8)
        var events: [EngineEvent] = []
        for start in stride(from: 0, to: data.count, by: size) {
            events += parser.feed(data.subdata(in: start..<min(start + size, data.count)))
        }
        events += parser.finish()
        #expect(events.count == 4)
        #expect(events[0] == .start(command: "index", total: nil))
        #expect(events[1] == .progress(done: 1, total: 2, path: "/a/é 🎨.png", imageID: 12))
        #expect(events[2] == .unrecognized)
        guard case .result(let result) = events[3] else { Issue.record("no result"); return }
        #expect(result["added"]?.int == 2)
    }

    @Test func lastLineWithoutNewlineIsKept() {
        var parser = JSONLParser()
        #expect(parser.feed(Data(#"{"event":"error","message":"No"}"#.utf8)).isEmpty)
        #expect(parser.finish() == [.error(message: "No")])
        #expect(parser.finish().isEmpty)
    }
}

struct EngineClientTests {
    private func collect(_ library: TestLibrary, _ client: EngineClient = EngineClient(), _ command: String = "index") async throws -> [EngineEvent] {
        var events: [EngineEvent] = []
        for try await event in try await client.run(["--db", "x", command], executable: library.executable) { events.append(event) }
        return events
    }

    @Test func success() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.writeEngine(#"""
        echo '{"event":"start","command":"index","total":1}'
        printf '{"event":"progress","do'; sleep 0.05; echo 'ne":1,"total":1}'
        echo '{"event":"result","added":1}'
        """#)
        let client = EngineClient()
        #expect(try await collect(library, client).count == 3)
        #expect(await client.isRunning == false)
        #expect(try await collect(library, client).count == 3)  // and it can run again
    }

    @Test func engineErrorIsPassedOnInPlainWords() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.writeEngine(#"echo 'Traceback (most recent call last)' >&2; echo '{"event":"error","message":"Ollama isn’t running."}'; exit 1"#)
        await #expect(throws: EngineFailure.reported("Ollama isn’t running.")) { try await collect(library) }
    }

    @Test func crashWithoutMessage() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.writeEngine("echo 'Traceback' >&2; echo 'No module named x' >&2; exit 3")
        await #expect(throws: EngineFailure.stoppedUnexpectedly("It ended with status 3. No module named x")) { try await collect(library) }
        try library.writeEngine("exit 0")  // success without a result isn't success
        await #expect(throws: EngineFailure.stoppedUnexpectedly("It ended with status 0.")) { try await collect(library) }
        try library.writeEngine("kill -9 $$")
        await #expect(throws: EngineFailure.stoppedUnexpectedly("macOS or another program ended it.")) { try await collect(library) }
    }

    /// What Python says when macOS won't let it read its own script.
    @Test func anEngineThatMacOSBlocksIsExplained() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.writeEngine("echo \"python: can't open file 'imageorg': [Errno 1] Operation not permitted\" >&2; exit 2")
        await #expect(throws: EngineFailure.blocked(signatureIsValid: AppSignature.isValid())) { try await collect(library) }
        #expect(EngineFailure.blocked(signatureIsValid: false).errorDescription?.contains("certificate") == true)
        #expect(AppSignature.isValid(URL(fileURLWithPath: "/System/Applications/Calculator.app")) && !AppSignature.isValid(library.folder))
    }

    @Test func missingEngine() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        await #expect(throws: EngineFailure.notInstalled(library.engine.path)) { try await collect(library) }
    }

    @Test(.timeLimit(.minutes(1))) func noisyLogDoesNotBlock() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        // About 4 MB on stderr, far more than a pipe holds.
        try library.writeEngine(#"""
        head -c 4000000 /dev/zero | tr '\0' 'x' >&2
        for i in $(seq 1 500); do echo "{\"event\":\"progress\",\"done\":$i,\"total\":500}"; done
        echo '{"event":"result"}'
        """#)
        #expect(try await collect(library).count == 501)
    }

    @Test(.timeLimit(.minutes(1))) func cancelStopsAndOnlyOneJobRuns() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.writeEngine(#"""
        trap 'echo "{\"event\":\"cancelled\",\"done\":7}"; exit 0' TERM
        echo '{"event":"start","total":100}'
        while true; do sleep 0.05; done
        """#)
        let client = EngineClient()
        var last: EngineEvent?
        for try await event in try await client.run(["--db", "x", "analyze"], executable: library.executable) {
            if case .start = event {
                await #expect(throws: EngineFailure.busy) { try await client.run(["a"], executable: library.executable) }
                await client.cancel()
            }
            last = event
        }
        #expect(last == .cancelled(done: 7))
        #expect(await client.isRunning == false)
    }

    @Test(.timeLimit(.minutes(1))) func cancelWorksWhenTheEngineJustDies() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.writeEngine(#"echo '{"event":"progress","done":3,"total":9}'; exec sleep 30"#)
        let client = EngineClient()
        var last: EngineEvent?
        for try await event in try await client.run(["--db", "x", "analyze"], executable: library.executable) {
            if case .progress = event { await client.cancel() }
            last = event
        }
        #expect(last == .cancelled(done: 3))
    }
}
