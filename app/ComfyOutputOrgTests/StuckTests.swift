import Foundation
import Testing
@testable import ComfyOutputOrg

/// An engine that hangs must not hold up the queue for hours.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct StuckTests {
    /// Opens the first image of the list. Hangs there, and ignores every request to stop, as long as `stuck` exists.
    private static let engine = #"""
    D="$(dirname "$DB")"
    [ "$CMD" = analyze ] || { echo '{"event":"result"}'; exit 0; }
    case "$ARGS" in *--remote*) read -r LINE;; esac
    cat "$IDS" | tr '\n' ' ' >> "$D/lists.txt"; echo >> "$D/lists.txt"
    N=0; echo '{"event":"start","command":"analyze","total":3}'
    for ID in $(cat "$IDS"); do
      echo '{"event":"live","image_id":'$ID',"path":"/nowhere/'$ID'.png","kind":"open","model":"m"}'
      if [ -f "$D/stuck" ] && [ $ID != 1 ]; then trap '' TERM USR1; while [ -f "$D/stuck" ]; do sleep 0.05; done; fi
      N=$((N+1)); echo '{"event":"progress","done":'$N',"total":3,"path":"/nowhere/'$ID'.png","image_id":'$ID'}'
    done
    echo '{"event":"result","analyzed":'$N',"failed":0,"skipped":0}'
    """#

    private static let short = (withGPU: Duration.milliseconds(500), alone: Duration.milliseconds(500)), long = (withGPU: Duration.seconds(30), alone: Duration.seconds(30))

    private func prepared() async throws -> (TestLibrary, AppModel) {
        let library = try TestLibrary()
        try library.create { db in for id in 1...3 { try db.addImage(Int64(id)) } }
        try library.writeEngine(Self.engine)
        try Data().write(to: library.folder.appending(path: "stuck"))
        let model = library.model()
        await model.start()
        model.rented.beat = .milliseconds(50)
        model.patience = Self.long
        model.stopLimit = .milliseconds(300)
        return (library, model)
    }

    private func until(_ line: Int = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<2000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), "Timed out in line \(line)")
    }

    @Test func aStuckEngineIsReplacedAndNothingIsLost() async throws {
        let (library, model) = try await prepared()
        defer { library.remove() }
        model.analyze([1, 2, 3])
        func lists() -> [String] { library.text("lists.txt").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) } }
        try await until { model.live?.imageID == 2 }
        model.patience = Self.short
        try await until { model.notice?.text.contains("stood still") == true }
        model.patience = Self.long  // the next engine may be slow to start on a busy Mac
        try await until { lists().count == 2 }
        try FileManager.default.removeItem(at: library.folder.appending(path: "stuck"))
        try await until { model.job == nil && model.notice?.text.contains("Analyzed 3 images") == true }  // counted across both engines
        #expect(lists() == ["1 2 3", "2 3"])  // the one that was cut off comes first again
        #expect(model.alert == nil && model.stillWaiting.isEmpty)
        #expect(library.text("activity.jsonl").contains("engine_stuck"))
        #expect(model.rented.agreed.isEmpty)
    }

    @Test func anEngineThatIsAlwaysStuckIsStopped() async throws {
        let (library, model) = try await prepared()
        defer { library.remove() }
        model.analyze([1, 2, 3])
        try await until { model.live?.imageID == 2 }
        model.patience = Self.short
        try await until { model.alert != nil && model.job == nil }
        #expect(model.alert?.title == "The analysis is stuck")
        #expect(model.stillWaiting == [2, 3])
        try await until { library.text("activity.jsonl").components(separatedBy: "engine_stuck").count == 5 }  // the first and three more
        #expect(library.text("lists.txt").split(separator: "\n").count <= 4)  // on a busy Mac, one can be stopped before it reads its list
    }

    @Test func aReportNamesOnlyPlacesInTheCode() {
        let report = """
        Thread 0x000000016f0 (most recent call first):
          File "/Users/someone/engine/lib/threading.py", line 359 in wait
          File "/Users/someone/engine/src/imageorg/analysis/remote.py", line 401 in _last

        Thread 0x000000016f1 (most recent call first):
          File "/Users/someone/engine/lib/threading.py", line 359 in wait
          File "/Users/someone/engine/src/imageorg/analysis/remote.py", line 401 in _last

        Current thread 0x000000016f2 (most recent call first):
          File "/Users/someone/engine/src/imageorg/cli.py", line 163 in _watch_cloud
        """
        #expect(EngineRun.places(in: report) == "threading:359 remote:401 | cli:163")
        #expect(ActivityLog.withoutNames(EngineRun.places(in: report)) == "threading:359 remote:401 | cli:163")
        #expect(EngineEvent(line: Data(#"{"event":"trouble","what":"TypeError","where":"cli:163"}"#.utf8)) == .trouble(what: "TypeError", place: "cli:163"))
    }
}
