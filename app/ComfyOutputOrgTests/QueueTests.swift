import AppKit
import Foundation
import Testing
@testable import ComfyOutputOrg

/// The queue as a list, the viewer opened from anywhere, the filter and the activity log.
@MainActor
struct QueueTests {
    private func ready(_ fill: (SQLiteConnection) throws -> Void) async throws -> (TestLibrary, AppModel) {
        let library = try TestLibrary()
        try library.create { try fill($0) }
        let model = library.model()
        await model.start()
        await model.settle()
        return (library, model)
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), "Timed out: \(what)")
    }

    /// Works through the list, and waits for a file go-ID before each grade.
    private static let engine = #"""
        D="$(dirname "$DB")"; [ "$CMD" = analyze ] || { echo '{"event":"result"}'; exit 0; }
        N=0; SEEN=" "
        while :; do
          I=""; for X in $(cat "$IDS"); do case "$SEEN" in *" $X "*) ;; *) I=$X; break;; esac; done
          [ -z "$I" ] && break
          SEEN="$SEEN$I "
          echo "{\"event\":\"live\",\"kind\":\"open\",\"image_id\":$I,\"path\":\"/nowhere/$I.png\",\"model\":\"m\"}"
          while [ ! -e "$D/go-$I" ]; do sleep 0.02; done
          N=$((N+1))
          sqlite3 -cmd ".timeout 5000" "$DB" "INSERT OR REPLACE INTO analyses (image_id, engine_version, grade, letter, verdict, likeness_verdict, summary, analyzed_at) VALUES ($I,'t',90,'A','pass','not_graded','',0)"
          echo "{\"event\":\"live\",\"kind\":\"graded\",\"image_id\":$I,\"grade\":90,\"letter\":\"A\",\"issues\":[]}"
          echo "{\"event\":\"progress\",\"done\":$N,\"image_id\":$I}"
        done
        echo "{\"event\":\"result\",\"analyzed\":$N,\"failed\":0,\"skipped\":0}"
        """#

    private func parts(_ model: AppModel) -> [String: [Int64]] { Dictionary(uniqueKeysWithValues: model.arrangement.groups.map { ($0.title, $0.items) }) }

    @Test(.timeLimit(.minutes(1))) func theQueueIsAListToReviewFrom() async throws {
        let (library, model) = try await ready { db in for id in 1...5 { try db.addImage(Int64(id)) } }
        defer { library.remove() }
        try library.writeEngine(Self.engine)
        func go(_ ids: Int...) throws { for id in ids { try Data().write(to: library.folder.appending(path: "go-\(id)")) } }
        model.show(.queue)
        await model.settle()
        #expect(model.arrangement.count == 0)
        model.analyze([1, 2, 3, 4])
        try await until("the first") { model.live?.imageID == 1 && parts(model)["Being Analyzed"] == [1] }
        #expect(parts(model)["Up Next"] == [2, 3, 4] && model.layout.order == [1, 2, 3, 4])

        // An image that waits is rated and kept as in any other list, and the arrow keys go through the queue.
        model.openViewer(3)
        #expect(model.handle(.move(.left, extend: false)) && model.cursor == 2 && model.viewerOrder == [1, 2, 3, 4])
        model.autoAdvance = true
        #expect(model.handle(.decide(.keep)) && model.item(2)?.review.decision == .keep && model.cursor == 3)
        #expect(model.handle(.rate(4)) && model.item(3)?.review.rating == 4)
        try go(1)
        try await until("the second") { model.live?.imageID == 2 && parts(model)["Graded in This Run"] == [1] }
        #expect(model.handle(.move(.right, extend: false)) && model.cursor == 4)  // while the queue moves on
        model.goBack()
        #expect(model.viewer == .closed)

        #expect(model.inQueue([1, 2, 3, 4, 5]) == [3, 4])
        model.analyzeNext([4])
        await model.settle()
        #expect(parts(model)["Up Next"] == [4, 3])
        model.removeFromQueue([3])
        try go(2, 4)
        try await until("the end") { model.job == nil && model.notice != nil }
        await model.settle()
        #expect(parts(model) == ["Graded in This Run": [4, 2, 1]])
    }

    @Test(.timeLimit(.minutes(1))) func theLiveViewOpensImagesThatTheListBehindItLacks() async throws {
        let (library, model) = try await ready { db in for id in 1...5 { try db.addImage(Int64(id)) } }
        defer { library.remove() }
        try library.writeEngine(Self.engine)
        for id in [1, 2] { try Data().write(to: library.folder.appending(path: "go-\(id)")) }
        model.show(.smart(.notAnalyzed))
        model.analyze([1, 2, 3, 4])
        try await until("the third") { model.live?.imageID == 3 && model.item(2)?.isGraded == true }
        try await until("two graded") { model.live?.recent.count == 2 }
        await model.settle()
        #expect(!model.arrangement.order.contains(1))
        model.openLive()
        let recent = try #require(model.live).recent.map(\.id)
        model.openViewer(recent[0], among: recent)  // before, neither key did anything here
        #expect(model.viewerPosition == 0 && model.handle(.move(.right, extend: false)) && model.cursor == recent[1])
        #expect(model.returnsToLive && model.handle(.closeViewer) && model.viewer == .live)
        model.openViewer(4, among: model.queue)
        #expect(model.handle(.decide(.reject)) && model.item(4)?.review.decision == .reject)
        model.goBack()
        #expect(model.handle(.closeViewer) && model.viewer == .closed)
        // Even without any list, the image on screen is part of the order.
        model.openViewer(1)
        #expect(model.viewerPosition != nil)
        for id in [3, 4] { try Data().write(to: library.folder.appending(path: "go-\(id)")) }
        try await until("the end") { model.job == nil }
    }

    @Test func whatIsLeftOfAnEarlierQueueIsListedToo() async throws {
        let (library, model) = try await ready { db in
            for id in 1...4 { try db.addImage(Int64(id)) }
            try db.execute("INSERT INTO settings VALUES ('app_queue', '3 1 4')")
        }
        defer { library.remove() }
        model.show(.queue)
        await model.settle()
        #expect(parts(model) == ["Waiting to Continue": [3, 1, 4]])
        model.removeFromQueue([1])
        await model.settle()
        #expect(parts(model) == ["Waiting to Continue": [3, 4]] && model.setting("app_queue") == "3 4")
    }

    // MARK: The filter

    @Test func theFilterNarrowsEveryList() async throws {
        let (library, model) = try await ready { db in
            for id in 1...6 { try db.addImage(Int64(id), status: id == 6 ? "cloud_only" : "present", created: 1_700_000_000 - Double(id)) }
            for (id, letter, verdict) in [(1, "A", "pass"), (2, "F", "fail"), (3, "C", "review"), (4, "F", "fail")] { try db.addAnalysis(Int64(id), grade: 50, letter: letter, verdict: verdict) }
            try db.addIssue(2, severity: 5, category: "hands")
            try db.addIssue(2, severity: 2, category: "text")
            try db.addIssue(3, severity: 2, category: "text")
            try db.execute("UPDATE images SET model_family = 'flux' WHERE id IN (1, 2)")
        }
        defer { library.remove() }
        func shown(_ change: (inout ImageFilter) -> Void) async -> [Int64] {
            var filter = ImageFilter()
            change(&filter)
            model.query.filter = filter
            await model.settle()
            return model.arrangement.order.sorted()
        }
        model.query.groups = []
        #expect(await shown { _ in } == [1, 2, 3, 4, 5, 6])
        #expect(model.arrangement.families == ["flux", ""] && model.arrangement.issueKinds == ["hands", "text"])
        #expect(await shown { $0.letters = ["F"] } == [2, 4])
        #expect(await shown { $0.letters = ["A", ""] } == [1, 5, 6])
        #expect(await shown { $0.issues = ["hands"] } == [2])
        #expect(await shown { $0.issues = ["text"]; $0.letters = ["C"] } == [3])
        #expect(await shown { $0.families = [""] } == [3, 4, 5, 6])
        #expect(await shown { $0.places = [.cloudOnly] } == [6])
        model.review(ReviewChange(decision: .keep, rating: 4), for: [1, 5], named: "Test")
        #expect(await shown { $0.decisions = [.keep] } == [1, 5])
        #expect(await shown { $0.leastRating = 5 } == [])
        #expect(model.arrangement.smartCounts[.all] == 6)  // the sidebar counts everything

        // It stays when another list is shown, and works while an image is open.
        #expect(await shown { $0.letters = ["F"] } == [2, 4])
        model.show(.smart(.failed))
        await model.settle()
        #expect(model.query.filter.letters == ["F"] && model.arrangement.count == 2)
        model.show(.smart(.all))
        model.query.filter = ImageFilter()
        await model.settle()
        model.openViewer(3)
        model.query.filter.letters = ["F"]
        await model.settle()
        #expect(model.viewer == .single && model.viewerOrder == [2, 4] && model.cursor == 4)
        model.query.filter.decisions = [.reject]
        await model.settle()
        #expect(model.viewer == .closed)
        var filter = ImageFilter(letters: ["A", "B", ""], decisions: [.none], leastRating: 3, issues: ["other", "hands"])
        #expect(filter.summary() == "Grade A or B or No grade, Issues with hands or other issue, Not reviewed, 3 stars or more")
        filter = ImageFilter(leastRating: 3)
        #expect(filter.isActive && !filter.isActiveForRecipes)
        #expect(ImageFilter(letters: ["A"]).matches(Recipe(id: 1, letter: "A")) && !ImageFilter(letters: ["A"]).matches(Recipe(id: 1)))
    }

    // MARK: The activity log

    @Test func theLogHoldsNoNames() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let log = ActivityLog(home: library.folder, isOn: true)
        #expect(ActivityLog.withoutNames("No GPU from your list can be rented.") == "No GPU from your list can be rented.")
        for text in ["“My photo of Ana” couldn’t be read", "Not found: /Users/ana/ComfyUI_1.png", "ana_00012_.png is damaged", "open \"ana 2\"", "key rpa_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", "https://ana.example.com"] {
            let clean = ActivityLog.withoutNames(text).lowercased()
            #expect(!clean.contains("ana") && !clean.contains("rpa_") && clean.contains("(name)"), "\(clean)")
        }
        log.note("test", ["images": .count(3), "left": .seconds(nil), "why": .reason("“Ana” is busy"), "price": .number(0.59)], now: Date(timeIntervalSince1970: 0))
        #expect(library.text("activity.jsonl") == #"{"at":"1970-01-01T00:00:00Z","event":"test","facts":{"images":3,"price":0.59,"why":"(name) is busy"}}"# + "\n")
        log.count("key.keep.viewer"); log.count("key.keep.viewer"); log.count("list.queue")
        #expect(!library.text("activity.jsonl").contains("used"))
        log.flush()
        #expect(library.text("activity.jsonl").contains(#""event":"used","facts":{"key.keep.viewer":2,"list.queue":1}"#))
        log.largest = 100
        log.note("more"); log.note("newest")
        #expect(library.text("activity.jsonl").contains("newest") && !library.text("activity.jsonl").contains("used") && FileManager.default.fileExists(atPath: log.older.path))
        log.isOn = false
        log.clear()
        log.note("off"); log.count("off"); log.flush()
        #expect(!FileManager.default.fileExists(atPath: log.file.path) && !FileManager.default.fileExists(atPath: log.older.path))
    }

    @Test func theLogComparesDecisionsWithGrades() async throws {
        let (library, model) = try await ready { db in
            for id in 1...2 { try db.addImage(Int64(id), path: "/nowhere/secret-name-\(id).png", subject: "Ana", prompt: "a secret prompt") }
            try db.addAnalysis(1, grade: 95, letter: "A", verdict: "pass")
        }
        defer { library.remove() }
        model.selection = [1, 2]
        #expect(model.handle(.decide(.reject)) && !model.handle(.closeViewer))
        model.log.flush()
        let text = library.text("activity.jsonl")
        #expect(text.contains(#""reject.pass":1"#) && text.contains(#""reject.ungraded":1"#) && text.contains(#""key.reject.grid":1"#) && text.contains(#""key.close.grid.ignored":1"#))
        #expect(text.contains(#""event":"launch""#) && !text.contains("secret") && !text.contains("Ana"))
    }
}
