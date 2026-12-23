import CryptoKit
import Foundation

/// The opt-in that sends close-ups to a GPU rented on Runpod (see docs/RENTED_GPU.md). One engine process looks after
/// the pod for as long as an analysis needs it, and deletes it when it is told to stop or when this app disappears.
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
        var price = 0.0
        var limit = 0.0
        var since = Date.now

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
        fileprivate let work: @MainActor () async -> Void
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
    @ObservationIgnored private var agreedFile: URL?
    @ObservationIgnored private var ending: (reason: String, cost: Double)?

    init(keys: any KeyStore) { self.keys = keys }

    var isOn: Bool { model?.setting("remote_enabled") == "1" }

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
        guard let model else { return }
        if !isOn || whyNot(images.count) != nil {
            if status == nil { tally = Tally(); explanation = whyNot(images.count) }
            Task { await work() }
            return
        }
        guard !isPreparing, question == nil else { return }
        isPreparing = true
        Task {
            await end()  // one from a run that has just finished
            tally = Tally()
            explanation = nil
            do {
                let offer = try await check()
                isPreparing = false
                question = Question(images: images, offer: offer, work: work)
            } catch {
                isPreparing = false
                explanation = "No GPU was rented. \(AppModel.plain(error))"
                model.alert = AlertMessage(title: "No GPU was rented", text: "\(AppModel.plain(error)) The images are analyzed on this Mac instead.")
                await work()
            }
        }
    }

    /// Why a run of this size stays on this Mac without a question.
    private func whyNot(_ count: Int) -> String? {
        guard let model else { return nil }
        let least = Int(model.setting("remote_min_images")) ?? 20
        if !keys.hasKey { return "There is no Runpod key yet." }
        if model.quickAnalysis { return "Quick analysis makes no close-ups, so there is nothing to send." }
        if count < least { return "This run has \(AppModel.count(count, "image")). A GPU is only rented for \(least.formatted()) or more, because it takes minutes to start." }
        return nil
    }

    /// Counts what the analysis reports about its close-ups.
    func note(_ event: JSONValue) {
        if event["kind"]?.string == "checked" { tally.add(event) }
    }

    func answer(_ question: Question, useGPU: Bool) {
        self.question = nil
        if !useGPU { explanation = "You chose to analyze this run on this Mac only." }
        Task {
            if useGPU { begin(question) }
            await question.work()
            await end()
            // Kept until now, because the analysis may still have been about to read it when the pod ended.
            if useGPU, let agreedFile {
                try? FileManager.default.removeItem(at: agreedFile)
                self.agreedFile = nil
            }
            if useGPU, let ending {
                let text = ending.reason == "stopped" ? "" : " \(ending.reason)"
                model?.notice?.text += "\(text) The rented GPU is deleted. It cost about \(Self.money(ending.cost))."
            }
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
            let new = SymmetricKey(size: .bits256).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
            let keys = ["api_key": try accountKey(), "pod_key": new]
            agreedFile = try model.writeIDs(question.images)
            podKey = new
            agreed = Set(question.images)
            status = Status(gpu: question.offer.gpu, price: question.offer.price, limit: Double(model.setting("remote_spend_limit")) ?? 0)
            watching = Task { await watch(keys) }
        } catch {
            explanation = "No GPU was rented. \(AppModel.plain(error))"
            model.alert = AlertMessage(title: "No GPU was rented", text: "\(AppModel.plain(error)) The images are analyzed on this Mac instead.")
        }
    }

    private func watch(_ keys: [String: String]) async {
        guard let model else { return }
        do {
            await model.finishWrites()
            for try await event in try await model.launch(["remote", "run"], on: pod, keys: keys) {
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
        if let ending {
            let reason = ending.reason == "stopped" ? "" : "\(ending.reason) "
            explanation = "\(reason)The pod is deleted. It cost about \(Self.money(ending.cost))."
        }
        status = nil
        podKey = nil
        agreed = []
    }

    private func apply(_ event: JSONValue) {
        guard var new = status, let state = event["state"]?.string.flatMap(Status.State.init) else { return }
        if new.state != .ending { new.state = state }
        if let step = event["step"]?.string.flatMap(Status.Step.init) { new.step = step }
        if let gpu = event["gpu"]?.string { new.gpu = gpu }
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
    func endBeforeQuitting(within limit: Duration = .seconds(20)) async {
        guard status != nil else { return }
        let done = Task { await end() }
        let deadline = ContinuousClock.now + limit
        while status != nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        done.cancel()
    }

    /// The engine keeps this note while a pod may exist. Finding it when nothing runs means that something ended badly.
    func deleteLeftover() async {
        guard let model, FileManager.default.fileExists(atPath: model.location.home.appending(path: "rented-pod.json").path) else { return }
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

    /// The most close-ups one image can send: four hands seen twice, two mouths, and three faces if they may go.
    /// The numbers are those of the engine (pipeline.py), and its tests check that they agree.
    nonisolated static func closeUpsPerImage(withFaces: Bool) -> Int { 4 * 2 + 2 + (withFaces ? 3 : 0) }

    /// Roughly what a run costs. The pod exists for as long as the run takes: about 15 seconds per image for the whole
    /// picture on this Mac, and at worst 1.5 seconds more for each close-up. Both are guesses until a real run is measured.
    nonisolated static func estimate(images: Int, withFaces: Bool, price: Double, limit: Double) -> ClosedRange<Double> {
        let hourly = Double(images) / 3600 * price
        let most = min(limit, hourly * (15 + 1.5 * Double(closeUpsPerImage(withFaces: withFaces))))
        return min(most, hourly * 15)...most
    }

    nonisolated static func money(_ amount: Double) -> String {
        amount > 0 && amount < 0.01 ? "less than $0.01" : amount.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
    }
}
