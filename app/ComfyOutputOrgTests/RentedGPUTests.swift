import Foundation
import Testing
@testable import ComfyOutputOrg

/// The app's part of the rented GPU, with a pretend engine and a pretend Keychain. Nothing here can reach Runpod.
@MainActor
struct RentedGPUTests {
    private static let key = "account-key-for-tests"

    /// Notes what each command got on standard input. `remote run` behaves like the real one: it ends on SIGTERM or when its input closes.
    static let engine = #"""
    D="$(dirname "$DB")"; A=""
    case "$CMD" in
    remote)
      read -r LINE
      ACTION="${ARGS#* remote }"; ACTION="${ACTION%% *}"
      SPEND=1.0; case "$ARGS" in *--spend*) SPEND="${ARGS##*--spend }";; esac
      echo "$LINE" >> "$D/input-$ACTION.txt"
      P=1; case "$ARGS" in *--place*) P="${ARGS##*--place }"; P="${P%% *}";; esac
      POD=abc123; NOTE="$D/rented-pod.json"; [ "$P" = 1 ] || { POD="abc123x$P"; NOTE="$D/rented-pod-$P.json"; }
      case "$ACTION" in
      check) [ -f "$D/no-gpu" ] && { echo '{"event":"error","message":"No GPU from your list can be rented."}'; exit 1; }
             echo '{"event":"result","gpu":"NVIDIA L40","name":"L40","price":0.82,"pods":0}';;
      stop) rm -f "$NOTE"; echo '{"event":"result","deleted":1}';;
      run|resume)
        [ "$ACTION" = resume ] && [ -f "$D/gone" ] && { rm -f "$NOTE"; echo '{"event":"result","ended":"The rented GPU from before had ended by itself.","cost":0.4}'; exit 0; }
        # The app may ask twice, and macOS also signals the commands this script starts. The real engine starts none.
        finish() { trap '' TERM USR1; [ -f "$D/crash-ending" ] && exit 3; echo "$1" > "$D/ended.txt"; rm -f "$NOTE"; echo '{"event":"result","ended":"stopped","cost":0.21}'; exit 0; }
        trap 'finish term' TERM
        echo '{"id":"'"$POD"'","name":"n","state":"ready","gpu":"L40","model":"Qwen/Qwen3.8-27B-FP8","price":0.82,"limit":'"$SPEND"',"created":'"$(date +%s)"'}' > "$NOTE"
        while [ -f "$D/step" ] || [ -f "$D/step-$P" ]; do echo '{"event":"remote","state":"starting","pod":"'"$POD"'","gpu":"L40","price":0.82,"limit":'"$SPEND"',"seconds":200,"step":"'"$(cat "$D/step" 2>/dev/null || echo model)"'"}'; sleep 0.05; done
        echo '{"event":"remote","state":"ready","pod":"'"$POD"'","gpu":"L40","price":0.82,"limit":'"$SPEND"',"cost":0.01,"seconds":60,"left":600,"model":"Qwen/Qwen3.8-27B-FP8"}'
        [ -f "$D/crash" ] && exit 3
        [ -f "$D/limit" ] && { echo '{"event":"result","ended":"The spending limit was reached.","cost":1,"limit":true}'; rm -f "$NOTE"; echo limit > "$D/ended.txt"; exit 0; }
        trap 'finish closed' USR1
        ( cat; kill -USR1 $$ ) > /dev/null 2>&1 <&0 &
        while true; do
          for T in "$D/times-up" "$D/times-up-$P"; do [ -f "$T" ] && { rm -f "$T" "$NOTE"; echo '{"event":"result","ended":"The maximum time was reached.","cost":0.59,"limit":true}'; exit 0; }; done
          for T in "$D/broke" "$D/broke-$P"; do [ -f "$T" ] && { rm -f "$T" "$NOTE"; echo '{"event":"result","ended":"The rented GPU ended by itself.","cost":0.1,"limit":false}'; exit 0; }; done
          sleep 0.05
        done;;
      esac;;
    analyze)
      LINE=""; case "$ARGS" in *--remote*) read -r LINE; cp "${ARGS##*--remote }" "$D/agreed.txt";; esac
      echo "$LINE" >> "$D/input-analyze.txt"
      echo '{"event":"start","total":2}'
      [ -f "$D/live.txt" ] && cat "$D/live.txt"
      while [ -f "$D/hold" ]; do sleep 0.05; done
      echo '{"event":"result","analyzed":2,"failed":0,"skipped":0}';;
    *) echo '{"event":"result"}';;
    esac
    """#

    private func prepared(_ settings: [String: String] = ["remote_enabled": "1", "remote_min_images": "2", "remote_keep_minutes": "0"], key: String? = Self.key) async throws -> (TestLibrary, AppModel) {
        let library = try TestLibrary()
        try library.create { db in
            for id in 1...4 { try db.addImage(Int64(id)) }
            for (k, v) in settings { try db.run("INSERT INTO settings VALUES (?, ?)", [.text(k), .text(v)]) }
        }
        try library.writeEngine(Self.engine)
        let model = library.model(keys: MemoryKeyStore(key))
        await model.start()
        await model.settle()
        return (library, model)
    }

    private func until(_ what: String = "", _ condition: () -> Bool) async throws {
        for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), "Timed out \(what)")
    }

    private func touch(_ library: TestLibrary, _ name: String) throws { try Data().write(to: library.folder.appending(path: name)) }
    private func has(_ library: TestLibrary, _ name: String) -> Bool { FileManager.default.fileExists(atPath: library.folder.appending(path: name).path) }

    // MARK: Keeping this Mac free

    private static let free = ["remote_enabled": "1", "remote_whole": "1", "remote_only": "1", "remote_min_images": "20", "remote_keep_minutes": "0"]

    /// Images 3 and 4 have grades that miss a check.
    private func addProvisional(_ library: TestLibrary, _ model: AppModel) async throws {
        let db = try SQLiteConnection(path: library.database.path, create: false)
        for id in [3, 4] as [Int64] { try db.addAnalysis(id, grade: 60, letter: "D", verdict: "review") }
        try db.execute("INSERT INTO postponed VALUES (3, 'hand'), (4, 'hand prompt')")
        await model.reload()
    }

    @Test func aFreeMacStartsNothingWithoutAGPU() async throws {
        let (library, model) = try await prepared(Self.free)
        defer { library.remove() }
        #expect(model.rented.keepsMacFree)
        model.analyze([1])  // even one image would use this Mac
        try await until("asking") { model.rented.question != nil }
        model.rented.question = nil
        try touch(library, "no-gpu")
        model.analyze([1, 2])
        try await until("alert") { model.alert != nil }
        #expect(model.alert?.text.contains("Nothing was started") == true && model.job == nil && !model.rented.isBusy)
        #expect(!library.text("calls.txt").contains(" analyze "))
        model.setSetting("remote_whole", "0")
        #expect(!model.rented.keepsMacFree && model.rented.whyNotFree != nil)
    }

    @Test(.timeLimit(.minutes(1))) func theQueueWaitsUntilThisMacMayGoOn() async throws {
        let (library, model) = try await prepared(Self.free)
        defer { library.remove() }
        try await addProvisional(library, model)
        try touch(library, "hold")
        model.analyze([1, 2])
        try await until("asking") { model.rented.question != nil }
        model.rented.answer(try #require(model.rented.question), useGPU: true)
        try await until("ready") { model.rented.readyCount == 1 && model.job != nil && library.text("calls.txt").contains(" analyze ") }
        #expect(!model.rented.isHolding && model.rented.whyNotFree == nil)
        #expect(model.canBeNext == model.queue)
        try touch(library, "times-up")
        try await until("time up") { model.rented.isTimeUp }
        #expect(model.rented.isHolding && model.rented.timeLeft() == nil && !model.rented.analyzeArguments.isEmpty)
        let outlook = try #require(model.rented.outlook())
        #expect(GPUTimeBar.text(outlook, model).contains("because this Mac is kept free"))
        #expect(model.queue == [1, 2])
        model.rented.keepMacFree(false)
        #expect(!model.rented.isHolding && model.setting("remote_only") == "0" && model.rented.analyzeArguments.isEmpty)
        #expect(model.queue == [1, 2, 3, 4])  // and what was left out so far
        model.rented.keepMacFree(true)
        #expect(model.rented.isHolding)
        #expect(model.canBeNext == [1, 2] && model.queue.count == 4)  // only these are worth downloading
        model.removeFromQueue([1, 2, 3, 4])
        #expect(!model.rented.isHolding)  // nothing is left to wait
        try FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until("done") { model.job == nil }
    }

    @Test(.timeLimit(.minutes(1))) func anImageThatWaitedIsNextAgain() async throws {
        let (library, model) = try await prepared(Self.free)
        defer { library.remove() }
        func event(_ kind: String) -> String { #"{"event":"live","image_id":2,"path":"/nowhere/2.png","kind":"\#(kind)"}"# + "\n" }
        try Data((event("open") + event("putback")).utf8).write(to: library.folder.appending(path: "live.txt"))
        try touch(library, "hold")
        model.analyze([1, 2])
        try await until("asking") { model.rented.question != nil }
        model.rented.answer(try #require(model.rented.question), useGPU: true)
        try await until("back") { model.queue == [2, 1] }
        #expect(model.rented.agreed == [1, 2])
        try FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until("done") { model.job == nil }
    }

    @Test(.timeLimit(.minutes(1))) func missingChecksAreDoneOnThisMac() async throws {
        let (library, model) = try await prepared(Self.free)
        defer { library.remove() }
        try await addProvisional(library, model)
        #expect(model.provisional.sorted() == [3, 4] && model.item(3)?.spokenDescription.contains("provisional") == true)
        model.finishProvisional([1, 3, 4])
        try await until("done") { model.notice != nil && model.job == nil }
        let call = try #require(library.text("calls.txt").split(separator: "\n").first { $0.contains(" analyze ") })
        #expect(!call.contains("--remote") && !call.contains("--force") && model.rented.question == nil)
    }

    @Test func offByDefaultChangesNothing() async throws {
        let (library, model) = try await prepared(["remote_min_images": "1"])
        defer { library.remove() }
        #expect(!model.rented.isOn && model.setting("remote_faces") == "0")
        model.analyze([1, 2, 3])
        try await until { model.notice != nil && model.job == nil }
        #expect(model.rented.question == nil && model.rented.status == nil)
        #expect(!library.text("calls.txt").contains("remote"))
    }

    @Test(arguments: ["few", "quick", "no key"]) func doesNotAskWhenItCannotHelp(_ why: String) async throws {
        let (library, model) = try await prepared(key: why == "no key" ? nil : Self.key)
        defer { library.remove() }
        if why == "quick" { model.quickAnalysis = true }
        model.analyze(why == "few" ? [1] : [1, 2, 3])
        try await until { model.notice != nil && model.job == nil }
        #expect(!library.text("calls.txt").contains("remote"))
        let reason = try #require(model.rented.explanation)
        #expect(reason.contains(why == "few" ? "only rented for 2 or more" : why == "quick" ? "Quick" : "no Runpod key"))
    }

    @Test(.timeLimit(.minutes(1))) func followsEveryStepOfTheStart() async throws {
        let (library, model) = try await prepared()
        defer { library.remove() }
        try touch(library, "hold")
        let step = library.folder.appending(path: "step")
        try Data("software".utf8).write(to: step, options: .atomic)
        model.analyze([1, 2])
        try await until("asking") { model.rented.question != nil }
        model.rented.answer(try #require(model.rented.question), useGPU: true)
        try await until("step 1") { model.rented.status?.pod != nil && model.rented.status?.step == .software }
        for next in [RentedGPU.Status.Step.model, .loading] {
            try Data(next.rawValue.utf8).write(to: step, options: .atomic)
            try await until(next.rawValue) { model.rented.status?.step == next }
            #expect(model.rented.status?.state == .starting)
        }
        #expect(model.rented.status?.step.number == "Step 3 of 3")
        try FileManager.default.removeItem(at: step)
        try await until("ready") { model.rented.status?.state == .ready }
        try FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until("deleted") { model.rented.status == nil }
    }

    @Test(.timeLimit(.minutes(1))) func asksThenRentsAndDeletesAtTheEnd() async throws {
        let (library, model) = try await prepared()
        defer { library.remove() }
        try touch(library, "hold")
        model.analyze([1, 2, 3])
        try await until("asking") { model.rented.question != nil }
        #expect(model.job == nil && !library.text("calls.txt").contains(" analyze "))  // nothing starts before the answer
        let question = try #require(model.rented.question)
        let text = RentedGPUQuestion.text(question, model)
        #expect(text.contains("3 images") && text.contains("L40") && text.contains("$0.82") && text.contains("$1.00") && !text.contains("faces"))
        #expect(text.contains("Each hand is sent twice") && text.contains("at most 10 close-ups per image, 30 in total") && text.contains("$0.02 to $0.03"))

        model.rented.answer(question, useGPU: true)
        try await until("ready") { model.rented.status?.state == .ready && model.job != nil && library.text("input-analyze.txt") != "" }
        model.addToQueue([4])  // joins later, so it may not send anything
        #expect(model.rented.status?.gpu == "L40" && (model.rented.status?.cost(at: .now) ?? 0) > 0.01)
        #expect(library.text("agreed.txt").split(separator: "\n") == ["1", "2", "3"])
        try FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until("deleted") { model.rented.status == nil && model.notice?.text.contains("cost about $0.21") == true }
        #expect(library.text("ended.txt") == "term\n" && !has(library, "rented-pod.json"))
    }

    @Test(.timeLimit(.minutes(1))) func keysTravelOnlyThroughThePipe() async throws {
        let (library, model) = try await prepared()
        defer { library.remove() }
        try touch(library, "hold")
        model.analyze([1, 2])
        try await until { model.rented.question != nil }
        model.rented.answer(try #require(model.rented.question), useGPU: true)
        try await until("ready") { model.rented.status?.state == .ready }  // stopped before that, it would leave no note
        try FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until { model.rented.status == nil && library.text("ended.txt") != "" && model.job == nil }
        struct Keys: Decodable { let api_key: String?, pod_key: String? }
        func keys(_ name: String) throws -> Keys { try JSONDecoder().decode(Keys.self, from: Data(library.text("input-\(name).txt").utf8)) }
        let run = try keys("run"), analysis = try keys("analyze")
        let podKey = try #require(run.pod_key)
        #expect(run.api_key == Self.key && podKey.count == 64)
        #expect(analysis.api_key == nil && analysis.pod_key?.split(separator: " ").first.map(String.init) == podKey)  // the analysis never gets the Runpod key
        #expect(!library.text("calls.txt").contains(podKey) && !library.text("calls.txt").contains(Self.key))
        let stored = try Data(contentsOf: library.database) + ((try? Data(contentsOf: URL(fileURLWithPath: library.database.path + "-wal"))) ?? Data())
        #expect(stored.range(of: Data(podKey.utf8)) == nil && stored.range(of: Data(Self.key.utf8)) == nil)
    }

    @Test func answeringThisMacOnlySendsNothing() async throws {
        let (library, model) = try await prepared()
        defer { library.remove() }
        model.analyze([1, 2])
        try await until { model.rented.question != nil }
        model.rented.answer(try #require(model.rented.question), useGPU: false)
        try await until { model.notice != nil && model.job == nil }
        #expect(!library.text("calls.txt").contains("remote run") && !library.text("calls.txt").contains("--remote"))
    }

    @Test func noGPUMeansThisMacWithAMessage() async throws {
        let (library, model) = try await prepared()
        defer { library.remove() }
        try touch(library, "no-gpu")
        model.analyze([1, 2])
        try await until { model.notice != nil && model.job == nil }
        #expect(model.alert?.text.contains("on this Mac instead") == true && model.rented.question == nil && !library.text("calls.txt").contains("--remote"))
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["pod button", "stop", "quit"]) func everyWayOutDeletesThePod(_ way: String) async throws {
        let (library, model) = try await prepared()
        defer { library.remove() }
        try touch(library, "hold")
        model.analyze([1, 2])
        try await until { model.rented.question != nil }
        model.rented.answer(try #require(model.rented.question), useGPU: true)
        try await until { model.rented.status?.state == .ready && model.job != nil }
        switch way {
        case "pod button": model.rented.stop()
        case "stop": model.stopJob()
        default: await model.prepareToQuit()
        }
        try await until("deleting") { model.rented.status == nil }
        #expect(library.text("ended.txt") == "term\n" && !has(library, "rented-pod.json"))
        if way == "pod button" { #expect(model.job != nil && model.job?.isStopping == false) }  // the analysis goes on here
        try? FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until { model.job == nil }
    }

    @Test func aLimitEndsTheRentalAndSaysSo() async throws {
        let (library, model) = try await prepared()
        defer { library.remove() }
        try touch(library, "limit")
        try touch(library, "hold")  // the limit is reached while images are still being analyzed
        model.analyze([1, 2])
        try await until { model.rented.question != nil }
        model.rented.answer(try #require(model.rented.question), useGPU: true)
        try await until("for the limit") { has(library, "ended.txt") && model.rented.status == nil }
        #expect(model.job != nil)
        try FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until { model.notice?.text.contains("spending limit") == true }
        #expect(model.rented.status == nil && model.rented.analyzeArguments.isEmpty)
    }

    @Test func aBrokenEngineDoesNotLeaveThePodBehind() async throws {
        let (library, model) = try await prepared()
        defer { library.remove() }
        try touch(library, "crash")
        try touch(library, "hold")  // it breaks while images are still being analyzed
        model.analyze([1, 2])
        try await until { model.rented.question != nil }
        model.rented.answer(try #require(model.rented.question), useGPU: true)
        try await until { model.alert != nil && model.rented.status == nil }
        #expect(!has(library, "rented-pod.json") && library.text("calls.txt").contains("remote stop"))
        #expect(model.job != nil && model.rented.explanation?.contains("had a problem") == true)
        try FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until { model.job == nil }
    }

    @Test func anEngineThatBreaksWhileStoppingDoesNotLeaveThePodBehind() async throws {
        let (library, model) = try await prepared()
        defer { library.remove() }
        try touch(library, "crash-ending")
        try touch(library, "hold")
        model.analyze([1, 2])
        try await until { model.rented.question != nil }
        model.rented.answer(try #require(model.rented.question), useGPU: true)
        try await until { model.rented.status?.state == .ready && model.job != nil }
        #expect(has(library, "rented-pod.json"))
        try FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until { model.rented.status == nil && model.job == nil }
        #expect(!has(library, "rented-pod.json") && library.text("calls.txt").contains("remote stop"))
    }

    @Test func theLiveViewSaysWhatWasSent() async throws {
        let (library, model) = try await prepared()
        defer { library.remove() }
        func event(_ rest: String) -> String { #"{"event":"live","image_id":1,"path":"/nowhere/1.png",\#(rest)}"# + "\n" }
        try Data((event(#""kind":"open","model":"m""#) + event(#""kind":"plan","faces":[],"hands":[],"crops":[{"part":"hand","box":[0,0,1,1]},{"part":"face","box":[0,0,1,1]}]"#)
            + event(#""kind":"look","step":2"#) + event(#""kind":"checked","part":"hand","view":"wide","on":"runpod","sent":true,"seconds":3.2"#)
            + event(#""kind":"checked","part":"hand","view":"closer","on":"mac","sent":true"#)
            + event(#""kind":"look","step":3"#) + event(#""kind":"checked","part":"face","view":"wide","on":"mac","sent":false,"why":"faces""#)).utf8)
            .write(to: library.folder.appending(path: "live.txt"))
        try touch(library, "hold")
        model.analyze([1, 2])
        try await until { model.rented.question != nil }
        model.rented.answer(try #require(model.rented.question), useGPU: true)
        try await until { model.rented.status?.pod == "abc123" && model.rented.tally.here == 2 }
        #expect(model.rented.agreed == [1, 2])
        #expect(RentedGPUPanel.counts(model.rented.tally) == "Sent: 2 views of hands. Answered: 1. Checked on this Mac: 2.")
        #expect(model.live?.steps[2].lines == [.place("Sent to the rented GPU (first view), answered in 3.2 seconds", wasSent: true),
                                               .place("Sent to the rented GPU (closer view), but checked on this Mac", wasSent: true)])
        #expect(model.live?.steps[3].lines == [.place("Not sent, because it shows a face", wasSent: false)])
        try FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until { model.rented.status == nil && model.job == nil }
        #expect(model.rented.tally.sentCount == 2 && model.rented.explanation == "The pod is deleted. It cost about $0.21.")

        model.analyze([3])  // the next run is too small, and starts counting again
        try await until { model.job == nil && model.rented.explanation?.contains("This run has 1 image.") == true }
    }

    // MARK: A pod that waits for the next run

    private static let keeping = ["remote_enabled": "1", "remote_min_images": "2", "remote_keep_minutes": "10"]

    private func kept(_ podKeys: MemoryKeyStore) async throws -> (TestLibrary, AppModel) {
        let (library, _) = try await prepared(Self.keeping)
        let model = library.model(keys: MemoryKeyStore(Self.key), podKeys: podKeys)
        await model.start()
        return (library, model)
    }

    private func rent(_ model: AppModel, for ids: [Int64]) async throws {
        model.analyze(ids, again: true)
        try await until("asking") { model.rented.question != nil }
        model.rented.answer(try #require(model.rented.question), useGPU: true)
    }

    private func count(_ what: String, in library: TestLibrary) -> Int { library.text("calls.txt").components(separatedBy: what).count - 1 }

    @Test(.timeLimit(.minutes(1))) func aKeptPodTakesTheNextRunOfAnySize() async throws {
        let podKeys = MemoryKeyStore()
        let (library, model) = try await kept(podKeys)
        defer { library.remove() }
        try await rent(model, for: [1, 2])
        try await until("waiting") { model.notice?.text.contains("waits up to 10 minutes for the next run") == true && model.rented.isWaiting }
        #expect(podKeys.hasKey && has(library, "rented-pod.json") && !has(library, "ended.txt") && !model.rented.isBusy)
        #expect(model.rented.agreed.isEmpty && (model.rented.status?.unusedUntil ?? .distantPast) > .now)

        model.analyze([3])  // too small to rent one for
        try await until("asking again") { model.rented.question != nil }
        let question = try #require(model.rented.question)
        #expect(question.isRunning && RentedGPUQuestion.text(question, model).contains("already rented") && model.rented.isBusy)
        model.rented.answer(question, useGPU: true)
        try await until("second run") { library.text("agreed.txt") == "3" || library.text("agreed.txt") == "3\n" }
        try await until("waiting again") { model.job == nil && model.rented.isWaiting }
        #expect(count("remote run", in: library) == 1 && count("remote check", in: library) == 1)

        model.rented.stop()
        try await until("deleted") { model.rented.status == nil }
        #expect(library.text("ended.txt") == "term\n" && !has(library, "rented-pod.json") && !podKeys.hasKey)
        #expect(model.notice?.text == "The pod is deleted. It cost about $0.21.")
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["stop", "quit"]) func aKeptPodSurvives(_ way: String) async throws {
        let podKeys = MemoryKeyStore()
        let (library, model) = try await kept(podKeys)
        defer { library.remove() }
        try touch(library, "hold")
        try await rent(model, for: [1, 2])
        try await until("ready") { model.rented.status?.state == .ready && model.job != nil && library.text("input-analyze.txt") != "" }
        #expect(model.quitWarning?.leavesPodOn == true && model.quitWarning?.text.contains("waits up to 10 minutes") == true)
        if way == "stop" { model.stopJob() } else { await model.prepareToQuit() }
        try FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until("the job") { model.job == nil }
        #expect(model.rented.status?.state == .ready && has(library, "rented-pod.json") && !has(library, "ended.txt") && podKeys.hasKey)

        // The next launch finds it, and uses it without renting or looking up a price.
        let next = library.model(keys: MemoryKeyStore(Self.key), podKeys: podKeys)
        await next.start()
        try await until("picked up") { next.rented.isWaiting && next.rented.status?.unusedUntil != nil }
        #expect(next.rented.isKept && next.rented.status?.pod == "abc123" && next.alert == nil)
        struct Keys: Decodable { let api_key: String, pod_key: String }
        let given = try JSONDecoder().decode(Keys.self, from: Data(library.text("input-resume.txt").utf8))
        #expect(given.api_key == Self.key && given.pod_key == podKeys.read() && !library.text("calls.txt").contains(given.pod_key))
        try await rent(next, for: [4])
        try await until("the run") { next.job == nil && next.notice?.text.contains("waits up to") == true }
        #expect(library.text("input-analyze.txt").contains(given.pod_key) && count("remote run", in: library) == 1)
        for one in [next, model] {
            one.rented.stop()
            try await until("deleted") { one.rented.status == nil }
        }
        #expect(!has(library, "rented-pod.json") && !podKeys.hasKey)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func stoppingAsksWhatHappensToThePod(_ keeps: Bool) async throws {
        // Whatever the setting says, the answer counts.
        let (library, model) = try await prepared(["remote_enabled": "1", "remote_min_images": "2", "remote_keep_minutes": keeps ? "0" : "10"])
        defer { library.remove() }
        try touch(library, "hold")
        try await rent(model, for: [1, 2])
        try await until("ready") { model.rented.status?.state == .ready && model.job != nil && library.text("input-analyze.txt") != "" }
        model.requestStop()
        #expect(model.isAskingAboutPod && model.job?.isStopping == false)
        #expect(RentedGPUQuestion.stopText(model).contains(keeps ? "unused for 5 minutes" : "unused for 10 minutes"))
        model.stopJob(keepingPod: keeps)
        try FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until("the job") { model.job == nil }
        if keeps {
            try await until("waiting") { model.rented.isWaiting }
            #expect(!has(library, "ended.txt"))
            model.analyze([3])  // even a small run may use it
            try await until("asking") { model.rented.question != nil }
            #expect(model.rented.question?.isRunning == true)
            model.rented.question = nil
            model.rented.stop()
        }
        try await until("deleted") { model.rented.status == nil }
        #expect(library.text("ended.txt") == "term\n")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func quittingWarnsAboutAWaitingPod(_ deletes: Bool) async throws {
        let (library, model) = try await kept(MemoryKeyStore())
        defer { library.remove() }
        #expect(model.quitWarning == nil)
        try await rent(model, for: [1, 2])
        try await until("waiting") { model.job == nil && model.rented.isWaiting }
        #expect(model.quitWarning?.title == "Leave the rented GPU on?" && model.quitWarning?.leavesPodOn == true)
        await model.prepareToQuit(deletingPod: deletes)
        #expect((model.rented.status == nil) == deletes && has(library, "rented-pod.json") != deletes)
        #expect((model.quitWarning == nil) == deletes)
        model.rented.stop()
        try await until("deleted") { model.rented.status == nil }
    }

    @Test func withoutAPodStopDoesNotAsk() async throws {
        let (library, model) = try await prepared([:])
        defer { library.remove() }
        try touch(library, "hold")
        model.analyze([1, 2])
        try await until { model.job != nil }
        model.requestStop()
        #expect(!model.isAskingAboutPod && model.job?.isStopping == true)
        try FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until { model.job == nil }
    }

    @Test func aKeptPodThatEndedMeanwhileIsReported() async throws {
        let podKeys = MemoryKeyStore("p")
        let (library, _) = try await prepared(Self.keeping)
        defer { library.remove() }
        try Data(#"{"id":"abc123","state":"ready","gpu":"L40"}"#.utf8).write(to: library.folder.appending(path: "rented-pod.json"))
        try touch(library, "gone")
        let next = library.model(keys: MemoryKeyStore(Self.key), podKeys: podKeys)
        await next.start()
        try await until { next.rented.status == nil && next.notice != nil }
        #expect(next.notice?.text.hasPrefix("The rented GPU from before had ended by itself.") == true && next.alert == nil && !podKeys.hasKey)
    }

    @Test func anotherModelNeedsAnotherPod() async throws {
        let (library, model) = try await kept(MemoryKeyStore())
        defer { library.remove() }
        try await rent(model, for: [1, 2])
        try await until("waiting") { model.rented.isWaiting && model.rented.status?.model != nil }
        model.setSetting("remote_model", "some/other")
        model.analyze([3, 4])
        try await until("asking") { model.rented.question != nil }
        #expect(model.rented.question?.isRunning == false && model.rented.status == nil && library.text("ended.txt") == "term\n")
        model.rented.question = nil
    }

    // MARK: Joining an analysis that is running

    /// Like `engine`, but it grades the list image by image as the real one does. Waits for go-ID, and notes who may be sent.
    private static let steps: String = {
        let start = engine.range(of: "analyze)\n")!, end = engine.range(of: "*) echo")!
        return engine.replacingCharacters(in: start.lowerBound..<end.lowerBound, with: #"""
        analyze)
          LIST=""; case "$ARGS" in *--remote*) read -r LINE; echo "$LINE" >> "$D/keys-analyze.txt"; LIST="${ARGS##*--remote }";; esac
          N=0; SEEN=" "; STOP=""; trap 'STOP=1; : > "$D/told"' TERM
          while :; do
            [ -n "$STOP" ] && { echo "{\"event\":\"cancelled\",\"done\":$N}"; exit 130; }
            I=""; for X in $(cat "$IDS"); do case "$SEEN" in *" $X "*) ;; *) I=$X; break;; esac; done
            [ -z "$I" ] && break
            SEEN="$SEEN$I "
            WHERE=mac; [ -n "$LIST" ] && grep -qx "$I" "$LIST" && WHERE=gpu
            echo "$I $WHERE" >> "$D/order.txt"
            echo "{\"event\":\"live\",\"kind\":\"open\",\"image_id\":$I,\"path\":\"/nowhere/$I.png\",\"model\":\"m\"}"
            while [ ! -e "$D/go-$I" ]; do sleep 0.02; done
            N=$((N+1)); LEFT=$(wc -l < "$IDS")
            (trap '' TERM; exec sqlite3 -cmd ".timeout 5000" "$DB" "INSERT OR REPLACE INTO analyses (image_id, engine_version, grade, letter, verdict, likeness_verdict, summary, analyzed_at) VALUES ($I,'t',90,'A','pass','not_graded','',0)")
            echo "{\"event\":\"progress\",\"done\":$N,\"total\":$((LEFT)),\"image_id\":$I}"
          done
          echo "{\"event\":\"result\",\"analyzed\":$N,\"failed\":0,\"skipped\":0}";;

        """#)
    }()

    private func go(_ library: TestLibrary, _ ids: Int...) throws { for id in ids { try touch(library, "go-\(id)") } }

    @Test(.timeLimit(.minutes(1)), arguments: ["0", "10"]) func aRunningAnalysisMovesToARentedGPU(_ keep: String) async throws {
        let (library, model) = try await prepared(["remote_enabled": "1", "remote_min_images": "20", "remote_keep_minutes": keep])
        defer { library.remove() }
        try library.writeEngine(Self.steps)
        model.analyze([1, 2, 3, 4], again: true)  // too few to be asked, so it starts on this Mac
        try await until("the first") { model.live?.imageID == 1 }
        #expect(model.rented.question == nil && model.rented.canJoin && !model.rented.isUsedByRun)
        model.rented.offerToRunning()
        try await until("asking") { model.rented.question != nil }
        let question = try #require(model.rented.question)
        #expect(question.isForRunning && question.images == [2, 3, 4] && !question.isRunning && count("remote run", in: library) == 0)
        model.rented.answer(question, useGPU: true)
        try await until("renting") { model.rented.isUsedByRun && has(library, "told") }  // or the second image could still start here
        try go(library, 1, 2)
        try await until("the third") { model.live?.imageID == 3 && model.rented.status?.state == .ready }
        #expect(library.text("order.txt") == "1 mac\n2 gpu\n3 gpu\n" && library.text("ids-analyze.txt") == "2\n3\n4\n")  // 1 isn't graded again
        #expect(model.job?.done == 2 && model.job?.total ?? 0 >= 4 && model.rented.isUsedByRun && !model.rented.canJoin)
        try go(library, 3, 4)
        try await until("the end") { model.job == nil && !model.rented.isBusy && model.notice != nil }
        #expect(model.notice?.text.hasPrefix("Analyzed 4 images.") == true && count(" analyze ", in: library) == 2 && model.alert == nil)
        #expect(model.stillWaiting.isEmpty && model.setting("app_queue").isEmpty)
        if keep == "0" {
            #expect(model.rented.status == nil && library.text("ended.txt") == "term\n" && model.notice?.text.contains("The rented GPU is deleted") == true)
        } else {
            #expect(model.rented.isWaiting && model.notice?.text.contains("waits up to 10 minutes") == true)
            model.rented.stop()
            try await until("deleted") { model.rented.status == nil }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func addedImagesGoToTheGPUOnlyWithAYes(_ yes: Bool) async throws {
        let (library, model) = try await prepared()
        defer { library.remove() }
        try library.writeEngine(Self.steps)
        try await rent(model, for: [1, 2])
        try await until("the first") { model.live?.imageID == 1 && model.rented.isUsedByRun }
        model.addToQueue([3])
        let question = try #require(model.rented.question)
        #expect(question.isForRunning && question.isRunning && question.images == [3] && model.queue == [2, 3])
        #expect(RentedGPUQuestion.text(question, model).hasPrefix("1 image may send"))
        model.rented.answer(question, useGPU: yes)
        #expect(model.rented.question == nil && model.rented.agreed.contains(3) == yes && model.rented.notAgreed == (yes ? [] : [3]))
        #expect(model.rented.canJoin == !yes)
        try go(library, 1, 2, 3)
        try await until("the end") { model.job == nil && !model.rented.isBusy }
        #expect(library.text("order.txt") == "1 gpu\n2 gpu\n3 \(yes ? "gpu" : "mac")\n" && count(" analyze ", in: library) == 1)
    }

    /// A pod must never start when there is nothing left for it.
    @Test(.timeLimit(.minutes(1))) func aLateYesRentsNothing() async throws {
        let (library, model) = try await prepared(["remote_enabled": "1", "remote_min_images": "20"])
        defer { library.remove() }
        try library.writeEngine(Self.steps)
        model.analyze([1, 2])
        try await until("the first") { model.live?.imageID == 1 }
        model.rented.offerToRunning()
        try await until("asking") { model.rented.question != nil }
        let question = try #require(model.rented.question)
        try go(library, 1, 2)
        try await until("the end") { model.job == nil }
        model.rented.answer(question, useGPU: true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.rented.status == nil && !model.rented.isBusy && count("remote run", in: library) == 0 && !model.rented.canJoin)
    }

    @Test(.timeLimit(.minutes(1))) func stoppingWhileItMovesKeepsTheQueue() async throws {
        let (library, model) = try await prepared(["remote_enabled": "1", "remote_min_images": "20", "remote_keep_minutes": "0"])
        defer { library.remove() }
        try library.writeEngine(Self.steps)
        model.analyze([1, 2, 3])
        try await until("the first") { model.live?.imageID == 1 }
        model.rented.offerToRunning()
        try await until("asking") { model.rented.question != nil }
        model.rented.answer(try #require(model.rented.question), useGPU: true)
        model.stopJob()
        try await until("the signal") { has(library, "told") }
        try go(library, 1)
        try await until("the end") { model.job == nil && !model.rented.isBusy && model.rented.status == nil }
        #expect(model.stillWaiting == [2, 3] && count(" analyze ", in: library) == 1)
    }

    // MARK: A queue that needs longer than the pod may stay

    @Test func enoughTimeForARun() {
        // 642 images at $0.59 an hour. A guess gets more room than something measured.
        #expect(RentedGPU.terms(images: 642, pace: 5, isMeasured: false, price: 0.59) == .init(minutes: 120, spend: 1.2))
        #expect(RentedGPU.terms(images: 642, pace: 9, isMeasured: true, price: 0.59) == .init(minutes: 150, spend: 1.5))
        #expect(RentedGPU.terms(images: 50_000, pace: 9, isMeasured: true, price: 0.59).minutes == 720)  // the engine allows no more
        #expect(RentedGPU.usualPace(withWhole: true, checksScene: true) == 12)  // the first long run needed 12 to 14, not 5
        #expect(RentedGPU.estimate(images: 642, withFaces: true, withWhole: true, price: 0.59, limit: 5).lowerBound > 1.2)
        #expect(RentedGPU.Terms(minutes: 60, spend: 1).text(at: 0.59) == "1 hour (at most $1.00)")
        #expect(RentedGPU.Terms(minutes: 180, spend: 1).seconds(at: 2) == 1800)  // the money ends first
        #expect(["0", "3000", "3600", "5400", "6300", "7200", "36000"].map { RentedGPU.time(Double($0)!) } == ["1 minute", "50 minutes", "1 hour", "1.5 hours", "1.8 hours", "2 hours", "10 hours"])
    }

    @Test func paceComesFromTheLatestImages() {
        var pace = Pace()
        let start = Date(timeIntervalSince1970: 0)
        func at(_ seconds: Double) -> Date { start + seconds }
        pace.open(at: at(0), on: .mac)
        for n in 0..<5 { pace.open(at: at(90 + Double(n) * 24), on: .mac) }  // the first waited for the model
        #expect(pace.seconds(on: .mac, at: at(186)) == 24 && pace.seconds(on: .gpu, at: at(186)) == nil)
        for n in 0..<5 { pace.open(at: at(200 + Double(n) * 6), on: .gpu) }
        #expect(pace.seconds(on: .gpu, at: at(224)) == nil)  // too few so far
        pace.open(at: at(230), on: .gpu)
        #expect(pace.seconds(on: .gpu, at: at(230)) == 6 && pace.seconds(on: .mac, at: at(230)) == 24)
        #expect(pace.seconds(on: .gpu, at: at(806)) == 100)  // nothing moves any more
        for n in 0..<60 { pace.open(at: at(1000 + Double(n) * 3), on: .gpu) }
        #expect(pace.seconds(on: .gpu, at: at(1177)) == 3)
        pace.restart()
        #expect(pace.seconds(on: .gpu, at: at(5000)) == 3)
    }

    private static let tight = ["remote_enabled": "1", "remote_min_images": "2", "remote_keep_minutes": "0", "remote_max_minutes": "10", "remote_whole": "1"]

    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func theQuestionOffersEnoughTime(_ longer: Bool) async throws {
        let (library, model) = try await prepared(Self.tight)
        defer { library.remove() }
        try touch(library, "hold")
        model.analyze([1, 2, 3])
        try await until("asking") { model.rented.question != nil }
        let question = try #require(model.rented.question), enough = try #require(question.enough)
        #expect(enough == .init(minutes: 30, spend: 0.5) && question.terms == .init(minutes: 10, spend: 1))
        let text = RentedGPUQuestion.text(question, model)
        #expect(text.contains("your limits allow 10 minutes") && text.contains("settings stay as they are") && text.contains("more than the amount on the button"))
        model.rented.answer(question, useGPU: true, longer: longer)
        try await until("ready") { model.rented.status?.state == .ready }
        let status = try #require(model.rented.status)
        #expect(library.text("calls.txt").contains("remote run --minutes 30 --spend 0.50") == longer && library.text("calls.txt").contains("--minutes") == longer)
        #expect(status.limit == (longer ? 0.5 : 1) && status.longest == (longer ? 1800 : 600))
        #expect(abs(status.ends.timeIntervalSince(status.since) - (longer ? 1800 : 600)) < 1)
        #expect(model.setting("remote_max_minutes") == "10" && model.setting("remote_spend_limit") == "1.00")
        try FileManager.default.removeItem(at: library.folder.appending(path: "hold"))
        try await until("the end") { model.job == nil && model.rented.status == nil }
    }

    /// An analysis on a pod that has almost no time left, with the first image open.
    private func running(_ settings: [String: String] = Self.tight) async throws -> (TestLibrary, AppModel) {
        let (library, model) = try await prepared(settings)
        try library.writeEngine(Self.steps)
        model.setSetting("app_gpu_pace_whole", "400")  // as measured earlier
        try await rent(model, for: [1, 2, 3, 4])
        try await until("the first") { model.live?.imageID == 1 && model.rented.status?.state == .ready }
        return (library, model)
    }

    @Test(.timeLimit(.minutes(1))) func anotherPodFollowsAfterAYes() async throws {
        let (library, model) = try await running()
        defer { library.remove() }
        guard case .short(let images, let terms) = model.rented.outlook() else { return #expect(Bool(false), "\(String(describing: model.rented.outlook()))") }
        #expect(images == 2 && terms.minutes == 30 && terms.spend == 0.5)  // 9 of its 10 minutes are left, and an image takes 7
        #expect(GPUTimeBar.text(.short(images: images, terms), model).contains("About 2 images won’t be done by then"))
        #expect((model.rented.timeLeft() ?? 0) > 400)
        model.rented.rentAnother(terms)
        #expect(model.rented.outlook() == .planned(terms) && count("remote run", in: library) == 1)
        try touch(library, "times-up")
        try await until("the next pod") { count("remote run", in: library) == 2 && model.rented.status?.state == .ready && model.rented.agreed == [2, 3, 4] }
        #expect(library.text("calls.txt").contains("remote run --minutes 30 --spend 0.50") && model.rented.next == nil && model.alert == nil)
        try go(library, 1, 2)
        try await until("the third") { model.live?.imageID == 3 && library.text("order.txt").contains("3 gpu") }
        try touch(library, "times-up")  // one yes is for one more
        try await until("the end of that") { model.rented.isTimeUp && model.rented.status == nil }
        try go(library, 3, 4)
        try await until("the end") { model.job == nil && !model.rented.isBusy && model.notice != nil }
        #expect(library.text("order.txt") == "1 gpu\n2 gpu\n3 gpu\n4 gpu\n" && count("remote run", in: library) == 2)
        #expect(model.notice?.text.contains("The 2 rented GPUs are deleted. They cost about $1.18 in all.") == true && !model.rented.isTimeUp)
    }

    /// Only a limit leads to another pod, and only while there is something for it to do.
    @Test(.timeLimit(.minutes(1)), arguments: ["broke", "deleted", "stopped", "taken back", "few left", "no GPU"]) func noOtherPodOtherwise(_ why: String) async throws {
        let (library, model) = try await running()
        defer { library.remove() }
        model.rented.rentAnother(.init(minutes: 30, spend: 0.5))
        switch why {
        case "broke": try touch(library, "broke")
        case "deleted": model.rented.stop()
        case "stopped": model.stopJob()
        default:
            if why == "taken back" { model.rented.dontRentAnother() }
            if why == "few left" { model.removeFromQueue([3, 4]) }
            if why == "no GPU" { try touch(library, "no-gpu") }
            try touch(library, "times-up")
        }
        try await until("gone") { model.rented.status == nil && !model.rented.isPreparing }
        try await Task.sleep(for: .milliseconds(300))
        #expect(count("remote run", in: library) == 1 && model.rented.next == nil)
        #expect(model.alert?.title == (why == "broke" ? "The rented GPU is gone before the queue is done" : nil))  // nobody had asked for that
        #expect(model.rented.isTimeUp == ["taken back", "no GPU"].contains(why))
        if why == "no GPU" { try await until("the reason") { GPUTimeBar.text(.timeUp(images: 3), model).contains("No GPU from your list") } }
        if why == "no GPU" { #expect(GPUTimeBar.text(.timeUp(images: 3), model).contains("No other GPU was rented. No GPU from your list")) }
        try go(library, 1, 2, 3, 4)
        try await until("the end") { model.job == nil && !model.rented.isBusy }
        #expect(model.stillWaiting == (why == "stopped" ? [2, 3, 4] : []))
    }

    @Test(.timeLimit(.minutes(1))) func withoutAYesTheRestIsOffered() async throws {
        let (library, model) = try await running()
        defer { library.remove() }
        try touch(library, "times-up")
        try await until("gone") { model.rented.status == nil && model.rented.isTimeUp }
        #expect(model.rented.outlook() == .timeUp(images: 3) && model.rented.canJoin && model.rented.agreed.isEmpty)
        #expect(GPUTimeBar.text(.timeUp(images: 3), model).hasPrefix("The rented GPU’s time is up, and 3 images are left. This Mac needs about 1 minute"))
        model.rented.offerToRunning()
        try await until("asking") { model.rented.question != nil }
        let question = try #require(model.rented.question)
        #expect(question.isForRunning && question.images == [2, 3, 4] && question.enough == .init(minutes: 60, spend: 0.9))
        model.rented.answer(question, useGPU: true, longer: true)
        try await until("renting") { model.rented.status?.state == .ready && !model.rented.isTimeUp }
        #expect(library.text("calls.txt").contains("remote run --minutes 60 --spend 0.90"))
        try go(library, 1, 2, 3, 4)
        try await until("the end") { model.job == nil && !model.rented.isBusy && model.rented.status == nil }
        #expect(library.text("order.txt") == "1 gpu\n2 gpu\n3 gpu\n4 gpu\n")
    }

    @Test func aPodThatWasPickedUpKeepsItsOwnLimits() async throws {
        let podKeys = MemoryKeyStore("p")
        let (library, _) = try await prepared(Self.keeping)
        defer { library.remove() }
        try touch(library, "step")
        try Data(#"{"id":"abc123","state":"ready","gpu":"L40","price":0.82,"limit":2.5,"longest":9000,"created":\#(Date.now.timeIntervalSince1970 - 600)}"#.utf8)
            .write(to: library.folder.appending(path: "rented-pod.json"))
        let next = library.model(keys: MemoryKeyStore(Self.key), podKeys: podKeys)
        await next.start()
        try await until { next.rented.status != nil }
        let status = try #require(next.rented.status)
        #expect(status.longest == 9000 && status.ends > .now)
        try FileManager.default.removeItem(at: library.folder.appending(path: "step"))
        next.rented.stop()
        try await until { next.rented.status == nil }
    }

    // MARK: Several pods side by side

    @Test func anyNumberOfGPUsCanBeChosenAndTheAppSaysHowManyHelp() throws {
        func plans(_ images: Int, _ gpu: Double, _ mac: Double, other: Double = 0, having: Int = 0, starting: Double = 0, whole: Bool = true, measured: Bool = true) -> RentedGPU.Choice {
            RentedGPU.plans(images: images, having: having, starting: starting, price: 0.6, isMeasured: measured, sendsWhole: whole, speed: Speed(gpu: gpu, mac: mac, other: other))
        }
        // One hand check after the other: a third GPU would wait for this Mac.
        let hands = plans(1000, 4, 2.1)
        #expect(hands.plans.map(\.gpus) == [1, 2, 3, 4] && hands.plans.map { Int($0.seconds) } == [4600, 2700, 2700, 2700] && hands.helpful == 2)
        #expect(hands.limit?.contains("More than 2 probably won’t") == true && hands.limit?.contains("about 2.1 seconds per image") == true)
        #expect(hands.plans.map { hands.warning(for: $0) != nil } == [false, false, true, true] && hands.plans[3].cost > hands.plans[2].cost)
        // Without hands there is no such limit, and the likely cost hardly changes.
        let none = plans(1000, 4, 0.2)
        #expect(none.plans.count == 4 && none.helpful == 4 && none.limit == nil && none.plans.allSatisfy { none.warning(for: $0) == nil })
        #expect(none.plans.allSatisfy { $0.new == $0.gpus && $0.most == Double($0.gpus) * $0.terms.spend && $0.most >= $0.cost })
        #expect(zip(none.plans, none.plans.dropFirst()).allSatisfy { $0.seconds > $1.seconds })
        for (choice, why) in [(plans(1000, 4, 0.2, other: 3.9), "iCloud"), (plans(50, 4, 0.2), "more than they would save"), (plans(1000, 12, 12, measured: false), "Nothing was measured yet")] {
            #expect(choice.plans.count == 4 && choice.helpful == 1 && choice.limit?.contains(why) == true)
        }
        // The one thing that has to change first, and it says so at once.
        let closeUps = plans(5000, 15, 15, whole: false)
        #expect(closeUps.plans.count == 1 && closeUps.warning(for: closeUps.plans[0])?.contains("Send whole images too") == true)
        // Beside one that is running, which goes on while the other starts: 150 images in 10 minutes, then two at a time.
        let more = plans(1000, 4, 0.2, having: 1)
        #expect(more.plans.map(\.gpus) == [1, 2, 3, 4] && more.plans.map(\.new) == [0, 1, 2, 3] && Int(more.plans[1].seconds) == 600 + 850 * 2)
        // Beside one that needs 5 more minutes itself.
        #expect(plans(1000, 4, 0.2, having: 1, starting: 300).plans.prefix(2).map { Int($0.seconds) } == [4300, 600 + 925 * 2])
        #expect(plans(10, 4, 0.2, having: 1).plans.allSatisfy { $0.seconds == 40 } && plans(10, 4, 0.2, having: 4).plans.map(\.gpus) == [4])
        #expect(Speed(Speed(gpu: 4, mac: 2.1).seeing(6, with: 1).text) == Speed(gpu: 4, mac: 2.1, other: 6) && Speed("1 2") == nil && Speed("x 1 2") == nil)
        #expect(Speed(gpu: 4, mac: 2.1).seeing(4.4, with: 1).other == 0)
    }

    private static let large = ["remote_enabled": "1", "remote_min_images": "2", "remote_keep_minutes": "10", "remote_whole": "1", "app_gpu_speed_whole": "2000.00 1.00 0.00"]

    /// An analysis on several pods, with the first image open.
    private func several(_ count: Int, podKeys: MemoryKeyStore = MemoryKeyStore(), _ settings: [String: String] = Self.large) async throws -> (TestLibrary, AppModel) {
        let (library, _) = try await prepared(settings)
        try library.writeEngine(Self.steps)
        let model = library.model(keys: MemoryKeyStore(Self.key), podKeys: podKeys)
        await model.start()
        model.analyze([1, 2, 3, 4], again: true)
        try await until("asking") { model.rented.question != nil }
        let question = try #require(model.rented.question)
        #expect(question.plans.map(\.gpus) == [1, 2, 3, 4])
        model.rented.answer(question, useGPU: true, longer: count == 1, plan: question.plans[count - 1])
        try await until("the first") { model.live?.imageID == 1 && model.rented.readyCount == count }
        return (library, model)
    }

    private func notes(_ library: TestLibrary) -> [Int] { (1...4).filter { has(library, $0 == 1 ? "rented-pod.json" : "rented-pod-\($0).json") } }

    @Test(.timeLimit(.minutes(1)), arguments: ["10", "0"]) func severalPodsShareOneMaximumAndGoWhenDone(_ keep: String) async throws {
        let podKeys = MemoryKeyStore()
        let (library, model) = try await several(3, podKeys: podKeys, Self.large.merging(["remote_keep_minutes": keep]) { $1 })
        defer { library.remove() }
        let spends = library.text("calls.txt").split(separator: "\n").filter { $0.contains("remote run") }.compactMap { Double($0.components(separatedBy: "--spend ").last ?? "") }
        #expect(spends.count == 3 && abs(spends.reduce(0, +) - model.rented.limit) < 0.001 && notes(library) == [1, 2, 3])
        // Each has a key of its own, and the analysis knows them all but not the Runpod key.
        struct Keys: Decodable { let api_key: String?, pod_key: String }
        let own = try library.text("input-run.txt").split(separator: "\n").map { try JSONDecoder().decode(Keys.self, from: Data($0.utf8)).pod_key }
        #expect(Set(own).count == 3 && podKeys.read() == (keep == "0" ? nil : model.rented.pods[0].key) && Set(own) == Set(model.rented.pods.map(\.key)))
        try go(library, 1, 2, 3)
        try await until("the last image") { model.live?.imageID == 4 && model.rented.pods.count == 1 }
        #expect(notes(library) == [1] && model.rented.isUsedByRun && model.rented.status?.state == .ready)  // nothing was left for the others
        try go(library, 4)
        try await until("the end") { model.job == nil && !model.rented.isBusy && model.notice != nil }
        #expect(library.text("order.txt") == "1 gpu\n2 gpu\n3 gpu\n4 gpu\n" && count(" analyze ", in: library) == 1 && model.alert == nil)
        if keep == "10" {
            #expect(model.notice?.text.contains("2 other rented GPUs are deleted. They cost about $0.42. The rented GPU waits up to 10 minutes") == true && model.rented.isWaiting)
            model.rented.stop()
            try await until("deleted") { model.rented.status == nil }
        } else {
            #expect(model.notice?.text.contains("The 3 rented GPUs are deleted. They cost about $0.63 in all.") == true && model.rented.pods.isEmpty)
        }
        #expect(notes(library).isEmpty && !podKeys.hasKey)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["broke-1", "broke-2", "times-up-3", "button"]) func oneThatEndsLeavesTheOthersAlone(_ how: String) async throws {
        let (library, model) = try await several(3)
        defer { library.remove() }
        if how == "button" { model.rented.stop(model.rented.pods[1]) } else { try touch(library, how) }
        try await until("one is gone") { model.rented.pods.count == 2 }
        #expect(model.alert == nil && model.rented.isUsedByRun && !model.rented.isTimeUp && model.rented.agreed == [1, 2, 3, 4])
        #expect(model.rented.explanation?.contains("2 are still there") == true && !model.rented.analyzeArguments.isEmpty)
        try go(library, 1, 2, 3, 4)
        try await until("the end") { model.job == nil && !model.rented.isBusy }
        #expect(library.text("order.txt") == "1 gpu\n2 gpu\n3 gpu\n4 gpu\n" && count(" analyze ", in: library) == 1)
        #expect(model.rented.pods.map(\.place) == (how == "broke-1" ? [] : [1]))  // only the first can wait for the next run
        await model.rented.end()
        #expect(notes(library).isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["stop", "quit", "delete"]) func onlyTheFirstEverStays(_ way: String) async throws {
        let (library, model) = try await several(3)
        defer { library.remove() }
        switch way {
        case "stop":
            #expect(RentedGPUQuestion.stopText(model).contains("Only one GPU stays"))
            model.stopJob(keepingPod: true)
        case "quit": await model.prepareToQuit()
        default: model.rented.stop()
        }
        try go(library, 1)
        try await until("the others are gone") { model.rented.pods.count == (way == "delete" ? 0 : 1) }
        #expect(notes(library) == (way == "delete" ? [] : [1]))
        try go(library, 2, 3, 4)
        try await until("the end") { model.job == nil }
        await model.rented.end()
        #expect(notes(library).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func anotherOneCanBeAddedWhileItRuns() async throws {
        let (library, model) = try await several(1)
        defer { library.remove() }
        try touch(library, "step-2")  // this one takes its time to start
        #expect(model.rented.canAdd)
        model.setSetting("remote_whole", "0")
        #expect(model.rented.showsAdd && !model.rented.canAdd && model.rented.whyNotAdd?.contains("Send whole images too") == true)
        model.setSetting("remote_whole", "1")
        model.setSetting("app_gpu_speed_whole", "2000.00 2000.00 0.00")  // more GPUs would not help, and it is still up to the person
        model.rented.offerMore()
        try await until("asking") { model.rented.question != nil }
        let question = try #require(model.rented.question), before = model.rented.limit, plan = try #require(question.plans.first)
        #expect(question.isAdding && question.images == [2, 3, 4] && plan.gpus == 2 && plan.new == 1 && RentedGPUQuestion.price(question, model, plan).contains("on top of what you agreed to"))
        model.rented.answer(question, useGPU: true, plan: plan)
        try await until("starting") { model.rented.pods.count == 2 && model.rented.pods[1].status.pod != nil }
        #expect(model.rented.isUsedByRun && model.rented.readyCount == 1 && model.rented.canAdd && abs(model.rented.limit - before - plan.most) < 0.001)
        try go(library, 1)
        try await until("the second") { model.live?.imageID == 2 }
        #expect(model.rented.pods.count == 2)
        try FileManager.default.removeItem(at: library.folder.appending(path: "step-2"))
        try await until("ready") { model.rented.readyCount == 2 }
        // The analysis had this key from its start, so it didn't have to start again.
        let given = library.text("input-analyze.txt") + library.text("keys-analyze.txt")
        #expect(given.contains(model.rented.pods[1].key) && count(" analyze ", in: library) == 1)
        try go(library, 2, 3, 4)
        try await until("the end") { model.job == nil && !model.rented.isBusy }
        #expect(library.text("order.txt") == "1 gpu\n2 gpu\n3 gpu\n4 gpu\n")
        await model.rented.end()
        #expect(notes(library).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aPodThatWouldBeReadyTooLateIsNotWaitedFor() async throws {
        let (library, model) = try await several(1)
        defer { library.remove() }
        try touch(library, "step-2")
        model.rented.offerMore()
        try await until("asking") { model.rented.question != nil }
        let question = try #require(model.rented.question)
        model.rented.answer(question, useGPU: true, plan: question.plans[0])
        try await until("starting") { model.rented.pods.count == 2 && model.rented.pods[1].status.pod != nil }
        model.setSetting("app_gpu_pace_whole", "2")  // the first one turns out to be quick
        try go(library, 1)
        try await until("taken back") { model.rented.pods.count == 1 && model.live?.imageID == 2 }
        #expect(notes(library) == [1] && model.alert == nil)
        try go(library, 2, 3, 4)
        try await until("the end") { model.job == nil && !model.rented.isBusy }
        await model.rented.end()
    }

    @Test(.timeLimit(.minutes(1))) func theNextLaunchFindsEveryPod() async throws {
        let podKeys = MemoryKeyStore("p")
        let (library, _) = try await prepared(Self.keeping)
        defer { library.remove() }
        for place in 1...4 {
            try Data(#"{"id":"abc123","state":"ready","gpu":"L40","price":0.82,"limit":1,"created":\#(Date.now.timeIntervalSince1970)}"#.utf8)
                .write(to: library.folder.appending(path: place == 1 ? "rented-pod.json" : "rented-pod-\(place).json"))
        }
        let next = library.model(keys: MemoryKeyStore(Self.key), podKeys: podKeys)
        await next.start()
        try await until("the others are gone") { notes(library) == [1] && next.rented.isWaiting }
        #expect(count("remote resume", in: library) == 1 && next.alert == nil)
        #expect((2...4).allSatisfy { library.text("calls.txt").contains("remote stop --place \($0)") })
        next.rented.stop()
        try await until("deleted") { next.rented.pods.isEmpty }
        #expect(notes(library).isEmpty)
    }

    // MARK: Nothing fails or waits without a word

    @Test(.timeLimit(.minutes(1))) func aProblemWithAnotherGPUIsSaid() async throws {
        let (library, model) = try await several(1)
        defer { library.remove() }
        try touch(library, "no-gpu")
        model.rented.offerMore()
        #expect(model.rented.isPreparing)
        try await until("the reason") { model.alert != nil }
        #expect(model.alert?.title == "No other GPU was rented" && model.rented.trouble?.contains("No GPU from your list") == true && !model.rented.isPreparing)
        model.alert = nil
        try FileManager.default.removeItem(at: library.folder.appending(path: "no-gpu"))
        model.rented.offerMore()
        try await until("asking") { model.rented.question != nil }
        #expect(model.rented.trouble == nil)
        // It breaks before it was ever ready.
        try library.writeEngine("if [ \"$CMD\" = remote ]; then echo '{\"event\":\"error\",\"message\":\"The library is busy.\"}'; exit 1; fi")
        let question = try #require(model.rented.question)
        model.rented.answer(question, useGPU: true, plan: question.plans[0])
        try await until("the reason") { model.alert != nil }
        #expect(model.alert?.title == "The other GPU couldn’t be started" && model.rented.trouble?.contains("The library is busy. One is still there.") == true)
        #expect(model.rented.isUsedByRun && model.rented.pods.count == 1)
        try library.writeEngine(Self.steps)
        try go(library, 1, 2, 3, 4)
        try await until("the end") { model.job == nil && !model.rented.isBusy }
        await model.rented.end()
        let log = library.text("activity.jsonl")
        for event in ["run_start", "gpu_ready", "gpu_add_failed", "gpu_end", "run_end"] { #expect(log.contains("\"event\":\"\(event)\""), "\(event)") }
        #expect(log.contains("The library is busy.") && !log.contains("nowhere") && !log.contains(".png") && !log.contains(Self.key) && !log.contains(library.folder.lastPathComponent))
    }

    private static let waiting = tight.merging(["remote_only": "1"]) { $1 }

    @Test(.timeLimit(.minutes(1))) func aGPUThatWasAgreedToIsTriedAgain() async throws {
        let (library, model) = try await running(Self.waiting)
        defer { library.remove() }
        #expect(model.rented.uncovered() == 2 && (model.rented.timeLeft() ?? 9999) < 600)  // the time is only for what can be done
        model.rented.beat = .milliseconds(20)
        model.rented.retryPause = 0.3
        model.rented.rentAnother(.init(minutes: 30, spend: 0.5))
        try touch(library, "no-gpu")
        try touch(library, "times-up")
        try await until("the first try") { model.rented.retry != nil && !model.rented.isPreparing }
        #expect(model.rented.isHolding && WaitingBar.isShown(model) && WaitingBar.title(model).contains("because the rented GPU’s time is up"))
        #expect(WaitingBar.text(model).contains("No GPU from your list") && WaitingBar.text(model).contains("tries again"))
        #expect(GPUTimeBar.text(.timeUp(images: 3), model).contains("No GPU from your list"))
        try FileManager.default.removeItem(at: library.folder.appending(path: "no-gpu"))
        try await until("the next pod") { model.rented.status?.state == .ready }
        #expect(model.rented.retry == nil && !WaitingBar.isShown(model) && model.alert == nil && count("remote run", in: library) == 2)
        try go(library, 1, 2, 3, 4)
        try await until("the end") { model.job == nil && !model.rented.isBusy }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func thisMacFillsInWhileNobodyUsesIt(_ mayFillIn: Bool) async throws {
        let (library, model) = try await prepared(Self.waiting.merging(["app_mac_when_idle": mayFillIn ? "1" : "0"]) { $1 })
        defer { library.remove() }
        try library.writeEngine(Self.steps)
        var still = 0.0
        model.rented.stillFor = { still }
        model.rented.beat = .milliseconds(20)
        try await rent(model, for: [1, 2, 3, 4])
        try await until("the first") { model.live?.imageID == 1 && model.rented.status?.state == .ready }
        still = 3600
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.rented.keepsMacFree)  // the GPU works, so there is no need
        still = 60
        try touch(library, "times-up")
        try await until("waiting") { model.rented.holdingSince != nil && model.rented.pods.isEmpty }
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.rented.keepsMacFree)
        still = 3600
        guard mayFillIn else {
            try await Task.sleep(for: .milliseconds(300))
            #expect(model.rented.keepsMacFree && model.rented.isHolding)
            model.rented.keepMacFree(false)
            try go(library, 1, 2, 3, 4)
            return try await until("the end") { model.job == nil && !model.rented.isBusy }
        }
        try await until("filling in") { model.rented.isFillingIn }
        #expect(model.setting("remote_only") == "idle" && model.rented.wantsMacFree && !model.rented.isHolding && !model.rented.analyzeArguments.isEmpty)
        still = 0
        try await until("free again") { model.rented.keepsMacFree && model.rented.isHolding }
        still = 3600
        try await until("filling in again") { model.rented.isFillingIn }
        try go(library, 1, 2, 3, 4)
        try await until("the end") { model.job == nil && !model.rented.isBusy }
        #expect(model.setting("remote_only") == "1")  // the choice is as it was
        #expect(library.text("activity.jsonl").contains("mac_fills_in"))
    }

    @Test func imagesFromICloudAreEstimatedApart() async throws {
        let (library, model) = try await prepared(["remote_enabled": "1", "remote_min_images": "2", "remote_keep_minutes": "0", "remote_whole": "1", "app_gpu_speed_whole": "4.00 1.00 0.00", "app_gpu_pace_whole": "4"])
        defer { library.remove() }
        try SQLiteConnection(path: library.database.path, create: false).execute("UPDATE images SET status = 'cloud_only' WHERE id > 2")
        await model.reload()
        model.analyze([1, 2])
        try await until("asking") { model.rented.question != nil }
        #expect(model.rented.gpuPace.seconds == 4 && model.rented.gpuPace.isMeasured)
        model.rented.question = nil
        model.startCloudAnalysis([3, 4])
        try await until("asking") { model.rented.question != nil }
        #expect(model.rented.isFromCloud && model.rented.gpuPace.seconds == RentedGPU.usualCloudPace && !model.rented.gpuPace.isMeasured)
        model.setSetting("app_gpu_speed_whole_cloud", "4.00 1.00 31.00")
        model.setSetting("app_gpu_pace_whole_cloud", "31")
        #expect(model.rented.gpuPace.seconds == 31 && model.rented.gpuPace.isMeasured)
    }

    // MARK: Whole images

    @Test func wholeImagesAreAnnouncedPlainly() async throws {
        let (library, model) = try await prepared(["remote_enabled": "1", "remote_min_images": "2", "remote_whole": "1", "remote_keep_minutes": "0"])
        defer { library.remove() }
        #expect(model.rented.sendsWholeImages && model.rented.sendsFaces)
        model.analyze([1, 2])
        try await until { model.rented.question != nil }
        let text = RentedGPUQuestion.text(try #require(model.rented.question), model)
        #expect(text.contains("2 whole images and close-ups from them will leave this Mac") && text.contains("every face") && text.contains("deleted when the run ends"))
        model.rented.question = nil

        let places = CloseUpPlace.read(#"{"whole":{"kind":"full","checks":[{"view":"whole","on":"runpod","sent":true},{"view":"mirrored","on":"runpod","sent":true}]},"crops":[{"kind":"face","checks":[{"on":"runpod","sent":true}]}]}"#)
        #expect(CloseUpPlace.summary(places) == "Pictures checked on a rented GPU: the whole image and 1 face.")
        let spots = CloseUpPlace.read(#"{"crops":[{"kind":"spot","checks":[{"on":"mac","sent":false}]},{"kind":"spot","checks":[{"on":"mac","sent":false}]}]}"#)
        #expect(CloseUpPlace.summary(spots) == "Close-ups checked on this Mac: 2 places checked again.")
        let words = CloseUpPlace.read(#"{"crops":[{"kind":"scene","checks":[{"view":"whole","on":"runpod","sent":true},{"view":"words","on":"mac","sent":false}]}]}"#)
        #expect(CloseUpPlace.summary(words) == "Pictures checked on a rented GPU: the whole image; checked on this Mac: whether your prompt asked for this look.")
        #expect(RentedGPU.closeUpsPerImage(withFaces: true, withWhole: true) == 19)
    }

    @Test func aPodLeftByACrashIsDeletedAtLaunch() async throws {
        let (library, _) = try await prepared()
        defer { library.remove() }
        try touch(library, "rented-pod.json")
        let next = library.model(keys: MemoryKeyStore(Self.key))
        await next.start()
        try await until { next.notice?.text.contains("deleted now") == true }
        #expect(!has(library, "rented-pod.json"))

        try touch(library, "rented-pod.json")
        let without = library.model()
        await without.start()
        try await until { without.alert != nil }
        #expect(without.alert?.text.contains("console.runpod.io") == true)
    }

    @Test(.timeLimit(.minutes(1))) func theEngineNoticesWhenTheAppIsGone() async throws {
        // The app's end of the pipe closes with the app. Here a shell stands in for it.
        let library = try TestLibrary()
        defer { library.remove() }
        try library.writeEngine(Self.engine)
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/bin/bash")
        app.arguments = ["-c", "(echo '{}'; sleep 0.5) | '\(library.executable.path)' --db '\(library.database.path)' remote run"]
        app.standardOutput = FileHandle.nullDevice
        try app.run()
        try await until { library.text("ended.txt") == "closed\n" }
    }

    @Test func inputPipeStaysOpenAndADeadEngineIsHarmless() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.writeEngine(#"read -r A; ( cat; echo '{"event":"error","message":"closed"}' ) <&0 & sleep 0.5; kill $!; echo '{"event":"result"}'"#)
        var last: EngineEvent?
        for try await event in try await EngineClient().run(["--db", "x", "y"], executable: library.executable, input: Data("a\n".utf8)) { last = event }
        #expect(last == .result(.object(["event": .string("result")])))
        try library.writeEngine("exec 0<&-; echo '{\"event\":\"result\"}'")
        for try await _ in try await EngineClient().run(["--db", "x", "y"], executable: library.executable, input: Data(repeating: 65, count: 60_000)) {}
    }

    @Test func testConnectionAndKey() async throws {
        let (library, model) = try await prepared(key: nil)
        defer { library.remove() }
        model.rented.lookForKey()
        #expect(!model.rented.hasKey)
        await model.rented.testConnection()
        #expect(model.rented.connection == .failed("There is no Runpod key yet. Add it in Settings > Rented GPU."))
        try model.rented.saveKey("  \(Self.key)\n")
        #expect(model.rented.hasKey && model.rented.connection == .untested)
        await model.rented.testConnection()
        #expect(model.rented.connection == .works(.init(gpu: "L40", price: 0.82)))
        #expect(library.text("input-check.txt") == "{\"api_key\":\"\(Self.key)\"}\n")
        try model.rented.removeKey()
        #expect(!model.rented.hasKey && model.rented.connection == .untested)
    }

    @Test func realKeychainIsOutOfReachInTests() {
        #expect(!KeychainKeyStore().hasKey)
        #expect(throws: KeychainKeyStore.Failure.self) { try KeychainKeyStore().save("x") }
    }

    @Test func estimateCountsEveryViewAndStaysWithinTheLimit() {
        #expect(RentedGPU.closeUpsPerImage(withFaces: false) == 10 && RentedGPU.closeUpsPerImage(withFaces: true) == 13)
        let run = RentedGPU.estimate(images: 120, withFaces: false, price: 0.8, limit: 1)
        #expect(abs(run.lowerBound - 0.4) < 0.001 && abs(run.upperBound - 0.8) < 0.001)
        #expect(RentedGPU.estimate(images: 120, withFaces: true, price: 0.8, limit: 5).upperBound > run.upperBound)
        #expect(RentedGPU.estimate(images: 5000, withFaces: false, price: 0.8, limit: 1) == 1...1)
    }

    @Test func aFailedImageStillShowsWhatWasSent() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let sent = #"[{"kind":"hand","box":[0,0,1,1],"checks":[{"view":"wide","on":null,"sent":true},{"view":"closer","on":null,"sent":true}]}]"#
        try library.create { db in
            try db.addImage(1)
            try db.addImage(2)
            try db.run("INSERT INTO analyses (image_id, engine_version, error, raw_json, analyzed_at) VALUES (1, 't', 'Stopped.', ?, 0)", [.text(#"{"crops":\#(sent)}"#)])
            try db.addAnalysis(2, grade: 90, letter: "A", verdict: "pass")
            try db.run("UPDATE analyses SET raw_json = ? WHERE image_id = 2", [.text(#"{"crops":[{"kind":"hand"}],"interrupted":\#(sent)}"#)])
        }
        let model = library.model()
        await model.start()
        #expect(model.item(1)?.isGraded == false && model.item(1)?.analysisFailed == true && model.item(2)?.isGraded == true)
        for id in [Int64(1), 2] {
            let places = try #require(await model.detail(id)).closeUps
            #expect(CloseUpPlace.summary(places) == "Close-ups were sent to a rented GPU, but the answers weren’t used: 2 views of hands.")
        }
    }

    @Test func detailsSayWhereCloseUpsWereChecked() throws {
        let raw = #"{"crops":[{"kind":"face","checks":[{"on":"mac","sent":false}]},{"kind":"hand","checks":[{"view":"wide","on":"runpod","sent":true},{"view":"closer","on":"mac","sent":true}]},{"kind":"hand","checks":[{"on":"runpod","sent":true},{"on":null,"sent":true}]},{"kind":"mouth"}]}"#
        let places = CloseUpPlace.read(raw)
        #expect(places.count == 5)
        #expect(CloseUpPlace.summary(places) == "Close-ups checked on a rented GPU: 2 views of hands; checked on this Mac: 1 face and 1 view of hands. Sent, but the answer wasn’t used: 2 views of hands.")
        #expect(CloseUpPlace.summary(CloseUpPlace.read(#"{"crops":[{"kind":"hand"}]}"#)) == nil && CloseUpPlace.read("junk").isEmpty)
    }
}
