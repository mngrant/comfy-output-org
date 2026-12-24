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
      case "$ACTION" in
      check) [ -f "$D/no-gpu" ] && { echo '{"event":"error","message":"No GPU from your list can be rented."}'; exit 1; }
             echo '{"event":"result","gpu":"NVIDIA L40","name":"L40","price":0.82,"pods":0}';;
      stop) rm -f "$D/rented-pod.json"; echo '{"event":"result","deleted":1}';;
      run|resume)
        [ "$ACTION" = resume ] && [ -f "$D/gone" ] && { rm -f "$D/rented-pod.json"; echo '{"event":"result","ended":"The rented GPU from before had ended by itself.","cost":0.4}'; exit 0; }
        # The app may ask twice, and macOS also signals the commands this script starts. The real engine starts none.
        finish() { trap '' TERM USR1; [ -f "$D/crash-ending" ] && exit 3; echo "$1" > "$D/ended.txt"; rm -f "$D/rented-pod.json"; echo '{"event":"result","ended":"stopped","cost":0.21}'; exit 0; }
        trap 'finish term' TERM
        echo '{"id":"abc123","name":"n","state":"ready","gpu":"L40","model":"Qwen/Qwen3.8-27B-FP8","price":0.82,"limit":'"$SPEND"',"created":'"$(date +%s)"'}' > "$D/rented-pod.json"
        while [ -f "$D/step" ]; do echo '{"event":"remote","state":"starting","pod":"abc123","gpu":"L40","price":0.82,"limit":'"$SPEND"',"seconds":200,"step":"'"$(cat "$D/step")"'"}'; sleep 0.05; done
        echo '{"event":"remote","state":"ready","pod":"abc123","gpu":"L40","price":0.82,"limit":'"$SPEND"',"cost":0.01,"seconds":60,"left":600,"model":"Qwen/Qwen3.8-27B-FP8"}'
        [ -f "$D/crash" ] && exit 3
        [ -f "$D/limit" ] && { echo '{"event":"result","ended":"The spending limit was reached.","cost":1,"limit":true}'; rm -f "$D/rented-pod.json"; echo limit > "$D/ended.txt"; exit 0; }
        trap 'finish closed' USR1
        ( cat; kill -USR1 $$ ) > /dev/null 2>&1 <&0 &
        while true; do
          [ -f "$D/times-up" ] && { rm -f "$D/times-up" "$D/rented-pod.json"; echo '{"event":"result","ended":"The maximum time was reached.","cost":0.59,"limit":true}'; exit 0; }
          [ -f "$D/broke" ] && { rm -f "$D/broke" "$D/rented-pod.json"; echo '{"event":"result","ended":"The rented GPU ended by itself.","cost":0.1,"limit":false}'; exit 0; }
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
        #expect(analysis.api_key == nil && analysis.pod_key == podKey)  // the analysis never gets the Runpod key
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
          LIST=""; case "$ARGS" in *--remote*) read -r LINE; LIST="${ARGS##*--remote }";; esac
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
        #expect(count("remote run", in: library) == 1 && model.rented.next == nil && model.alert == nil)
        #expect(model.rented.isTimeUp == ["taken back", "no GPU"].contains(why))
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
