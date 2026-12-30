import AppKit
import SwiftUI
import Testing
@testable import ComfyOutputOrg

@MainActor
struct AppModelTests {
    private func ready(_ library: TestLibrary, _ fill: (SQLiteConnection) throws -> Void) async throws -> AppModel {
        try library.create(fill)
        let model = library.model()
        await model.start()
        #expect(model.phase == .ready)
        model.query = ViewQuery(sort: .name)
        await model.settle()
        return model
    }

    private func stored(_ library: TestLibrary, _ id: Int64) async throws -> Review? {
        try await LibraryDatabase(path: library.database.path).items(ids: [id]).first?.review
    }

    /// It used to jump back when the library was read in the same moment, for example at the end of a run.
    @Test func aSettingChangedWhileTheLibraryIsReadStays() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { try $0.addImage(1) }
        let model = library.model()
        await model.start()
        for n in 1...60 {
            async let reading: Void = model.reload()
            for _ in 0..<(n % 12) { await Task.yield() }
            model.setSetting("remote_keep_minutes", "\(n)")
            await reading
            #expect(model.setting("remote_keep_minutes") == "\(n)")
        }
    }

    @Test func firstStartCreatesTheLibrary() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let template = library.folder.appending(path: "template.sqlite")
        try library.create(at: template).execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try library.writeEngine(#"[ "$CMD" = init ] && cp "\#(template.path)" "$DB" && echo '{"event":"result","db":"x"}'"#)
        let model = library.model()
        await model.start()
        #expect(model.phase == .ready)
        #expect(library.text("calls.txt").contains("--db \(library.database.path) init"))
    }

    @Test func missingEngineIsExplained() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = library.model()
        await model.start()
        guard case .needsEngine(let message) = model.phase else { Issue.record("wrong phase"); return }
        #expect(message.contains("uv sync"))
    }

    @Test func reviewsAreSavedAndUndone() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { for id in 1...3 { try $0.addImage(Int64(id)) } }
        model.selection = [1, 2]
        model.cursor = 1
        #expect(model.handle(.decide(.keep)))
        #expect(model.handle(.rate(4)))
        await model.finishWrites()
        #expect(try await stored(library, 1) == Review(decision: .keep, rating: 4))
        #expect(try await stored(library, 3) == Review())

        // Undo steps are grouped by run loop turn, so both keys may undo together or apart.
        while model.undoTitle != nil { model.undoReview() }
        await model.finishWrites()
        #expect(model.item(1)?.review == Review())
        #expect(try await stored(library, 1) == Review())
        while model.redoTitle != nil { model.redoReview() }
        await model.finishWrites()
        #expect(try await stored(library, 2) == Review(decision: .keep, rating: 4))
    }

    @Test func subjectAndNotesApplyToTheWholeSelection() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { for id in 1...2 { try $0.addImage(Int64(id), subject: "Auto") } }
        model.review(ReviewChange(subjectOverride: .some(" Ana "), notes: .some("good")), for: [1, 2], named: "Subject")
        #expect(model.item(2)?.effectiveSubject == "Ana")
        model.review(ReviewChange(subjectOverride: .some("  ")), for: [1], named: "Subject")
        #expect(model.item(1)?.effectiveSubject == "Auto")
        await model.finishWrites()
        #expect(try await stored(library, 1) == Review(notes: "good"))
        #expect(try await stored(library, 2) == Review(subjectOverride: "Ana", notes: "good"))
    }

    @Test func recentlyAnalyzedHasItsOwnArrangement() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) {
            for id in 1...3 { try $0.addImage(Int64(id)) }
            try $0.addAnalysis(1, grade: 90, letter: "A", verdict: "pass")
            try $0.addAnalysis(2, grade: 90, letter: "A", verdict: "pass")
            try $0.run("UPDATE analyses SET analyzed_at = 1766000000 + image_id * 86400, duration_s = 14.5", [])
        }
        model.query = ViewQuery(groups: [.subject, .model], sort: .worst)
        model.show(.smart(.recentlyAnalyzed))
        await model.settle()
        #expect(model.query == ViewQuery(scope: .smart(.recentlyAnalyzed), groups: [.batch], sort: .analyzed))
        #expect(model.arrangement.groups.map(\.items) == [[2], [1]])
        #expect(model.item(2)?.analyzedAt == 1_766_172_800 && model.item(2)?.analysisSeconds == 14.5)
        model.query.groups = [.batch, .subject]
        model.show(.smart(.keep))
        #expect(model.query == ViewQuery(scope: .smart(.keep), groups: [.subject, .model], sort: .worst))
        model.show(.smart(.recentlyAnalyzed))
        #expect(model.query.groups == [.batch, .subject])
        let next = AppModel(location: model.location, defaults: model.defaults, keys: MemoryKeyStore())  // the next launch starts at All Images, arranged as before
        #expect(next.query == ViewQuery(groups: [.subject, .model], sort: .worst))
    }

    @Test func decidingInNotReviewedMovesOn() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { for id in 1...3 { try $0.addImage(Int64(id)) } }
        model.query.scope = .smart(.notReviewed)
        await model.settle()
        model.click(2, command: false, shift: false)
        _ = model.handle(.decide(.reject))
        await model.settle()
        #expect(model.arrangement.order == [1, 3])
        #expect(model.cursor == 3 && model.selection == [3])
    }

    @Test func viewerKeepsItsOrderAndAdvances() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { for id in 1...3 { try $0.addImage(Int64(id)) } }
        model.query.scope = .smart(.notReviewed)
        await model.settle()
        model.openViewer(1)
        _ = model.handle(.decide(.keep))
        await model.settle()
        #expect(model.cursor == 2)
        _ = model.handle(.move(.left, extend: false))
        #expect(model.cursor == 1)  // still reachable after leaving the list
        model.autoAdvance = false
        _ = model.handle(.decide(.reject))
        #expect(model.cursor == 1)
        #expect(model.handle(.closeViewer))
        await model.settle()
        #expect(model.viewer == .closed)
    }

    @Test func selectionSurvivesReload() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { for id in 1...5 { try $0.addImage(Int64(id)) } }
        model.click(2, command: false, shift: false)
        model.click(4, command: false, shift: true)
        #expect(model.selection == [2, 3, 4])
        try library.writeEngine(#"echo '{"event":"result","added":0,"cloud_only":3}'"#)
        await model.index(["/some folder"])
        #expect(model.selection == [2, 3, 4])
        #expect(model.notice?.text == "Folders read: 3 in iCloud only.")
        #expect(library.text("calls.txt").contains("index /some folder"))
    }

    @Test func setupWaitsForContinueAndSendsBothFolders() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { try $0.execute("DELETE FROM roots") }
        try library.writeEngine(#"echo '{"event":"error","message":"The disk was ejected."}'; exit 1"#)
        model.setupFolders = ["/comfy/output"]
        await model.addSourceFolders(["/comfy/input"])
        #expect(!model.handle(.toggleViewer))  // Return presses Continue
        #expect(model.sourceDirs == ["/comfy/input"])
        #expect(library.text("calls.txt").isEmpty)  // nothing is read before Continue

        await model.finishSetup()
        #expect(library.text("calls.txt").contains("index /comfy/output --source-dir /comfy/input"))
        #expect(model.alert != nil)
        #expect(model.setupFolders == ["/comfy/output"])  // still there to try again
        #expect(model.sourceDirs == ["/comfy/input"])
    }

    @Test func sourcePhotosAddedLaterAreMatchedAtOnce() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { try $0.addImage(1) }
        try library.writeEngine(#"echo '{"event":"result","added":0}'"#)
        await model.addSourceFolders(["/comfy/input"])
        #expect(library.text("calls.txt").contains("index \(library.folder.path) --source-dir /comfy/input"))
    }

    @Test func downloadingReadsTheFolderAgain() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in
            for id in 1...3 { try db.addImage(Int64(id), status: id == 1 ? "present" : "cloud_only") }
        }
        try library.writeEngine(#"echo '{"event":"result","added":0}'"#)
        var started: [String] = []
        model.cloudDownload.start = { started.append($0) }
        model.cloudDownload.isLocal = { started.contains($0) }
        model.requestDownload([1, 2, 3])
        #expect(model.downloadRequest == [2, 3])  // asks first
        #expect(started.isEmpty)
        await model.download([1, 2, 3])
        #expect(started == ["/nowhere/2.png", "/nowhere/3.png"])
        #expect(library.text("calls.txt").contains("index \(library.folder.path)"))
        #expect(model.notice?.text == "Downloaded 2 images.")
        #expect(model.job == nil)
    }

    static let liveEvents = #"""
        {"event":"live","kind":"open","image_id":1,"path":"/nowhere/1.png","model":"test-model"}
        {"event":"live","kind":"plan","image_id":1,"faces":[[0.1,0.1,0.2,0.2]],"hands":[],"crops":[{"part":"face","box":[0,0,0.5,0.5]},{"part":"mouth","box":[0.1,0.3,0.1,0.1]},{"part":"hand","box":[0.5,0.5,0.2,0.2]},{"part":"hand","box":[0.7,0.5,0.2,0.2]}]}
        {"event":"live","kind":"look","image_id":1,"step":1}
        {"event":"live","kind":"found","image_id":1,"issue":{"category":"hands","severity":4,"confidence":0.8,"description":"Six fingers.","detector":"vlm:full","x":0.5,"y":0.5,"w":0.1,"h":0.1}}
        {"event":"live","kind":"again","image_id":1}
        {"event":"live","kind":"found","image_id":1,"issue":{"category":"text","severity":2,"confidence":0.8,"description":"Unreadable sign.","detector":"vlm:full","x":null,"y":null,"w":null,"h":null}}
        {"event":"live","kind":"look","image_id":1,"step":4}
        """#

    @Test func liveEventsBecomeSteps() throws {
        var live = LiveAnalysis()
        func feed(_ line: String) { if case .live(let moment) = EngineEvent(line: Data(line.utf8)) { live.apply(moment) } else { Issue.record("not live") } }
        Self.liveEvents.split(separator: "\n").forEach { feed(String($0)) }
        #expect(live.steps.map(\.title) == ["Find faces and hands", "Look at the whole image", "Look closely at the face", "Look closely at the mouth", "Look closely at hand 1",
                                            "Look closely at hand 2", "Compare the face with the source photo", "Work out the grade"])
        #expect(live.steps[0].lines == [.note("1 face and 0 hands found")])
        #expect(live.current?.id == 4 && live.current?.box == NormalizedBox(x: 0.5, y: 0.5, width: 0.2, height: 0.2))
        #expect(live.issues.map(\.text) == ["Unreadable sign."] && live.steps[1].lines.count == 2)  // the unreadable answer was dropped
        feed(#"{"event":"live","kind":"graded","image_id":1,"grade":91.4,"letter":"A","summary":"Fine.","issues":[],"ruled_out":["Unreadable sign."]}"#)
        #expect(live.ruledOut == ["Unreadable sign."])
        #expect(live.current == nil && live.issues.isEmpty && live.graded?.letter == "A" && live.summary == "Fine.")
        feed(#"{"event":"live","kind":"open","image_id":2,"path":"/nowhere/2.png","model":"test-model"}"#)
        #expect(live.graded == nil && live.recent.map(\.id) == [1] && live.steps.count == 1)
        for odd in [#"{"event":"live"}"#, #"{"event":"live","kind":"later"}"#, #"{"event":"live","kind":"look","step":99}"#, #"{"event":"live","kind":"found"}"#,
                    #"{"event":"live","kind":"plan","crops":[{"box":[1]}],"faces":3}"#] { feed(odd) }
    }

    @Test(.timeLimit(.minutes(1))) func analysisCanBeWatchedAndQuittingWarns() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in for id in 1...3 { try db.addImage(Int64(id)) } }
        #expect(model.quitWarning == nil)
        model.openLive()
        #expect(model.viewer == .closed)  // nothing to watch yet
        let go = library.folder.appending(path: "go")
        try library.writeEngine("""
            echo '{"event":"start","command":"analyze","total":3}'
            echo '{"event":"progress","done":1,"total":3,"image_id":3}'
            cat <<'END'
            \(Self.liveEvents)
            END
            while [ ! -e "\(go.path)" ]; do sleep 0.02; done
            echo '{"event":"result","analyzed":3,"failed":0,"skipped":0}'
            """)
        model.selection = [2]
        model.analyze([1, 2, 3])
        while model.live?.current?.id != 4 { try await Task.sleep(for: .milliseconds(5)) }
        model.openLive()
        #expect(model.viewer == .live && model.job?.isAnalysis == true)
        #expect(model.reviewTargets.isEmpty && !model.handle(.decide(.reject)) && !model.handle(.rate(5)))
        let warning = try #require(model.quitWarning)
        #expect(warning.title == "Quit and stop analyzing?" && warning.text.contains("1 of 3 are done."))
        #expect(model.handle(.closeViewer) && model.viewer == .closed && model.job != nil)  // closing the view doesn't stop the work
        try Data().write(to: go)
        while model.job != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.quitWarning == nil && model.live != nil)
        #expect([1, 2, 3].allSatisfy { model.item($0)?.review.decision == Decision.none })
    }

    /// Works like the real engine with --follow: opens an image, waits for a file named go-ID, grades it, then reads the list again.
    static let followingEngine = #"""
        D="$(dirname "$DB")"; N=0; SEEN=" "
        while :; do
          I=""; for X in $(cat "$IDS"); do case "$SEEN" in *" $X "*) ;; *) I=$X; break;; esac; done
          [ -z "$I" ] && break
          SEEN="$SEEN$I "; echo "$I" >> "$D/order.txt"
          echo "{\"event\":\"live\",\"kind\":\"open\",\"image_id\":$I,\"path\":\"/nowhere/$I.png\",\"model\":\"m\"}"
          while [ ! -e "$D/go-$I" ]; do sleep 0.02; done
          N=$((N+1))
          for T in 1 2 3; do (trap '' TERM; exec sqlite3 -cmd ".timeout 5000" "$DB" "INSERT INTO analyses (image_id, engine_version, grade, letter, verdict, likeness_verdict, summary, analyzed_at) VALUES ($I,'t',90,'A','pass','not_graded','',0)") && break; done  # a stop also reaches this helper, and can end it before it ignores that
          echo "{\"event\":\"live\",\"kind\":\"graded\",\"image_id\":$I,\"grade\":90,\"letter\":\"A\",\"issues\":[]}"
        done
        echo "{\"event\":\"result\",\"analyzed\":$N,\"failed\":0,\"skipped\":0}"
        """#

    @Test(.timeLimit(.minutes(1))) func queueIsEditedWhileItRuns() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in
            for id in 1...8 { try db.addImage(Int64(id), status: id == 8 ? "cloud_only" : "present") }
            try db.addAnalysis(7, grade: 90, letter: "A", verdict: "pass")
        }
        try library.writeEngine(Self.followingEngine)
        func go(_ id: Int) throws { try Data().write(to: library.folder.appending(path: "go-\(id)")) }
        func opened(_ id: Int64) async throws { while model.live?.imageID != id { try await Task.sleep(for: .milliseconds(5)) } }
        #expect(!model.queueIsOpen && model.queueable([1]).isEmpty)
        model.analyze([1, 2, 3, 4])
        try await opened(1)
        #expect(model.queue == [2, 3, 4])
        #expect(model.queueable([1, 2, 5, 6, 7, 8]) == [5, 6])  // not the current one, queued, graded or iCloud-only ones
        model.analyze([5, 6, 7])  // joins the queue instead of starting something else
        #expect(model.queue == [2, 3, 4, 5, 6] && model.alert == nil)
        model.analyzeNext(5)
        model.removeFromQueue([3])
        model.moveInQueue(4, to: 2)
        #expect(model.queue == [5, 4, 2, 6])
        try go(1)
        try await opened(5)
        #expect(model.queue == [4, 2, 6] && model.queueable([1]).isEmpty)
        try go(5); try go(4)
        try await opened(2)
        model.removeFromQueue(model.queue)
        #expect(model.queue.isEmpty && model.queueIsOpen)
        try go(2)
        while model.notice == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(library.text("order.txt") == "1\n5\n4\n2\n")
        #expect(model.notice?.text == "Analyzed 4 images.")
        #expect(model.item(3)?.isGraded == false && model.item(6)?.isGraded == false)
    }

    @Test(.timeLimit(.minutes(1))) func rejectsAreAnalyzedLast() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in for id in 1...8 { try db.addImage(Int64(id)) } }
        try library.writeEngine(Self.followingEngine)
        func go(_ ids: Int...) throws { for id in ids { try Data().write(to: library.folder.appending(path: "go-\(id)")) } }
        func opened(_ id: Int64) async throws { while model.live?.imageID != id { try await Task.sleep(for: .milliseconds(5)) } }
        func set(_ decision: Decision, _ ids: Int64...) { model.review(ReviewChange(decision: decision), for: ids, named: "Test") }
        set(.reject, 1, 3)
        model.analyze([1, 2, 3, 4, 5])  // two were rejected before
        try await opened(2)
        #expect(model.queue == [4, 5, 1, 3])
        set(.reject, 4)  // while it waits
        #expect(model.queue == [5, 1, 3, 4])
        set(.none, 4)
        #expect(model.queue == [5, 4, 1, 3])
        set(.keep, 5)  // any other decision changes nothing
        set(.reject, 6)
        model.addToQueue([6, 7])
        #expect(model.queue == [5, 4, 7, 1, 3, 6] && model.onlyRejectsLeft == nil)
        model.analyzeNext(3)  // by hand, so it stays there
        set(.reject, 7)
        #expect(model.queue == [3, 5, 4, 1, 6, 7])
        try go(2, 3, 5)
        try await opened(4)
        #expect(model.queue == [1, 6, 7] && model.onlyRejectsLeft == 3)
        model.addToQueue([8])
        #expect(model.queue == [8, 1, 6, 7] && model.onlyRejectsLeft == nil)
        try go(4)
        try await opened(8)
        #expect(model.onlyRejectsLeft == 3)
        model.skipRejects()
        #expect(model.queue.isEmpty && model.onlyRejectsLeft == nil)
        try go(8)
        while model.notice == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(library.text("order.txt") == "2\n3\n5\n4\n8\n" && model.notice?.text == "Analyzed 5 images." && model.stillWaiting.isEmpty)

        // Whoever picks only rejects wants them graded.
        model.notice = nil
        model.analyze([1, 6])
        try await opened(1)
        #expect(model.queue == [6] && model.onlyRejectsLeft == nil)
        try go(1, 6)
        while model.notice == nil { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// Stops after the current image, as the real engine does.
    private static let stoppingEngine = followingEngine.replacingOccurrences(of: "N=0; SEEN", with: "STOP=\"\"; trap 'STOP=1' TERM; N=0; SEEN")
        .replacingOccurrences(of: "while :; do\n", with: "while :; do\n  [ -n \"$STOP\" ] && { echo \"{\\\"event\\\":\\\"cancelled\\\",\\\"done\\\":$N}\"; exit 130; }\n")

    @Test(.timeLimit(.minutes(1))) func aStoppedQueueIsKeptAndContinues() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in for id in 1...6 { try db.addImage(Int64(id)) } }
        try library.writeEngine(Self.stoppingEngine)
        func go(_ ids: Int...) throws { for id in ids { try Data().write(to: library.folder.appending(path: "go-\(id)")) } }
        func until(_ condition: () -> Bool) async throws { while !condition() { try await Task.sleep(for: .milliseconds(5)) } }
        model.analyze([1, 2, 3, 4])
        try await until { model.live?.imageID == 1 }
        model.moveInQueue(4, to: 2)
        #expect(model.stillWaiting.isEmpty && model.quitWarning?.text.contains("stays in the queue") == true)
        await model.finishWrites()

        // The app may end at any moment. The next launch has the whole list, with the image that was being looked at.
        let crashed = library.model()
        await crashed.start()
        #expect(crashed.stillWaiting == [1, 4, 2, 3] && crashed.job == nil)

        model.stopJob()
        try go(1)
        try await until { model.notice != nil }
        #expect(model.stillWaiting == [4, 2, 3] && !model.queueIsOpen && model.notice?.text.contains("3 images stayed in the queue") == true)

        // Another analysis leaves it alone, but it can join.
        model.notice = nil
        model.analyze([5])
        try await until { model.live?.imageID == 5 }
        #expect(model.queue.isEmpty && model.stillWaiting == [4, 2, 3])
        model.stopJob()
        try go(5)
        try await until { model.notice != nil }
        #expect(model.stillWaiting == [4, 2, 3])
        model.notice = nil
        model.analyze([6])
        try await until { model.live?.imageID == 6 }
        model.continueQueue()
        #expect(model.queue == [4, 2, 3] && model.stillWaiting.isEmpty)
        model.removeFromQueue([3])
        model.stopJob()
        try go(6)
        try await until { model.notice != nil }  // by then the last grade is read
        #expect(model.stillWaiting == [4, 2])

        await model.settle()
        let next = library.model()
        await next.start()
        #expect(next.stillWaiting == [4, 2])
        try go(2, 4)
        next.continueQueue()
        try await until { next.notice != nil }
        #expect(next.notice?.text == "Analyzed 2 images." && next.stillWaiting.isEmpty && next.setting("app_queue").isEmpty)
        #expect(library.text("order.txt") == "1\n5\n6\n4\n2\n" && next.item(3)?.isGraded == false)
    }

    @Test(.timeLimit(.minutes(1))) func aKeptQueueRemembersToGradeAgainAndCanBeCleared() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in
            for id in 1...4 { try db.addImage(Int64(id)) }
            for id in 1...3 { try db.addAnalysis(Int64(id), grade: 50, letter: "F", verdict: "fail") }
            try db.run("INSERT INTO settings VALUES ('app_queue', 'again 2 3 99')")
        }
        #expect(model.stillWaiting == [2, 3])  // 99 isn't in the library any more
        try library.writeEngine("echo '{\"event\":\"result\",\"analyzed\":2}'")
        model.continueQueue()
        while model.notice == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(library.text("calls.txt").contains("--force") && library.text("ids-analyze.txt") == "2\n3\n")

        model.setSetting("app_queue", "1 4")
        await model.finishWrites()
        let next = library.model()
        await next.start()
        #expect(next.stillWaiting == [4])  // 1 has its grade
        next.forgetQueue()
        await next.finishWrites()
        let last = library.model()
        await last.start()
        #expect(last.waiting.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aFailedAnalysisKeepsItsQueue() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in for id in 1...3 { try db.addImage(Int64(id)) } }
        try library.writeEngine("echo '{\"event\":\"error\",\"message\":\"Ollama is not running.\"}'; exit 1")
        model.analyze([1, 2, 3])
        while model.alert == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.stillWaiting == [1, 2, 3] && model.job == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aKeptQueueWithICloudImagesContinues() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in
            for id in 1...12 { try db.addImage(Int64(id), path: "/cloud/\(id).png", status: "cloud_only") }
            try db.addImage(13, path: "/cloud/13.png")
        }
        let cloud = FakeCloud(library)
        cloud.local = ["/cloud/13.png"]
        cloud.attach(to: model)
        model.cloudDownload.patience = .milliseconds(300)
        try library.writeEngine(FakeCloud.engine)
        let start = model.cloudDownload.start
        var isOnline = false
        model.cloudDownload.start = { if isOnline || $0 == "/cloud/1.png" { try start($0) } }
        model.cloudDownload.problem = { _ in nil }
        await model.analyzeFromCloud(Array(1...12))
        #expect(model.alert?.text.hasPrefix("iCloud stopped responding") == true && model.stillWaiting == Array(2...12))  // for when it is back
        isOnline = true
        model.alert = nil
        model.notice = nil
        await model.analyzeFromCloud(model.stillWaiting + [13], continuing: false)
        #expect((1...13).allSatisfy { model.item(Int64($0))?.isGraded == true } && model.stillWaiting.isEmpty && model.alert == nil)
        #expect(model.notice?.text == "Analyzed 12 images." && cloud.local == ["/cloud/13.png"])
    }

    @Test(.timeLimit(.minutes(1))) func analysesCanFollowEachOtherAtOnce() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in for id in 1...6 { try db.addImage(Int64(id)) } }
        try library.writeEngine(Self.followingEngine)
        for id in 1...6 { try Data().write(to: library.folder.appending(path: "go-\(id)")) }
        for id in 1...6 {
            model.analyze([Int64(id)])
            while model.job == nil { await Task.yield() }
            while model.job != nil { await Task.yield() }  // the very moment the last one ends
            #expect(!model.queueIsOpen)
        }
        await model.settle()
        while model.item(6)?.isGraded != true { try await Task.sleep(for: .milliseconds(5)) }
        #expect((1...6).allSatisfy { model.item($0)?.isGraded == true })
    }

    @Test(.timeLimit(.minutes(1))) func iCloudQueueTakesEditsWhileItRuns() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in
            for id in 1...30 { try db.addImage(Int64(id), path: "/cloud/\(id).png", status: "cloud_only") }
            try db.addImage(31, path: "/cloud/31.png")
        }
        let cloud = FakeCloud(library)
        cloud.local = ["/cloud/31.png"]
        cloud.attach(to: model)
        try library.writeEngine(FakeCloud.engine)
        let start = model.cloudDownload.start
        var starts: [String] = []
        model.cloudDownload.start = { path in
            starts.append(path)
            try start(path)
            guard path == "/cloud/1.png" else { return }
            model.addToQueue([30, 31])       // one from iCloud and one already here
            model.removeFromQueue([2, 20])   // one that is about to be downloaded and one much later
            model.analyzeNext(29)
            #expect(Array(model.queue.prefix(3)) == [29, 1, 3] && model.job?.total == 29)
        }
        await model.analyzeFromCloud(Array(1...29))
        #expect(cloud.local == ["/cloud/31.png"] && model.borrowed.isEmpty)
        #expect((1...31).filter { model.item(Int64($0))?.isGraded == false } == [2, 20])
        #expect(starts.firstIndex(of: "/cloud/29.png")! < 12 && !starts.contains("/cloud/20.png") && !starts.contains("/cloud/31.png"))
        #expect(model.notice?.text == "Analyzed 29 images from iCloud." && model.queue.isEmpty && !model.queueIsOpen)
        #expect(library.text("calls.txt").components(separatedBy: " analyze ").count == 2)  // one engine for all of them
    }

    @Test(.timeLimit(.minutes(1))) func anImageTakenOutAndPutBackIsDownloadedAgain() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in for id in 1...3 { try db.addImage(Int64(id), path: "/cloud/\(id).png", status: "cloud_only") } }
        let cloud = FakeCloud(library)
        cloud.attach(to: model)
        try library.writeEngine("while [ -e \"$(dirname \"$DB\")/hold\" ]; do sleep 0.02; done\n" + FakeCloud.engine)
        let hold = library.folder.appending(path: "hold")
        try Data().write(to: hold)
        let run = Task { await model.analyzeFromCloud([1, 2, 3]) }
        while cloud.local.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        model.removeFromQueue([2])
        while cloud.local.contains("/cloud/2.png") { try await Task.sleep(for: .milliseconds(5)) }
        model.addToQueue([2])
        while !cloud.local.contains("/cloud/2.png") { try await Task.sleep(for: .milliseconds(5)) }
        try FileManager.default.removeItem(at: hold)
        await run.value
        #expect((1...3).allSatisfy { model.item($0)?.isGraded == true } && cloud.local.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["one fails", "offline", "cannot start"]) func aFailedDownloadDoesNotHoldUpTheRest(_ what: String) async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in for id in 1...12 { try db.addImage(Int64(id), path: "/cloud/\(id).png", status: "cloud_only") } }
        let cloud = FakeCloud(library)
        cloud.attach(to: model)
        model.cloudDownload.patience = what == "offline" ? .milliseconds(300) : .seconds(30)  // a busy Mac can be slower than a broken connection
        try library.writeEngine(FakeCloud.engine)
        let start = model.cloudDownload.start
        model.cloudDownload.start = { path in
            if what == "offline", path != "/cloud/1.png" { return }
            if path == "/cloud/4.png" { if what == "cannot start" { throw CocoaError(.fileReadNoPermission) } else { return } }
            try start(path)
        }
        if what == "one fails" { model.cloudDownload.problem = { $0 == "/cloud/4.png" ? "Not found on the server" : nil } }
        await model.analyzeFromCloud(Array(1...12))
        let graded = (1...12).filter { model.item(Int64($0))?.isGraded == true }
        #expect(graded == (what == "offline" ? [1] : [1, 2, 3, 5, 6, 7, 8, 9, 10, 11, 12]))
        #expect((model.alert?.text.hasPrefix("iCloud stopped responding") == true) == (what == "offline"))
        if what != "offline" { #expect(model.notice?.details.count == 1 && model.notice?.details.first?.hasPrefix("4.png: ") == true) }
        while !model.borrowed.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(cloud.local.isEmpty && model.job == nil)
    }

    /// A pretend iCloud: files named in local.txt are on this Mac, and the engine's `index` notices, as the real one does.
    @MainActor private final class FakeCloud {
        let library: TestLibrary
        var local: Set<String> = [] { didSet { try? Data(local.map { $0 + "\n" }.joined().utf8).write(to: library.folder.appending(path: "local.txt")) } }
        var removed: [String] = [], stamps: [String: String] = [:], refusesRemoval = false
        init(_ library: TestLibrary) { self.library = library }

        func attach(to model: AppModel) {
            model.leftoverPause = .milliseconds(5)
            model.cloudDownload.pause = .milliseconds(2)
            model.cloudDownload.start = { self.local.insert($0) }
            model.cloudDownload.isLocal = { self.local.contains($0) }
            model.cloudDownload.problem = { _ in nil }
            model.cloudDownload.stamp = { self.stamps[$0] ?? "same" }
            model.cloudDownload.removeLocalCopy = {
                if self.refusesRemoval { throw CocoaError(.ubiquitousFileUnavailable) }
                self.local.remove($0)
                self.removed.append($0)
            }
        }

        /// `analyze` takes the first image in the list that is here, and waits while the others are on their way.
        static let engine = #"""
        D="$(dirname "$DB")"
        if [ "$CMD" = index ]; then
          sqlite3 "$DB" "UPDATE images SET status='cloud_only' WHERE path LIKE '/cloud/%'"
          while read -r P; do sqlite3 "$DB" "UPDATE images SET status='present' WHERE path='$P'"; done < "$D/local.txt"
          echo '{"event":"result","added":0}'
        else
          N=0; SEEN=" "
          trap 'echo "{\"event\":\"cancelled\",\"done\":$N}"; exit 130' TERM
          while :; do
            I=""; LEFT=""
            for X in $(cat "$IDS"); do case "$SEEN" in *" $X "*) ;; *)
              LEFT=1; P=$(sqlite3 -cmd ".timeout 5000" "$DB" "SELECT path FROM images WHERE id=$X")
              grep -qxF "$P" "$D/local.txt" && { I=$X; break; };; esac; done
            [ -z "$LEFT" ] && break
            [ -z "$I" ] && { sleep 0.01; continue; }
            SEEN="$SEEN$I "; N=$((N+1))
            echo "{\"event\":\"live\",\"kind\":\"open\",\"image_id\":$I,\"path\":\"$P\",\"model\":\"m\"}"
            sqlite3 -cmd ".timeout 5000" "$DB" "UPDATE images SET status='present' WHERE id=$I; INSERT INTO analyses (image_id, engine_version, grade, letter, verdict, likeness_verdict, summary, analyzed_at) VALUES ($I,'t',90,'A','pass','not_graded','',0)"
            echo "{\"event\":\"progress\",\"done\":$N,\"total\":10,\"image_id\":$I}"
          done
          echo "{\"event\":\"result\",\"analyzed\":$N,\"failed\":0,\"skipped\":0}"
        fi
        """#
    }

    /// The originals are only here for a moment, so their previews have to be saved before they go.
    @Test(.timeLimit(.minutes(1))) func previewsAreSavedBeforeBorrowedImagesGo() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let paths = (1...12).map { library.folder.appending(path: "cloud-\($0).png").path }
        let model = try await ready(library) { db in
            for (n, path) in paths.enumerated() { try db.addImage(Int64(n + 1), path: path, status: "cloud_only") }
        }
        let cloud = FakeCloud(library)
        cloud.attach(to: model)
        let start = model.cloudDownload.start, remove = model.cloudDownload.removeLocalCopy
        model.cloudDownload.start = { try Synthetic.write(URL(fileURLWithPath: $0), width: 1500, height: 600); try start($0) }
        model.cloudDownload.removeLocalCopy = { try FileManager.default.removeItem(atPath: $0); try remove($0) }
        try library.writeEngine(FakeCloud.engine.replacingOccurrences(of: "/cloud/%", with: "%/cloud-%"))
        await model.analyzeFromCloud(Array(1...12))
        #expect(cloud.removed.count == 12 && !paths.contains(where: FileManager.default.fileExists(atPath:)))
        #expect(await model.previews.status.count == 12)
    }

    @Test(.timeLimit(.minutes(1))) func iCloudImagesAreBorrowedGradedAndReturned() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in
            for id in 1...25 { try db.addImage(Int64(id), path: "/cloud/\(id).png", status: "cloud_only") }
            try db.addImage(26, path: "/cloud/26.png")  // already on this Mac, by the user's choice
            try db.addAnalysis(25, grade: 90, letter: "A", verdict: "pass")
        }
        let cloud = FakeCloud(library)
        cloud.local = ["/cloud/26.png"]
        cloud.attach(to: model)
        try library.writeEngine(FakeCloud.engine)
        model.analyze([1, 2])
        #expect(model.cloudAnalysisRequest == [1, 2])  // asks first
        #expect(cloud.local == ["/cloud/26.png"])

        let start = model.cloudDownload.start
        var ahead = 0
        model.cloudDownload.start = { path in
            try start(path)
            ahead = max(ahead, model.queue.count { cloud.local.contains("/cloud/\($0).png") })
        }
        await model.analyzeFromCloud(Array(1...26))
        #expect(ahead > 2 && ahead <= AppModel.cloudAhead)
        #expect(cloud.local == ["/cloud/26.png"])
        #expect(cloud.removed.count == 24 && !cloud.removed.contains("/cloud/25.png"))  // graded ones aren't fetched again
        #expect((1...24).allSatisfy { model.item($0)?.isGraded == true && model.item($0)?.status == .cloudOnly })
        #expect(model.item(26)?.status == .present && model.item(26)?.isGraded == false)
        #expect(model.notice?.text == "Analyzed 24 images from iCloud.")
        #expect(model.job == nil && model.borrowed.isEmpty && model.alert == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aFailedAnalysisStillRemovesTheCopies() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in for id in 1...15 { try db.addImage(Int64(id), path: "/cloud/\(id).png", status: "cloud_only") } }
        let cloud = FakeCloud(library)
        cloud.attach(to: model)
        try library.writeEngine(#"if [ "$CMD" = analyze ]; then echo '{"event":"error","message":"Ollama isn’t running."}'; exit 1; fi"# + "\n" + FakeCloud.engine)
        await model.analyzeFromCloud(Array(1...15))
        #expect(cloud.local.isEmpty && cloud.removed.count <= AppModel.cloudAhead)
        #expect(model.alert?.text == "Ollama isn’t running." && model.alert?.offersHealthCheck == true)
        #expect(model.job == nil)
    }

    @Test(.timeLimit(.minutes(1))) func editedCopiesStayAndLeftoversAreRemovedNextTime() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in for id in 1...3 { try db.addImage(Int64(id), path: "/cloud/\(id).png", status: "cloud_only") } }
        let cloud = FakeCloud(library)
        cloud.attach(to: model)
        try library.writeEngine(FakeCloud.engine)
        let start = model.cloudDownload.start
        model.cloudDownload.start = { try start($0); if $0 == "/cloud/1.png" { cloud.stamps[$0] = "edited" } }
        cloud.refusesRemoval = true
        await model.analyzeFromCloud([1, 2, 3])
        #expect(Set(model.borrowed.keys) == ["/cloud/2.png", "/cloud/3.png"])  // the edited file is no longer the app's to remove
        #expect(model.notice?.isProblem == true)

        cloud.refusesRemoval = false
        while !model.borrowed.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(cloud.local == ["/cloud/1.png"])
    }

    @Test(.timeLimit(.minutes(1))) func stoppingRemovesWhatWasDownloaded() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in for id in 1...15 { try db.addImage(Int64(id), path: "/cloud/\(id).png", status: "cloud_only") } }
        let cloud = FakeCloud(library)
        cloud.attach(to: model)
        try library.writeEngine(FakeCloud.engine)
        let start = model.cloudDownload.start
        model.cloudDownload.start = { try start($0); if $0 == "/cloud/5.png" { model.stopJob() } }
        await model.analyzeFromCloud(Array(1...15))
        while !model.borrowed.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(cloud.local.isEmpty && model.job == nil)
        #expect(model.notice?.text.contains("from iCloud. Stopped.") == true && model.notice?.text.hasSuffix("\(model.stillWaiting.count) images stayed in the queue.") == true && (1...15).contains { model.item($0)?.isGraded == false })
    }

    @Test func nextToAnalyzeSkipsGradedAndCloudImages() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in
            for id in 1...5 { try db.addImage(Int64(id), status: id == 2 ? "cloud_only" : "present") }
            try db.addAnalysis(1, grade: 90, letter: "A", verdict: "pass")
        }
        #expect(model.notAnalyzedCount == 3)
        #expect(model.nextToAnalyze(2) == [3, 4])
        #expect(AppModel.analysisTime(5) == "about a minute")
        #expect(AppModel.analysisTime(50) == "about 12 minutes" && AppModel.analysisTime(50, checksScene: true) == "about 20 minutes")
        #expect(AppModel.analysisTime(1800) == "about 7 hours")
    }

    @Test func onlyRejectsGoToTheTrash() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in
            for id in 1...3 { try db.addImage(Int64(id)) }
            try db.addImage(4, status: "cloud_only")
            try db.addImage(5, status: "missing")
            try db.execute("INSERT INTO reviews (image_id, decision, reviewed_at) VALUES (1, 'reject', 0), (2, 'keep', 0), (4, 'reject', 0), (5, 'reject', 0)")
        }
        #expect(Set(model.trashable) == [1, 4])
        try library.writeEngine(#"echo '{"event":"result","batch_id":9,"trashed":1,"failed":0}'"#)
        await model.trash([1, 2, 3, 4, 5])
        #expect(library.text("ids-trash.txt") == "1\n4\n")
        #expect(model.notice?.undoBatch == 9)
        await model.trash([2])
        #expect(library.text("calls.txt").split(separator: "\n").count == 1)  // nothing to do, so nothing ran
        await model.undoFiles(batch: 9)
        #expect(library.text("calls.txt").contains("undo --batch 9"))
        #expect(model.notice?.undoBatch == nil)
    }

    @Test func iCloudImagesCanBeOrganized() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in
            try db.addImage(1)
            try db.addImage(2, status: "cloud_only")
            try db.addImage(3, status: "missing")
        }
        #expect(model.movable([1, 2, 3]) == [1, 2])
        #expect(model.arriving([1, 2], in: "/Users/a/Pictures").map(\.id) == [2])
        #expect(model.arriving([1, 2], in: "/Users/a/Library/Mobile Documents/com~apple~CloudDocs").isEmpty)
    }

    @Test func planIsReadBackAndErrorsAreShown() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { try $0.addImage(1) }
        try library.writeEngine(#"""
        if [ "$CMD" = plan ]; then
          echo '{"version":1,"template":"{subject}","dest":"/out","moves":[{"image_id":1,"src":"/a/1.png","dst":"/out/x/1.png","renamed":false}]}' > "$OUT"
          echo '{"event":"result","moves":1,"unchanged":0,"conflicts":0}'
        else echo '{"event":"error","message":"The folder is locked."}'; exit 1; fi
        """#)
        let plan = try await model.makePlan(template: "{subject}", destination: "/out", ids: [1]).get()
        #expect(plan.moves.count == 1 && plan.copies.isEmpty && !plan.isEmpty)
        #expect(!library.text("calls.txt").contains("--dedupe"))
        #expect(!library.text("calls.txt").contains("apply"))  // a preview never moves anything
        await model.applyPlan()
        #expect(model.alert?.text == "The folder is locked.")
        #expect(model.job == nil)
    }

    @Test func healthAndModels() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { _ in }
        try library.writeEngine(#"""
        case "$CMD" in
          doctor) echo '{"event":"result","ok":false,"checks":[{"name":"Ollama","ok":false,"detail":"Not running","fix":"Open Ollama."}]}';;
          models) echo '{"event":"result","models":[{"name":"a:1","size_bytes":5,"vision":true},{"name":"b","vision":false}]}';;
        esac
        """#)
        await model.checkHealth()
        #expect(model.health == [HealthCheck(name: "Ollama", ok: false, detail: "Not running", fix: "Open Ollama.")])
        #expect(try await model.visionModels().get().map(\.name) == ["a:1"])
        #expect(model.setting("pass_at") == "80")
        model.setSetting("pass_at", "70")
        await model.finishWrites()
        await model.reload()
        #expect(model.setting("pass_at") == "70")
    }

    /// Showing an image in the inspector must never write a review.
    @Test func lookingAtAnImageChangesNothing() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { for id in 1...2 { try $0.addImage(Int64(id), subject: "Auto") } }
        let window = OffscreenWindow(size: CGSize(width: 310, height: 900), styleMask: .titled)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: InspectorView().environment(model))
        window.orderFrontRegardless()
        for id in [1, 2, 1] as [Int64] {
            model.click(id, command: false, shift: false)
            try await Task.sleep(for: .milliseconds(200))
        }
        window.close()
        await model.finishWrites()
        #expect(model.items.allSatisfy { $0.review == Review() })
        #expect(model.undoTitle == nil)
    }

    private func calls(_ library: TestLibrary, _ command: String) -> Int {
        library.text("calls.txt").split(separator: "\n").count { $0.contains(" \(command)") }
    }

    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<250 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(condition(), "\(what)")
    }

    @Test func editsRefreshSidecarsOnceAndSilently() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { for id in 1...3 { try $0.addImage(Int64(id)) } }
        model.backgroundDelay = .milliseconds(150)
        try library.writeEngine(#"echo '{"event":"result","written":1}'"#)
        model.review(ReviewChange(decision: .keep), for: [1], named: "Keep")
        model.review(ReviewChange(rating: 3), for: [3], named: "Rating")
        model.review(ReviewChange(rating: 4), for: [1], named: "Rating")
        #expect(model.job == nil)
        try await wait("sidecars run") { !library.text("ids-sidecars.txt").isEmpty }
        try await Task.sleep(for: .milliseconds(400))
        #expect(calls(library, "sidecars") == 1)
        #expect(library.text("ids-sidecars.txt") == "1\n3\n")
        #expect(model.job == nil && model.notice == nil && model.alert == nil)

        model.setSetting("sidecar_location", "off")
        model.review(ReviewChange(decision: .reject), for: [2], named: "Reject")
        try await Task.sleep(for: .milliseconds(500))
        #expect(calls(library, "sidecars") == 1)
    }

    @Test func sidecarsWaitForARunningJobAndFlushOnQuit() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { for id in 1...2 { try $0.addImage(Int64(id)) } }
        model.backgroundDelay = .milliseconds(30)
        let release = library.folder.appending(path: "release")
        try library.writeEngine(#"""
        if [ "$CMD" = index ]; then while [ ! -f "\#(release.path)" ]; do sleep 0.02; done; fi
        [ "$CMD" = sidecars ] && sleep 0.4
        echo '{"event":"result"}'
        """#)
        async let job: Void = model.index(["/x"])
        try await wait("job starts") { calls(library, "index") == 1 }
        model.review(ReviewChange(decision: .keep), for: [1], named: "Keep")
        try await Task.sleep(for: .milliseconds(200))
        #expect(calls(library, "sidecars") == 0)
        try Data().write(to: release)
        await job
        try await wait("sidecars run after the job") { calls(library, "sidecars") == 1 }
        #expect(model.alert == nil)

        // Changed while the first one is still being written, and then quit at once.
        model.backgroundDelay = .seconds(60)
        model.review(ReviewChange(decision: .keep), for: [2], named: "Keep")
        #expect(model.backgroundTask != nil)
        model.quitPatience = .seconds(30)  // a busy Mac starts programs slowly
        await model.prepareToQuit()
        #expect(library.text("ids-sidecars.txt") == "2\n")
    }

    @Test func newLevelsRegradeOnce() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { try $0.addImage(1); try $0.addAnalysis(1, grade: 60, letter: "C", verdict: "review") }
        model.backgroundDelay = .milliseconds(100)
        try library.writeEngine(#"""
        [ "$CMD" = regrade ] && /usr/bin/sqlite3 "$DB" "UPDATE analyses SET verdict = 'pass'" >&2
        echo '{"event":"result","regraded":1}'
        """#)
        model.setSetting("pass_at", "40")  // not usable yet: “fail below” is still 55
        try await Task.sleep(for: .milliseconds(300))
        #expect(calls(library, "regrade") == 0)
        model.setSetting("fail_below", "30")
        model.setSetting("fail_below", "20")
        try await wait("regrade shows") { model.item(1)?.verdict == .pass }
        try await wait("changed image gets a new sidecar") { library.text("ids-sidecars.txt") == "1\n" }
        #expect(calls(library, "regrade") == 1)
        #expect(model.job == nil)
    }

    @Test func analysisThatCannotStartOffersTheHealthCheck() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { try $0.addImage(1) }
        try library.writeEngine(#"""
        echo '{"event":"start","command":"analyze","total":1}'
        [ -f "\#(library.folder.path)/late" ] && echo '{"event":"progress","done":1,"total":1}'
        echo '{"event":"error","message":"The face comparison models are not installed."}'; exit 1
        """#)
        model.analyze([1])
        try await wait("alert") { model.alert != nil && model.job == nil }
        #expect(model.alert?.offersHealthCheck == true)
        model.alert = nil
        try Data().write(to: library.folder.appending(path: "late"))
        model.analyze([1])
        try await wait("second alert") { model.alert != nil && model.job == nil }
        #expect(model.alert?.offersHealthCheck == false)
    }

    @Test func foldersCanBeRemoved() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library) { db in
            try db.addImage(1)
            try db.execute("INSERT INTO source_dirs (path) VALUES ('/faces')")
        }
        try library.writeEngine(#"echo '{"event":"result","removed":"x","images":1}'"#)
        model.setPendingSourceDirs(["/new faces"])
        #expect(model.sourceDirs == ["/faces", "/new faces"])
        await model.removeSourceDir("/new faces")
        #expect(library.text("calls.txt").isEmpty && model.sourceDirs == ["/faces"])  // the engine never had it
        await model.removeSourceDir("/faces")
        #expect(library.text("calls.txt").contains("remove-folder /faces --source"))
        await model.removeRoot(try #require(model.roots.first))
        #expect(library.text("calls.txt").contains("remove-folder \(library.folder.path)\n"))
        #expect(model.notice?.text.contains("still on disk") == true)
    }
}
