import CryptoKit
import Foundation

/// The opt-in that sends close-ups to a GPU rented on Runpod (see docs/RENTED_GPU.md). One engine process looks after
/// the pod. When a run ends, the pod waits a while for the next one, also while this app is closed, unless the person
/// has chosen to have it deleted.
@MainActor @Observable
final class RentedGPU {
    struct Status: Equatable {
        enum State: String { case starting, ready, ending }
        var state = State.starting
        /// What the start is waiting for, in this order. Runpod already calls the pod running after the first.
        enum Step: String, CaseIterable {
            case software, model, loading

            var text: String {
                switch self {
                case .software: "Runpod is downloading the software"
                case .model: "The pod is running and downloading the model"
                case .loading: "The pod is loading the model and warming up"
                }
            }

            var number: String { "Step \((Self.allCases.firstIndex(of: self) ?? 0) + 1) of \(Self.allCases.count)" }
        }
        var step = Step.software
        var gpu = ""
        /// Runpod's name for it. Nil until Runpod has made one.
        var pod: String?
        /// The model it runs. Nil until the engine has said so.
        var model: String?
        var price = 0.0
        var limit = 0.0
        var since = Date.now
        /// When it is deleted if nothing is sent until then.
        var unusedUntil: Date?

        func cost(at now: Date) -> Double { max(0, now.timeIntervalSince(since)) / 3600 * price }
    }

    struct Offer: Equatable {
        let gpu: String
        let price: Double
    }

    /// Asked before every run.
    struct Question: Identifiable {
        let id = UUID()
        let images: [Int64]
        let offer: Offer
        /// The pod is there already, from an earlier run.
        var isRunning = false
        /// How long that one has been on, in hours.
        var used = 0.0
        /// Starts the analysis. Nil when one is running already, which then goes on with the GPU.
        fileprivate let work: (@MainActor () async -> Void)?
        var isForRunning: Bool { work == nil }
    }

    /// What happened to the close-ups of a run.
    struct Tally: Equatable {
        /// Views that left this Mac, by kind.
        var sent: [String: Int] = [:]
        var answered = 0
        var here = 0
        var sentCount: Int { sent.values.reduce(0, +) }

        mutating func add(_ event: JSONValue) {
            if event["sent"]?.bool == true { sent[event["part"]?.string ?? "", default: 0] += 1 }
            if event["on"]?.string == "runpod" { answered += 1 } else { here += 1 }
        }
    }

    enum Connection: Equatable { case untested, testing, works(Offer), failed(String) }

    /// Set while a pod exists or is about to.
    private(set) var status: Status?
    /// This run, or the last one.
    private(set) var tally = Tally()
    /// Why this run doesn't use a rented GPU, or how the rental ended.
    private(set) var explanation: String?
    /// Images whose close-ups may be sent in this run.
    private(set) var agreed: Set<Int64> = []
    var question: Question?
    /// Looking up the price before the question.
    private(set) var isPreparing = false
    private(set) var connection = Connection.untested
    private(set) var hasKey = false

    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private let keys: any KeyStore
    @ObservationIgnored private let pod = EngineClient()
    @ObservationIgnored private let tools = EngineClient()
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private var podKey: String?
    /// The current pod's own key, only while that pod may be picked up by the next launch.
    @ObservationIgnored private let podKeys: any KeyStore
    /// The current pod can wait for the next launch when the app quits.
    private(set) var isKept = false
    /// The current pod stays when this run ends. The person can also decide that when stopping.
    private var staysAfterRun = false
    /// From the answer to the question until the run has ended.
    private var runIsOpen = false
    @ObservationIgnored private var agreedFile: URL?
    @ObservationIgnored private var ending: (reason: String, cost: Double)?

    init(keys: any KeyStore, podKeys: any KeyStore) {
        self.keys = keys
        self.podKeys = podKeys
    }

    var isOn: Bool { model?.setting("remote_enabled") == "1" }
    var sendsWholeImages: Bool { model?.setting("remote_whole") == "1" }
    var sendsFaces: Bool { sendsWholeImages || model?.setting("remote_faces") == "1" }
    /// How long an unused pod waits for the next run.
    var keepMinutes: Int { Int(model?.setting("remote_keep_minutes") ?? "") ?? 0 }
    /// From before the question until the run has ended. What may be sent must not change in between.
    var isBusy: Bool { isPreparing || question != nil || runIsOpen }
    /// There is a pod, and no run is using it.
    var isWaiting: Bool { status?.state == .ready && !runIsOpen }
    /// Stopping the analysis now raises the question of what happens to the pod.
    var isUsedByRun: Bool { runIsOpen && status != nil && status?.state != .ending }
    /// Quitting now would leave a pod on that costs money.
    var wouldOutliveApp: Bool { isKept && status != nil && status?.state != .ending }
    /// How long the pod really waits: the engine takes the longer of the two times.
    var waitMinutes: Int { max(keepMinutes, Int(model?.setting("remote_idle_minutes") ?? "") ?? 0) }

    /// The pod that is there can also take the next run.
    private var canReuse: Bool {
        guard let status, staysAfterRun, status.state != .ending else { return false }
        return status.model == nil || status.model == model?.setting("remote_model")
    }

    // MARK: The key

    func lookForKey() { hasKey = keys.hasKey }

    func saveKey(_ text: String) throws {
        try keys.save(text.trimmingCharacters(in: .whitespacesAndNewlines))
        hasKey = true
        connection = .untested
    }

    func removeKey() throws {
        try keys.remove()
        hasKey = false
        connection = .untested
    }

    private func accountKey() throws -> String {
        guard let key = try keys.read(), !key.isEmpty else { throw EngineFailure.reported("There is no Runpod key yet. Add it in Settings > Rented GPU.") }
        return key
    }

    // MARK: Before a run

    /// Asks first when close-ups could go to a rented GPU, and otherwise starts `work` right away.
    func offer(for images: [Int64], _ work: @escaping @MainActor () async -> Void) {
        if !isOn || whyNot(images.count) != nil {
            if status == nil || !runIsOpen { tally = Tally(); explanation = isOn ? whyNot(images.count) : nil }
            Task { await run(work) }
            return
        }
        guard !isPreparing, question == nil else { return }
        ask(about: images, work)
    }

    /// Images in the running analysis that stay on this Mac so far.
    var notAgreed: [Int64] {
        guard let model, model.queueIsOpen, model.job?.isStopping == false else { return [] }
        return isUsedByRun ? model.queue.filter { !agreed.contains($0) } : model.queue
    }

    /// The running analysis could send more than it does now.
    var canJoin: Bool { isOn && hasKey && model?.quickAnalysis == false && !isPreparing && question == nil && !notAgreed.isEmpty }

    /// Asks whether what still waits in the running analysis may go to a rented GPU too. That is up to the person, so
    /// the number of images doesn't matter.
    func offerToRunning() {
        guard canJoin else { return }
        if isUsedByRun, let status {
            question = Question(images: notAgreed, offer: Offer(gpu: status.gpu, price: status.price), isRunning: true, used: hours(status), work: nil)
        } else {
            ask(about: notAgreed, nil)
        }
    }

    private func hours(_ status: Status) -> Double { max(0, Date.now.timeIntervalSince(status.since)) / 3600 }

    private func ask(about images: [Int64], _ work: (@MainActor () async -> Void)?) {
        guard let model else { return }
        isPreparing = true
        Task {
            if !canReuse { await end() }  // one from a run that has just finished, or with another model
            if work != nil { tally = Tally() }
            explanation = nil
            if let status, canReuse {
                isPreparing = false
                question = Question(images: images, offer: Offer(gpu: status.gpu, price: status.price), isRunning: true, used: hours(status), work: work)
                return
            }
            do {
                let offer = try await check()
                isPreparing = false
                question = Question(images: images, offer: offer, work: work)
            } catch {
                isPreparing = false
                explanation = "No GPU was rented. \(AppModel.plain(error))"
                model.alert = AlertMessage(title: "No GPU was rented", text: "\(AppModel.plain(error)) The images are analyzed on this Mac instead.")
                if let work { await run(work) }
            }
        }
    }

    /// Why a run of this size stays on this Mac without a question.
    private func whyNot(_ count: Int) -> String? {
        guard let model else { return nil }
        let least = Int(model.setting("remote_min_images")) ?? 20
        if !keys.hasKey { return "There is no Runpod key yet." }
        if model.quickAnalysis { return "Quick analysis always stays on this Mac." }
        if count < least, !canReuse { return "This run has \(AppModel.count(count, "image")). A GPU is only rented for \(least.formatted()) or more, because it takes minutes to start." }
        return nil
    }

    /// Counts what the analysis reports about its close-ups.
    func note(_ event: JSONValue) {
        if event["kind"]?.string == "checked" { tally.add(event) }
    }

    func answer(_ question: Question, useGPU: Bool) {
        self.question = nil
        guard let work = question.work else {
            if useGPU { join(question) }
            return
        }
        if !useGPU { explanation = "You chose to analyze this run on this Mac only." }
        Task {
            if useGPU { begin(question) }
            await run(work)
        }
    }

    /// The running analysis goes on with the GPU, for the images that were asked about and still wait.
    private func join(_ question: Question) {
        guard let model else { return }
        let left = Set(notAgreed), images = question.images.filter(left.contains)
        guard !images.isEmpty else {  // it went on meanwhile, and a pod must never start for nothing
            explanation = "The queue was finished before a GPU was needed."
            return
        }
        if isUsedByRun, let agreedFile {  // the engine reads this list again before each image
            do {
                try AppModel.write(Array(agreed.union(images)), to: agreedFile)
                agreed.formUnion(images)
            } catch {
                model.alert = AlertMessage(title: "The images stay on this Mac", text: "A temporary file couldn’t be written. Check that the disk isn’t full.")
            }
            return
        }
        let old = agreedFile
        begin(Question(images: images, offer: question.offer, isRunning: question.isRunning, work: nil))
        if let old, old != agreedFile { try? FileManager.default.removeItem(at: old) }
        if isUsedByRun { model.switchToRentedGPU() }
    }

    /// Does the work, then decides what happens to the pod. The analysis may get one only while it runs.
    private func run(_ work: @MainActor () async -> Void) async {
        await work()
        guard runIsOpen else { return }
        defer { runIsOpen = false }
        agreed = []
        let stays = staysAfterRun && status != nil && status?.state != .ending
        if !stays { await end() }
        // Kept until now, because the analysis may still have been about to read it when the pod ended.
        if let agreedFile {
            try? FileManager.default.removeItem(at: agreedFile)
            self.agreedFile = nil
        }
        if stays {
            model?.notice?.text += " The rented GPU waits up to \(AppModel.count(waitMinutes, "minute")) for the next run."
        } else if let ending {
            let text = ending.reason == "stopped" ? "" : " \(ending.reason)"
            model?.notice?.text += "\(text) The rented GPU is deleted. It cost about \(Self.money(ending.cost))."
        }
    }

    private func check() async throws -> Offer {
        guard let model else { throw CancellationError() }
        await model.finishWrites()
        let events = try await model.launch(["remote", "check"], on: tools, keys: ["api_key": accountKey()])
        var offer: Offer?
        for try await event in events {
            if case .result(let r) = event, let name = r["name"]?.string, let price = r["price"]?.double { offer = Offer(gpu: name, price: price) }
        }
        guard let offer else { throw EngineFailure.stoppedUnexpectedly() }
        return offer
    }

    /// For the button in Settings. Only reads: nothing is rented.
    func testConnection() async {
        connection = .testing
        do { connection = .works(try await check()) } catch { connection = .failed(AppModel.plain(error)) }
    }

    // MARK: The pod

    /// For `analyze`: only the images from the question may send close-ups, even if more join the queue later.
    var analyzeArguments: [String] {
        guard status != nil, let agreedFile else { return [] }
        return ["--remote", agreedFile.path]
    }

    /// The analysis gets the pod's own key, never the Runpod key.
    var analyzeKeys: [String: String] { podKey.map { ["pod_key": $0] } ?? [:] }

    private func begin(_ question: Question) {
        guard let model else { return }
        ending = nil
        do {
            if question.isRunning {
                guard status != nil, podKey != nil else {
                    explanation = "The rented GPU was gone before this run started."
                    return
                }
                agreedFile = try model.writeIDs(question.images)
                agreed = Set(question.images)
                staysAfterRun = keepMinutes > 0
                runIsOpen = true
                return
            }
            let new = SymmetricKey(size: .bits256).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
            let keys = ["api_key": try accountKey(), "pod_key": new]
            agreedFile = try model.writeIDs(question.images)
            podKey = new
            agreed = Set(question.images)
            runIsOpen = true
            isKept = keepMinutes > 0 && (try? podKeys.save(new)) != nil  // without its key, nobody could use it again
            staysAfterRun = keepMinutes > 0
            status = Status(gpu: question.offer.gpu, price: question.offer.price, limit: Double(model.setting("remote_spend_limit")) ?? 0)
            watching = Task { await watch("run", keys) }
        } catch {
            explanation = "No GPU was rented. \(AppModel.plain(error))"
            model.alert = AlertMessage(title: "No GPU was rented", text: "\(AppModel.plain(error)) The images are analyzed on this Mac instead.")
        }
    }

    private func watch(_ action: String, _ keys: [String: String]) async {
        guard let model else { return }
        do {
            await model.finishWrites()
            for try await event in try await model.launch(["remote", action], on: pod, keys: keys) {
                switch event {
                case .remote(let e): apply(e)
                case .result(let r): ending = (r["ended"]?.string ?? "stopped", r["cost"]?.double ?? 0)
                default: break
                }
            }
        } catch {
            model.alert = AlertMessage(title: "The rented GPU had a problem", text: "\(AppModel.plain(error)) Close-ups are checked on this Mac.")
            explanation = "The rented GPU had a problem. \(AppModel.plain(error))"
        }
        // When the engine broke, its note is still there. Also after a stop: an engine that breaks while it is stopping
        // looks as if it had stopped as asked.
        await deleteLeftover()
        if let ending, ending.reason != "none" {
            let reason = ending.reason == "stopped" ? "" : "\(ending.reason) "
            explanation = "\(reason)The pod is deleted. It cost about \(Self.money(ending.cost))."
            if !runIsOpen, let explanation { model.notice = Notice(text: explanation) }  // otherwise the run's own notice says it
        }
        try? podKeys.remove()
        status = nil
        podKey = nil
        isKept = false
        staysAfterRun = false
        agreed = []
    }

    private func apply(_ event: JSONValue) {
        guard var new = status, let state = event["state"]?.string.flatMap(Status.State.init) else { return }
        if new.state != .ending { new.state = state }
        if let step = event["step"]?.string.flatMap(Status.Step.init) { new.step = step }
        if let gpu = event["gpu"]?.string { new.gpu = gpu }
        if let model = event["model"]?.string { new.model = model }
        new.unusedUntil = event["left"]?.double.map { Date.now + $0 }
        if let pod = event["pod"]?.string { new.pod = pod }
        if let price = event["price"]?.double { new.price = price }
        if let limit = event["limit"]?.double { new.limit = limit }
        if let seconds = event["seconds"]?.double { new.since = Date.now - seconds }
        status = new
    }

    /// Deletes the pod. A running analysis goes on with the model on this Mac.
    func stop() {
        guard status != nil else { return }
        status?.state = .ending
        Task { await end() }
    }

    /// The person stopped the analysis, and may have said whether the pod should wait for the next one.
    func runWasStopped(keepingPod: Bool? = nil) {
        guard isUsedByRun else { return }
        if let keepingPod { staysAfterRun = keepingPod }
        if !staysAfterRun { stop() }
    }

    /// Deletes the pod and waits until that is done.
    func end() async {
        guard let watching else { return }
        while status != nil {
            status?.state = .ending
            await pod.cancel()  // more than once, because the engine may not have started yet
            try? await Task.sleep(for: .milliseconds(100))
        }
        await watching.value
        self.watching = nil
    }

    /// Before the app quits. The engine goes on deleting by itself if this takes longer.
    func endBeforeQuitting(deleting: Bool, within limit: Duration = .seconds(20)) async {
        guard status != nil else { return }
        if wouldOutliveApp, !deleting { return }  // the engine notices that the app is gone, and leaves the pod for the next launch
        let done = Task { await end() }
        let deadline = ContinuousClock.now + limit
        while self.status != nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        done.cancel()
    }

    /// What the engine notes down about the pod.
    private struct PodNote: Decodable {
        var id: String?, gpu: String?, model: String?, price: Double?, limit: Double?, created: Double?, state: String?
    }

    private var noteFile: URL? { model?.location.home.appending(path: "rented-pod.json") }

    /// At launch: goes on with a pod that was kept, and deletes any other.
    func pickUp() async {
        guard watching == nil, let noteFile, let data = try? Data(contentsOf: noteFile) else { return }
        guard let saved = try? podKeys.read(), !saved.isEmpty, let key = try? accountKey(), let note = try? JSONDecoder().decode(PodNote.self, from: data) else {
            return await deleteLeftover()
        }
        podKey = saved
        isKept = true
        staysAfterRun = true
        status = Status(state: note.state == "ready" ? .ready : .starting, gpu: note.gpu ?? "", pod: note.id, model: note.model, price: note.price ?? 0,
                        limit: note.limit ?? 0, since: note.created.map(Date.init(timeIntervalSince1970:)) ?? .now)
        watching = Task {
            await watch("resume", ["api_key": key, "pod_key": saved])
            watching = nil
        }
    }

    /// The engine keeps this note while a pod may exist. Finding it when nothing runs means that something ended badly.
    func deleteLeftover() async {
        guard let model, let noteFile, FileManager.default.fileExists(atPath: noteFile.path) else { return }
        do {
            var deleted = 0
            for try await event in try await model.launch(["remote", "stop"], on: tools, keys: ["api_key": accountKey()]) {
                if case .result(let r) = event { deleted = r["deleted"]?.int ?? 0 }
            }
            if deleted > 0 { model.notice = Notice(text: "A rented GPU was left over. It is deleted now.") }
        } catch {
            model.alert = AlertMessage(title: "A rented GPU may still be running", text: "\(AppModel.plain(error)) Open console.runpod.io, choose Pods, and delete any pod whose name starts with “comfy-output-org-”. It costs money until it is deleted.")
        }
    }

    /// The most pictures one image can send: four hands seen twice, two mouths, three faces if they may go, and the whole
    /// image if that may go: once for mistakes, once for how real it looks, and once more when something looks wrong. Then
    /// the main person goes too, to see whether the face fits.
    /// The numbers are those of the engine (pipeline.py), and its tests check that they agree.
    nonisolated static func closeUpsPerImage(withFaces: Bool, withWhole: Bool = false) -> Int { 4 * 2 + 2 + (withFaces ? 3 : 0) + (withWhole ? 4 : 0) }

    /// Roughly what a run costs. The pod exists for as long as the run takes: about 15 seconds per image for the whole
    /// picture on this Mac, 10 more to check the scene, or 5 in all when the pod does that too, and at worst 1.5 seconds more for each close-up. These are guesses.
    nonisolated static func estimate(images: Int, withFaces: Bool, withWhole: Bool = false, checksScene: Bool = false, price: Double, limit: Double) -> ClosedRange<Double> {
        let hourly = Double(images) / 3600 * price, here = checksScene && !withWhole ? 25.0 : 15
        let most = min(limit, hourly * (here + 1.5 * Double(closeUpsPerImage(withFaces: withFaces))))
        return min(most, hourly * (withWhole ? 5 : here))...most
    }

    /// Hours a run needs at the very least, when that is more than the limits leave. Then this Mac has to do the rest.
    nonisolated static func overrun(images: Int, withWhole: Bool, checksScene: Bool = false, price: Double, limit: Double, minutes: Double, used: Double) -> Double? {
        let needed = Double(images) * (withWhole ? 5 : checksScene ? 25 : 15) / 3600, left = max(0, min(minutes / 60, price > 0 ? limit / price : .infinity) - used)
        return needed > left ? needed : nil
    }

    nonisolated static func money(_ amount: Double) -> String {
        amount > 0 && amount < 0.01 ? "less than $0.01" : amount.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
    }
}
