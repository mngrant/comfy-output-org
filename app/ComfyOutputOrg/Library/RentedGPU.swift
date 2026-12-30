import AppKit
import CryptoKit

/// The opt-in that sends close-ups to GPUs rented on Runpod (see docs/RENTED_GPU.md). One engine process looks after
/// each pod. Usually there is one, and up to four for a large queue. When a run ends, the first pod waits a while for the next one, also while this app is closed, unless the person
/// has chosen to have it deleted. The others go as soon as nothing is left for them.
@MainActor @Observable
final class RentedGPU {
    struct Status: Equatable {
        enum State: String, CaseIterable {
            case starting, ready, ending
            var text: String { self == .ending ? "being deleted" : rawValue }
        }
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
        /// The longest it may stay, in seconds. Nil until the engine has said so.
        var longest: Double?

        /// When its time or its money is used up, whichever is first.
        var ends: Date { since + min(longest ?? .infinity, price > 0 ? limit / price * 3600 : .infinity) }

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
        /// The limits from Settings.
        var terms = Terms(minutes: 0, spend: 0)
        /// Enough for this run, when those limits are not. For this one pod, if the person says so.
        var enough: Terms?
        /// How many GPUs the person can choose.
        var choice = Choice()
        var plans: [Plan] { choice.plans }
        /// Only about more GPUs for images that the person has agreed to send already.
        var isAdding = false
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

    /// Everything that exists or is about to, the one that can stay for the next run first.
    private(set) var pods: [RentedPod] = []
    /// Set while a pod exists or is about to. With several, about the first of them.
    var status: Status? { pods.first?.status }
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

    /// The person agreed to this: when the pod's time is up and images still wait, another one is rented on these terms. Once.
    private(set) var next: Terms?
    /// The last pod of this run used up its time or money.
    private(set) var isTimeUp = false
    private(set) var pace = Pace()
    /// What the engine measured in this run.
    private(set) var speed: Speed?
    /// How the pods of this run that are gone have ended.
    @ObservationIgnored private var endings: [(reason: String, cost: Double)] = []

    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private let keys: any KeyStore
    @ObservationIgnored private let tools = EngineClient()
    /// For pods that are rented later in this run. The analysis gets them at its start, so it needn't start again then.
    @ObservationIgnored private var spareKeys: [String] = []
    /// What the running analysis got.
    @ObservationIgnored private var givenKeys: Set<String> = []
    /// The first pod's own key, only while that pod may be picked up by the next launch.
    @ObservationIgnored private let podKeys: any KeyStore
    /// The first pod can wait for the next launch when the app quits.
    private(set) var isKept = false
    /// The first pod stays when this run ends. The person can also decide that when stopping.
    private var staysAfterRun = false
    /// From the answer to the question until the run has ended.
    private(set) var runIsOpen = false
    @ObservationIgnored private var agreedFile: URL?

    init(keys: any KeyStore, podKeys: any KeyStore) {
        self.keys = keys
        self.podKeys = podKeys
    }

    var isOn: Bool { model?.setting("remote_enabled") == "1" }
    var sendsWholeImages: Bool { model?.setting("remote_whole") == "1" }
    var sendsFaces: Bool { sendsWholeImages || model?.setting("remote_faces") == "1" }
    /// Runs with a rented GPU leave the models on this Mac off. What only they can do waits, and so does the queue without a GPU.
    /// Not while this Mac goes on because nobody uses it.
    var keepsMacFree: Bool { isOn && sendsWholeImages && model?.setting("remote_only") == "1" }
    /// What the person chose, also while nobody uses this Mac.
    var wantsMacFree: Bool { keepsMacFree || isFillingIn }
    /// This Mac was to be kept free, but no GPU is there and nobody uses it, so it goes on by itself. The engine sees any
    /// value but "1" as leave to use this Mac.
    var isFillingIn: Bool { isOn && sendsWholeImages && model?.setting("remote_only") == Self.idle }
    private static let idle = "idle"
    /// How long the keyboard and mouse have been still. Replaced in tests.
    @ObservationIgnored var stillFor: () -> Double = { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) }
    /// Seconds until this Mac counts as unused.
    static let unusedAfter = 15 * 60.0
    /// Why the person can't choose that now.
    var whyNotFree: String? {
        if !sendsWholeImages { return "This needs “Send whole images too” in Settings > Rented GPU. Without it, this Mac has to look at every image." }
        return model?.queueIsOpen == true && !runIsOpen ? "This run doesn’t use a rented GPU, so this Mac has to do it." : nil
    }
    /// The queue stands still, because this Mac is kept free.
    var isHolding: Bool {
        guard keepsMacFree, runIsOpen, let model, model.queueIsOpen, model.job?.isStopping == false else { return false }
        return readyCount == 0 ? !model.queue.isEmpty || model.opened != nil : !model.queue.isEmpty && waitingForPod == 0 && model.opened == nil
    }

    /// Can be changed at any time. The running analysis notices within a moment.
    func keepMacFree(_ on: Bool) {
        if !on { model?.queueProvisional() }
        model?.setSetting("remote_only", on ? "1" : "0")
        model?.log.note("keep_mac_free", ["on": .flag(on), "run": .flag(runIsOpen), "gpus": .count(readyCount)])
    }

    /// An idle time never outlasts the run or the launch in which it began.
    func forgetIdle() { if model?.setting("remote_only") == Self.idle { model?.setSetting("remote_only", "1") } }

    /// Lets this Mac go on with a queue that waits while nobody is here, and takes that back when someone is or a GPU is there.
    private func minds(idleFor seconds: Double) {
        guard let model else { return }
        if isFillingIn, !pods.isEmpty || seconds < 30 {
            forgetIdle()
            model.log.note("mac_free_again", ["gpu": .flag(!pods.isEmpty)])
        } else if isHolding, pods.isEmpty, !isPreparing, question == nil, seconds >= Self.unusedAfter, model.setting("app_mac_when_idle") == "1" {
            model.queueProvisional()
            model.setSetting("remote_only", Self.idle)
            model.log.note("mac_fills_in", ["waiting": .count(model.queue.count)])
        }
    }

    // MARK: While a run goes on

    /// How often the app looks after a run. Shorter in tests.
    @ObservationIgnored var beat = Duration.seconds(10)
    /// After a GPU that was agreed to in advance couldn't be rented.
    @ObservationIgnored var retryPause = 120.0
    /// The person's yes to another GPU, which couldn't be had yet.
    private(set) var retry: (terms: Terms, images: Set<Int64>, last: Date)?
    /// The queue began to stand still.
    private(set) var holdingSince: Date?
    @ObservationIgnored private var heldFor = 0.0

    private func lookAfterRun() async {
        var beats = 0
        while !Task.isCancelled {
            minds(idleFor: stillFor())
            model?.reviveIfStuck()
            if isHolding, holdingSince == nil {
                holdingSince = .now
                model?.log.note("waits", ["for_gpu": .flag(readyCount == 0), "waiting": .count(model?.queue.count ?? 0), "starting": .flag(!pods.isEmpty)])
                if pods.isEmpty, !ComfyOutputOrgApp.isTesting { NSApp.requestUserAttention(.informationalRequest) }
            } else if !isHolding, let since = holdingSince {
                heldFor += Date.now.timeIntervalSince(since)
                holdingSince = nil
                model?.log.note("goes_on", ["after": .seconds(Date.now.timeIntervalSince(since)), "gpus": .count(readyCount), "mac": .flag(!keepsMacFree)])
            }
            if let retry, pods.isEmpty, !isPreparing, question == nil, Date.now.timeIntervalSince(retry.last) >= retryPause { await rentNext(retry.terms, for: retry.images) }
            if beats % 30 == 0 { noteProgress() }  // every five minutes
            beats += 1
            try? await Task.sleep(for: beat)
        }
    }

    private func noteProgress() {
        guard let model, let job = model.job, job.isAnalysis else { return }
        model.log.note("progress", ["done": .count(job.done), "waiting": .count(model.queue.count), "gpus": .count(readyCount), "starting": .count(pods.count - readyCount),
                                    "pace": .seconds(isUsedByRun ? gpuPace.seconds : macPace(at: .now)), "left": .seconds(timeLeft()), "downloading": .count(model.arrivingCount),
                                    "here_ahead": .count(model.readyAhead), "waits": .flag(isHolding), "mac_free": .flag(keepsMacFree)])
    }

    /// Something went wrong with a GPU while others go on. Shown until it is dismissed.
    var trouble: String?

    /// What happens to a run when no GPU can be rented for it.
    private var otherwise: String { keepsMacFree ? "Nothing was started, because this Mac is kept free." : "The images are analyzed on this Mac instead." }

    /// This image was agreed to in this run and waits again.
    func putBack(_ id: Int64) {
        guard runIsOpen, let agreedFile else { return }
        agreed.insert(id)
        try? AppModel.write(Array(agreed), to: agreedFile)
    }

    /// How long an unused pod waits for the next run.
    var keepMinutes: Int { Int(model?.setting("remote_keep_minutes") ?? "") ?? 0 }
    /// From before the question until the run has ended. What may be sent must not change in between.
    var isBusy: Bool { isPreparing || question != nil || runIsOpen }
    /// There is a pod, and no run is using it.
    var isWaiting: Bool { status?.state == .ready && !runIsOpen }
    /// Stopping the analysis now raises the question of what happens to the pod.
    var isUsedByRun: Bool { runIsOpen && pods.contains(where: \.isUsable) }
    /// The one that can stay.
    private var first: RentedPod? { pods.first { $0.place == 1 } }
    /// Quitting now would leave a pod on that costs money.
    var wouldOutliveApp: Bool { isKept && first?.isUsable == true }
    var readyCount: Int { pods.count { $0.status.state == .ready } }
    /// The most that everything rented now can cost.
    var limit: Double { pods.reduce(0) { $0 + $1.status.limit } }
    /// When the last of them has to go.
    var ends: Date? { pods.map(\.status.ends).max() }
    func cost(at now: Date) -> Double { pods.reduce(0) { $0 + $1.status.cost(at: now) } }
    /// How long the pod really waits: the engine takes the longer of the two times.
    var waitMinutes: Int { max(keepMinutes, Int(model?.setting("remote_idle_minutes") ?? "") ?? 0) }

    /// The pod that is there can also take the next run.
    private var canReuse: Bool {
        guard let status = first?.status, staysAfterRun, status.state != .ending else { return false }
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
        if !runIsOpen { isFromCloud = model?.cloudOnly(images).isEmpty == false }
        planned = images.count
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
            question = about(status, notAgreed, nil)
        } else {
            ask(about: notAgreed, nil)
        }
    }

    private var usualTerms: Terms { Terms(minutes: Double(model?.setting("remote_max_minutes") ?? "") ?? 0, spend: Double(model?.setting("remote_spend_limit") ?? "") ?? 0) }

    private func terms(of status: Status) -> Terms { Terms(minutes: status.longest.map { $0 / 60 } ?? usualTerms.minutes, spend: status.limit) }

    /// About the pod that is there already.
    private func about(_ status: Status, _ images: [Int64], _ work: (@MainActor () async -> Void)?) -> Question {
        var question = Question(images: images, offer: Offer(gpu: status.gpu, price: status.price), isRunning: true, used: hours(status), terms: terms(of: status), work: work)
        if work != nil { question.choice = plans(images.count, having: 1, price: status.price) }  // while a run goes on, more GPUs are a question of their own
        return question
    }

    /// Seconds per image with the rented GPUs that are there, or one: measured in this run or an earlier one, or else a guess.
    var gpuPace: (seconds: Double, isMeasured: Bool) { gpuPace(at: .now) }

    /// Seconds per image of what works right now. Nil before enough was seen.
    func measuredPace(at now: Date = .now) -> Double? { pace.seconds(on: isUsedByRun && readyCount > 0 ? .gpus(readyCount) : .mac, at: now) }

    /// The time left is worked out from numbers that weren't measured in this run.
    var isRoughGuess: Bool { measuredPace() == nil }

    private func gpuPace(at now: Date) -> (seconds: Double, isMeasured: Bool) {
        let count = max(1, readyCount)
        if let measured = pace.seconds(on: .gpus(count), at: now) { return (measured, true) }
        if count == 1, let saved { return (saved, true) }
        let known = knownSpeed(at: now)
        return (known.speed.pace(with: count), known.isMeasured)
    }

    /// Images of this run have to be downloaded first. That is often what takes longest, so it is measured apart.
    private(set) var isFromCloud = false
    /// For the activity log.
    @ObservationIgnored private var planned = 0

    /// With one GPU, from an earlier run.
    private var saved: Double? { Double(model?.setting(paceKey) ?? "").flatMap { $0 > 0 ? $0 : nil } }

    /// What decides how many GPUs are worth it.
    private func knownSpeed(at now: Date = .now) -> (speed: Speed, isMeasured: Bool) {
        let count = max(1, readyCount), measured = pace.seconds(on: .gpus(count), at: now)
        if sendsWholeImages, let speed { return (measured.map { speed.seeing($0, with: count) } ?? speed, true) }
        if sendsWholeImages, let speed = Speed(model?.setting(speedKey) ?? "") { return (speed, true) }
        let one = measured.map { $0 * Double(count) } ?? saved
        let usual = Self.usualPace(withWhole: sendsWholeImages, checksScene: model?.checksScene ?? false)
        if isFromCloud, one == nil {  // what was measured without downloads is only a part of it
            let known = sendsWholeImages ? Speed(model?.setting("app_gpu_speed_whole") ?? "") : nil
            return (Speed(gpu: known?.gpu ?? usual, mac: known?.mac ?? usual, other: max(known?.other ?? 0, Self.usualCloudPace)), false)
        }
        // Whether this Mac or the GPU takes that long was never measured, and a second GPU must not be a gamble.
        return (Speed(gpu: one ?? usual, mac: one ?? usual), false)
    }

    var isSpeedMeasured: Bool { knownSpeed().isMeasured }

    private var speedKey: String { "app_gpu_speed_whole" + (isFromCloud ? "_cloud" : "") }

    private func plans(_ images: Int, having: Int, price: Double) -> Choice {
        let known = knownSpeed(), now = Date.now
        let starting = having == 0 || readyCount > 0 ? 0 : pods.filter(\.isUsable).map { start($0.status, at: now) }.min() ?? 0
        return Self.plans(images: images, having: having, starting: starting, price: price, isMeasured: known.isMeasured, sendsWhole: sendsWholeImages, speed: known.speed)
    }

    /// Kept for the question before the next run.
    private var paceKey: String { (sendsWholeImages ? "app_gpu_pace_whole" : "app_gpu_pace") + (isFromCloud ? "_cloud" : "") }

    private func macPace(at now: Date) -> Double { pace.seconds(on: .mac, at: now) ?? (model?.checksScene == true ? 24 : 14) }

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
                question = about(status, images, work)
                return
            }
            do {
                let offer = try await check()
                isPreparing = false
                let pace = gpuPace, usual = usualTerms
                let enough = Double(images.count) * pace.seconds + Self.startTime > usual.seconds(at: offer.price)
                    ? Self.terms(images: images.count, pace: pace.seconds, isMeasured: pace.isMeasured, price: offer.price) : nil
                question = Question(images: images, offer: offer, terms: usual,
                                    enough: enough.flatMap { $0.seconds(at: offer.price) > usual.seconds(at: offer.price) ? $0 : nil }, choice: plans(images.count, having: 0, price: offer.price), work: work)
            } catch {
                isPreparing = false
                explanation = "No GPU was rented. \(AppModel.plain(error))"
                model.log.note("gpu_price_failed", ["why": .reason(AppModel.plain(error))])
                model.alert = AlertMessage(title: "No GPU was rented", text: "\(AppModel.plain(error)) \(otherwise)")
                if let work, !keepsMacFree { await run(work) }
            }
        }
    }

    /// Why a run of this size stays on this Mac without a question.
    private func whyNot(_ count: Int) -> String? {
        guard let model else { return nil }
        let least = Int(model.setting("remote_min_images")) ?? 20
        if !keys.hasKey { return "There is no Runpod key yet." }
        if model.quickAnalysis { return "Quick analysis always stays on this Mac." }
        if count < least, !canReuse, !keepsMacFree { return "This run has \(AppModel.count(count, "image")). A GPU is only rented for \(least.formatted()) or more, because it takes minutes to start." }
        return nil
    }

    /// Counts what the analysis reports about its close-ups.
    func note(_ event: JSONValue) {
        if event["kind"]?.string == "checked" { tally.add(event) }
        if event["kind"]?.string == "speed", let gpu = event["gpu"]?.double, let mac = event["mac"]?.double, gpu > 0 { speed = Speed(gpu: gpu, mac: mac) }
        if event["kind"]?.string == "open", event["rest"]?.bool == true {
            pace.restart()  // only a part of an image
        } else if event["kind"]?.string == "open" {
            pace.open(on: isUsedByRun && readyCount > 0 ? .gpus(readyCount) : .mac)
            dropUnneeded(opening: event["image_id"]?.int.map(Int64.init))
        }
    }

    /// `longer` takes the time that the question found to be enough, instead of the limits from Settings. With a `plan` for
    /// more GPUs than there are, its limits count for each new one.
    func answer(_ question: Question, useGPU: Bool, longer: Bool = false, plan: Plan? = nil) {
        self.question = nil
        retry = nil
        model?.log.note("gpu_answer", ["yes": .flag(useGPU), "adding": .flag(question.isAdding), "images": .count(question.images.count), "gpus": plan.map { .count($0.gpus) },
                                       "minutes": plan.map { .number($0.terms.minutes) } ?? .number((longer ? question.enough : question.terms)?.minutes ?? 0),
                                       "estimate": .seconds(plan?.seconds), "measured": .flag(isSpeedMeasured), "from_icloud": .flag(isFromCloud)])
        let more = plan.flatMap { $0.gpus > 1 && $0.new > 0 ? $0 : nil }
        let terms = longer ? question.enough : question.isRunning ? nil : more?.terms
        guard let work = question.work else {
            if useGPU, question.isAdding { if let more, isUsedByRun, runGoesOn { rentMore(more, question.offer) } }
            else if useGPU { join(question, terms, more) }
            return
        }
        if !useGPU { explanation = "You chose to analyze this run on this Mac only." }
        Task {
            if useGPU { begin(question, terms, more) }
            if useGPU, wantsMacFree, pods.isEmpty { return forgetRun() }
            await run(work)
        }
    }

    /// No GPU could be rented, and this Mac isn't to be used.
    private func forgetRun() {
        runIsOpen = false
        agreed = []
        if let agreedFile { try? FileManager.default.removeItem(at: agreedFile) }
        agreedFile = nil
        if model?.alert == nil { model?.notice = Notice(text: "\(explanation ?? "No GPU was rented.") \(otherwise)", isProblem: true) }
    }

    /// The running analysis goes on with the GPU, for the images that were asked about and still wait.
    private func join(_ question: Question, _ terms: Terms?, _ more: Plan?) {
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
        begin(Question(images: images, offer: question.offer, isRunning: question.isRunning, work: nil), terms, more)
        if let old, old != agreedFile { try? FileManager.default.removeItem(at: old) }
        if isUsedByRun { model.switchToRentedGPU() }
    }

    /// Does the work, then decides what happens to the pod. The analysis may get one only while it runs.
    private func run(_ work: @MainActor () async -> Void) async {
        pace.restart()
        endings = []
        speed = nil
        isTimeUp = false
        trouble = nil
        heldFor = 0
        let start = Date.now, images = planned, minder = Task { await lookAfterRun() }
        model?.log.note("run_start", ["images": .count(images), "gpus": .count(pods.count), "from_icloud": .flag(isFromCloud), "mac_free": .flag(keepsMacFree), "scene": .flag(model?.checksScene ?? false)])
        await work()
        minder.cancel()
        if let since = holdingSince { heldFor += Date.now.timeIntervalSince(since) }
        holdingSince = nil
        retry = nil
        forgetIdle()
        model?.log.note("run_end", ["images": .count(images), "graded": .count(model?.runDone.count ?? 0), "left": .count(model?.stillWaiting.count ?? 0), "took": .seconds(Date.now.timeIntervalSince(start)),
                                    "stood_still": .seconds(heldFor), "gpu_cost": .number((endings.reduce(0) { $0 + $1.cost } * 100).rounded() / 100), "problem": .flag(model?.alert != nil)])
        isTimeUp = false
        guard runIsOpen else { return }
        defer { runIsOpen = false; next = nil }
        if let model {
            if let measured = pace.seconds(on: .gpu) { model.setSetting(paceKey, String(format: "%.1f", locale: Locale(identifier: "en_US"), measured)) }
            if sendsWholeImages, speed != nil { model.setSetting(speedKey, knownSpeed().speed.text) }
        }
        agreed = []
        let stays = staysAfterRun && first?.isUsable == true
        await end(onlyOthers: stays)
        // Kept until now, because the analysis may still have been about to read it when the pod ended.
        if let agreedFile {
            try? FileManager.default.removeItem(at: agreedFile)
            self.agreedFile = nil
        }
        let total = endings.reduce(0) { $0 + $1.cost }
        if stays {
            model?.notice?.text += (endings.isEmpty ? "" : " \(endings.count == 1 ? "Another rented GPU is" : "\(endings.count) other rented GPUs are") deleted. \(endings.count == 1 ? "It" : "They") cost about \(Self.money(total)).")
                + " The rented GPU waits up to \(AppModel.count(waitMinutes, "minute")) for the next run."
        } else if let last = endings.last {
            let text = last.reason == "stopped" ? "" : " \(last.reason)"
            model?.notice?.text += endings.count > 1 ? "\(text) The \(endings.count) rented GPUs are deleted. They cost about \(Self.money(total)) in all."
                : "\(text) The rented GPU is deleted. It cost about \(Self.money(last.cost))."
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
        guard let agreedFile, !pods.isEmpty || wantsMacFree && runIsOpen else { return [] }
        return ["--remote", agreedFile.path]
    }

    /// The analysis gets the pods' own keys, never the Runpod key.
    var analyzeKeys: [String: String] {
        let keys = pods.map(\.key) + spareKeys
        givenKeys = Set(keys)
        return ["pod_key": keys.joined(separator: " ")]
    }

    private static func newKey() -> String { SymmetricKey(size: .bits256).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() } }

    private func begin(_ question: Question, _ terms: Terms? = nil, _ more: Plan? = nil) {
        guard let model else { return }
        next = nil
        retry = nil
        isTimeUp = false
        givenKeys = []
        spareKeys = (0..<2 * RentedPod.most).map { _ in Self.newKey() }
        do {
            if question.isRunning {
                guard status != nil else {
                    explanation = "The rented GPU was gone before this run started."
                    return
                }
                agreedFile = try model.writeIDs(question.images)
                agreed = Set(question.images)
                staysAfterRun = keepMinutes > 0
                runIsOpen = true
                if let more { rentMore(more, question.offer) }
                return
            }
            _ = try accountKey()
            agreedFile = try model.writeIDs(question.images)
            agreed = Set(question.images)
            runIsOpen = true
            staysAfterRun = keepMinutes > 0
            try rent(question.offer, terms)
            if let more { for _ in 1..<more.gpus { try rent(question.offer, more.terms) } }
        } catch {
            explanation = "No GPU was rented. \(AppModel.plain(error))"
            model.log.note("gpu_failed", ["why": .reason(AppModel.plain(error))])
            model.alert = AlertMessage(title: "No GPU was rented", text: "\(AppModel.plain(error)) \(otherwise)")
        }
    }

    /// Starts one pod in the first free place. Without `terms`, the limits from Settings count.
    private func rent(_ offer: Offer, _ terms: Terms?) throws {
        guard let place = (1...RentedPod.most).first(where: { place in !pods.contains { $0.place == place } }) else { return }
        let new = spareKeys.isEmpty ? Self.newKey() : spareKeys.removeFirst(), limits = terms ?? usualTerms
        let keys = ["api_key": try accountKey(), "pod_key": new]
        if place == 1 { isKept = keepMinutes > 0 && (try? podKeys.save(new)) != nil }  // without its key, nobody could use it again
        let pod = RentedPod(place: place, key: new, status: Status(gpu: offer.gpu, price: offer.price, limit: limits.spend, longest: limits.minutes * 60))
        pods = (pods + [pod]).sorted { $0.place < $1.place }
        model?.log.note("gpu_rent", ["place": .count(place), "minutes": .number(limits.minutes), "most": .number(limits.spend), "price": .number(offer.price)])
        let own = terms.map { ["--minutes", String(Int($0.minutes)), "--spend", String(format: "%.2f", locale: Locale(identifier: "en_US"), $0.spend)] } ?? []
        pod.watching = Task { await watch(pod, ["run"] + (place > 1 ? ["--place", String(place)] : []) + own, keys) }
    }

    /// More pods beside the ones that are there. The analysis knows their keys already, unless very many were rented.
    private func rentMore(_ plan: Plan, _ offer: Offer) {
        do {
            for _ in 0..<plan.new { try rent(offer, plan.terms) }
        } catch {
            notRented(error)
        }
        if !givenKeys.isEmpty, !givenKeys.isSuperset(of: pods.map(\.key)) { model?.switchToRentedGPU() }
    }

    /// Asking for one more GPU never ends without a word.
    private func notRented(_ error: any Error) {
        let why = AppModel.plain(error)
        trouble = "No other GPU was rented. \(why)"
        model?.log.note("gpu_add_failed", ["why": .reason(why)])
        model?.alert = AlertMessage(title: "No other GPU was rented", text: why)
    }

    private func watch(_ pod: RentedPod, _ action: [String], _ keys: [String: String]) async {
        guard let model else { return }
        var metLimit = false, ending: (reason: String, cost: Double)?, problem: String?
        let asked = Date.now
        do {
            await model.finishWrites()
            for try await event in try await model.launch(["remote"] + action, on: pod.engine, keys: keys) {
                switch event {
                case .remote(let e): apply(e, to: pod)
                case .result(let r):
                    ending = (r["ended"]?.string ?? "stopped", r["cost"]?.double ?? 0)
                    metLimit = r["limit"]?.bool == true
                default: break
                }
            }
        } catch {
            problem = AppModel.plain(error)
        }
        // When the engine broke, its note is still there. Also after a stop: an engine that breaks while it is stopping
        // looks as if it had stopped as asked.
        await deleteLeftover(in: pod.place)
        pods.removeAll { $0 === pod }
        model.log.note("gpu_end", ["place": .count(pod.place), "after": .seconds(Date.now.timeIntervalSince(asked)), "was_ready": .flag(pod.wasReady), "limit": .flag(metLimit), "cost": ending.map { .number($0.cost) },
                                   "why": problem.map { .reason($0) } ?? ending.map { .reason($0.reason) }, "problem": .flag(problem != nil), "others": .count(pods.count)])
        if let ending, ending.reason != "none" { endings.append(ending) }
        if pod.place == 1 {
            try? podKeys.remove()
            isKept = false
            staysAfterRun = false
        }
        let reason = ending.map { $0.reason == "stopped" ? "" : "\($0.reason) " } ?? ""
        guard pods.isEmpty else {  // the others go on
            let rest = pods.count == 1 ? "One is still there." : "\(pods.count) are still there."
            if let problem {
                explanation = "One of the rented GPUs had a problem. \(problem) \(rest)"
                trouble = pod.wasReady ? explanation : "Another GPU couldn’t be started. \(problem) \(rest)"
                if !pod.wasReady { model.alert = AlertMessage(title: "The other GPU couldn’t be started", text: "\(problem) \(rest)") }  // the person asked for it a moment ago
            } else if let ending { explanation = "\(reason)One rented GPU is deleted. It cost about \(Self.money(ending.cost)). \(rest)" }
            return
        }
        if let problem {
            model.alert = AlertMessage(title: "The rented GPU had a problem", text: "\(problem) \(keepsMacFree && runIsOpen ? "The queue waits, because this Mac is kept free." : "Close-ups are checked on this Mac.")")
            explanation = "The rented GPU had a problem. \(problem)"
        }
        if let ending, ending.reason != "none" {
            explanation = "\(reason)The pod is deleted. It cost about \(Self.money(ending.cost))."
            if !runIsOpen, let explanation { model.notice = Notice(text: explanation) }  // otherwise the run's own notice says it
        }
        let left = agreed, terms = next
        agreed = []
        next = nil
        if let ending, problem == nil, !metLimit, !["stopped", "kept", "none"].contains(ending.reason), runIsOpen, runGoesOn {  // earlier than the person agreed to, so they have to hear of it
            model.alert = AlertMessage(title: "The rented GPU is gone before the queue is done",
                                       text: "\(ending.reason) \(AppModel.count(model.queue.count, "image")) still \(model.queue.count == 1 ? "waits" : "wait"). \(keepsMacFree ? "The queue waits, because this Mac is kept free." : "This Mac goes on with them.") You can rent another GPU for the rest.")
        }
        guard metLimit, runIsOpen, runGoesOn else { return }
        isTimeUp = true
        if let terms { Task { await rentNext(terms, for: left) } }
    }

    // MARK: Several pods

    /// While a run uses a rented GPU, the person always sees that there could be more, even if that can't be right now.
    var showsAdd: Bool { isUsedByRun && runGoesOn }

    /// Why no other GPU can be added right now.
    var whyNotAdd: String? {
        if !isOn || !hasKey { return "Renting GPUs is turned off in Settings." }
        if pods.count >= RentedPod.most { return "\(RentedPod.most) GPUs are the most that can work side by side." }
        if !sendsWholeImages { return "More GPUs only help with “Send whole images too” in Settings, because this Mac looks at the whole images otherwise." }
        if next != nil { return "Another GPU is already planned for when this one’s time is up." }
        if waitingForPod == 0 { return "No other image waits that may be sent." }
        return isPreparing || question != nil ? "One moment…" : nil
    }

    var canAdd: Bool { showsAdd && whyNotAdd == nil }

    /// Asks how many more, for the images that may be sent already.
    func offerMore() {
        model?.log.note("gpu_add", ["possible": .flag(canAdd), "gpus": .count(pods.count), "waiting": .count(waitingForPod)])
        guard canAdd else { return }
        isPreparing = true
        trouble = nil
        Task {
            defer { isPreparing = false }
            do {
                let offer = try await check(), images = (model?.queue ?? []).filter(agreed.contains)
                guard isUsedByRun, runGoesOn else {
                    model?.notice = Notice(text: "No other GPU was rented, because the queue or the rental ended meanwhile.")
                    return
                }
                guard question == nil else { return }
                var choice = plans(images.count, having: pods.count, price: offer.price)
                choice.plans.removeFirst()  // as many as there are
                guard !images.isEmpty, !choice.plans.isEmpty else {
                    model?.notice = Notice(text: "No other GPU was rented, because nothing is left for it.")
                    return
                }
                question = Question(images: images, offer: offer, isRunning: true, choice: choice, isAdding: true, work: nil)
            } catch {
                notRented(error)
            }
        }
    }

    /// Deletes the pods beside the first as soon as nothing is left for them, or when the queue ends before they are ready.
    private func dropUnneeded(opening image: Int64?) {
        let others = pods.filter { $0 !== pods.first && $0.isUsable }
        guard runIsOpen, !others.isEmpty else { return }
        let waiting = model?.queue.count { agreed.contains($0) && $0 != image } ?? 0, now = Date.now
        for pod in others {
            let toStart = max(60, Self.startTime / 2 - now.timeIntervalSince(pod.status.since))
            if waiting == 0 || pod.status.state == .starting && readyCount > 0 && Double(waiting) * gpuPace(at: now).seconds < toStart { stop(pod) }
        }
    }

    /// Deletes this one. The others go on.
    func stop(_ pod: RentedPod) {
        guard pod.isUsable else { return }
        pod.status.state = .ending
        Task { await end(pod) }
    }

    // MARK: When the pod's time is not enough

    /// The analysis is still on its way through the queue.
    private var runGoesOn: Bool { model?.queueIsOpen == true && model?.job?.isStopping == false && model?.queue.isEmpty == false }

    /// Fewer images than this are done before another pod has started.
    private var worthwhile: Int { max(1, Int(model?.setting("remote_min_images") ?? "") ?? 20) }

    /// Until this pod is ready.
    private func start(_ status: Status, at now: Date) -> Double {
        status.state == .starting ? max(0, Self.startTime - now.timeIntervalSince(status.since)) : 0
    }

    /// What the pods can still do. While one starts, it does nothing yet.
    private func capacity(at now: Date) -> Int {
        let each = gpuPace(at: now).seconds * Double(max(1, readyCount))  // seconds per image of one of them
        return Int(max(0, min(1e6, pods.filter(\.isUsable).reduce(0) { $0 + max(0, $1.status.ends.timeIntervalSince(now) - start($1.status, at: now)) / each })))
    }

    private var waitingForPod: Int { model?.queue.count { agreed.contains($0) } ?? 0 }

    /// Nil when the queue will be done in time, or no pod is involved.
    func outlook(at now: Date = .now) -> Outlook? {
        guard let model, runGoesOn, !isPreparing, question == nil else { return nil }
        if let next, status != nil { return .planned(next) }
        guard let status else { return isTimeUp && isOn && hasKey ? .timeUp(images: model.queue.count) : nil }
        guard isUsedByRun else { return nil }
        let waiting = waitingForPod, short = waiting - capacity(at: now)
        guard short >= (keepsMacFree ? 1 : max(worthwhile, waiting / 20)) else { return nil }
        let pace = gpuPace(at: now), one = readyCount > 1 ? knownSpeed(at: now).speed.pace(with: 1) : pace.seconds  // one follows, however many there are
        return .short(images: short, Self.terms(images: short, pace: one, isMeasured: pace.isMeasured, price: status.price))
    }

    /// With this Mac kept free: how many images will still wait when the rented GPUs have to go. Nobody does those then.
    func uncovered(at now: Date = .now) -> Int? {
        guard keepsMacFree, isUsedByRun, runGoesOn, next == nil else { return nil }
        let short = waitingForPod - capacity(at: now)
        return short > 0 ? short : nil
    }

    /// Roughly how long the rest of the queue takes, with what this Mac has to do after the pod is gone. With this Mac kept
    /// free, only what the rented GPUs can do in their time: see `uncovered`.
    func timeLeft(at now: Date = .now) -> Double? {
        guard let model, runGoesOn else { return nil }
        let count = model.queue.count, mac = macPace(at: now)
        guard isUsedByRun else { return isHolding ? nil : Double(count) * mac }
        let gpu = gpuPace(at: now).seconds, waiting = waitingForPod, inTime = min(waiting, capacity(at: now)), late = waiting - inTime
        let start = pods.filter(\.isUsable).map { start($0.status, at: now) }.min() ?? 0
        if keepsMacFree { return start + Double(inTime) * gpu + (late > 0 && next != nil ? Self.startTime + Double(late) * gpu : 0) }
        return start + Double(inTime) * gpu + (late > 0 && next != nil ? Self.startTime + Double(late) * gpu : Double(late) * mac) + Double(count - waiting) * mac
    }

    /// The person's yes to another pod, with the amount that was shown.
    func rentAnother(_ terms: Terms) {
        guard isUsedByRun else { return }
        next = terms
    }

    func dontRentAnother() { next = nil; retry = nil }

    /// The one pod that the person agreed to in advance, for the images they had agreed to send. This Mac goes on meanwhile.
    private func rentNext(_ terms: Terms, for agreed: Set<Int64>) async {
        guard let model, !isPreparing, question == nil else { return }
        func images() -> [Int64] { model.queue.filter(agreed.contains) }
        guard images().count >= (keepsMacFree ? 1 : worthwhile) else {
            isTimeUp = false
            retry = nil
            explanation = "No other GPU was rented, because this Mac does the few images that are left sooner."
            return
        }
        isPreparing = true
        defer { isPreparing = false }
        do {
            let offer = try await check(), left = images()
            guard runIsOpen, runGoesOn, status == nil, !left.isEmpty else { return }
            retry = nil
            let old = agreedFile
            begin(Question(images: left, offer: offer, work: nil), terms)
            if let old, old != agreedFile { try? FileManager.default.removeItem(at: old) }
            if isUsedByRun { model.switchToRentedGPU() }
        } catch {
            let why = AppModel.plain(error)
            if retry == nil { model.log.note("gpu_next_failed", ["why": .reason(why)]) }
            retry = (terms, agreed, .now)
            explanation = "No other GPU was rented. \(why)"
        }
    }

    private func apply(_ event: JSONValue, to pod: RentedPod) {
        var new = pod.status
        guard let state = event["state"]?.string.flatMap(Status.State.init) else { return }
        if new.state != .ending { new.state = state }
        if state == .ready, !pod.wasReady {
            pod.wasReady = true
            model?.log.note("gpu_ready", ["place": .count(pod.place), "after": .seconds(Date.now.timeIntervalSince(new.since))])
        }
        if let step = event["step"]?.string.flatMap(Status.Step.init) { new.step = step }
        if let gpu = event["gpu"]?.string { new.gpu = gpu }
        if let model = event["model"]?.string { new.model = model }
        new.unusedUntil = event["left"]?.double.map { Date.now + $0 }
        if let pod = event["pod"]?.string { new.pod = pod }
        if let price = event["price"]?.double { new.price = price }
        if let limit = event["limit"]?.double { new.limit = limit }
        if let longest = event["longest"]?.double { new.longest = longest }
        if let seconds = event["seconds"]?.double { new.since = Date.now - seconds }
        pod.status = new
    }

    /// Deletes every pod. A running analysis goes on with the model on this Mac.
    func stop() {
        guard !pods.isEmpty else { return }
        next = nil
        retry = nil
        for pod in pods { pod.status.state = .ending }
        Task { await end() }
    }

    /// The person stopped the analysis, and may have said whether the pod should wait for the next one.
    func runWasStopped(keepingPod: Bool? = nil) {
        next = nil
        retry = nil
        guard isUsedByRun else { return }
        if let keepingPod { staysAfterRun = keepingPod }
        if !staysAfterRun { return stop() }
        for pod in pods where pod.place > 1 { stop(pod) }  // only the first one ever stays
    }

    /// Deletes the pods, or all but the one that can stay, and waits until that is done.
    func end(onlyOthers: Bool = false) async {
        await withTaskGroup { group in
            for pod in pods where !onlyOthers || pod.place > 1 { group.addTask { await self.end(pod) } }
        }
    }

    private func end(_ pod: RentedPod) async {
        while pods.contains(where: { $0 === pod }) {
            pod.status.state = .ending
            await pod.engine.cancel()  // more than once, because the engine may not have started yet
            try? await Task.sleep(for: .milliseconds(100))
        }
        await pod.watching?.value
    }

    /// Before the app quits. The engines go on deleting by themselves if this takes longer.
    func endBeforeQuitting(deleting: Bool, within limit: Duration = .seconds(20)) async {
        let stays = wouldOutliveApp && !deleting  // the engine notices that the app is gone, and leaves the first pod for the next launch
        func left() -> Bool { pods.contains { !stays || $0.place > 1 } }
        guard left() else { return }
        let done = Task { await end(onlyOthers: stays) }
        let deadline = ContinuousClock.now + limit
        while left(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        done.cancel()
    }

    /// What the engine notes down about the pod.
    private struct PodNote: Decodable {
        var id: String?, gpu: String?, model: String?, price: Double?, limit: Double?, created: Double?, longest: Double?, state: String?
    }

    private func hasNote(_ place: Int) -> Bool {
        model.map { FileManager.default.fileExists(atPath: RentedPod.note(place, in: $0.location.home).path) } ?? false
    }

    /// At launch: goes on with a pod that was kept, and deletes any other.
    func pickUp() async {
        guard pods.isEmpty, let model else { return }
        for place in 2...RentedPod.most where hasNote(place) { Task { await deleteLeftover(in: place) } }
        guard let data = try? Data(contentsOf: RentedPod.note(1, in: model.location.home)) else { return }
        guard let saved = try? podKeys.read(), !saved.isEmpty, let key = try? accountKey(), let note = try? JSONDecoder().decode(PodNote.self, from: data) else {
            return await deleteLeftover(in: 1)
        }
        isKept = true
        staysAfterRun = true
        let pod = RentedPod(place: 1, key: saved, status: Status(
            state: note.state == "ready" ? .ready : .starting, gpu: note.gpu ?? "", pod: note.id, model: note.model, price: note.price ?? 0,
            limit: note.limit ?? 0, since: note.created.map(Date.init(timeIntervalSince1970:)) ?? .now, longest: note.longest))
        pods = [pod]
        pod.watching = Task { await watch(pod, ["resume"], ["api_key": key, "pod_key": saved]) }
    }

    /// The engine keeps a note while a pod may exist. Finding it when nothing runs means that something ended badly.
    func deleteLeftover(in place: Int) async {
        guard let model, hasNote(place) else { return }
        do {
            var deleted = 0
            for try await event in try await model.launch(["remote", "stop", "--place", String(place)], on: EngineClient(), keys: ["api_key": accountKey()]) {
                if case .result(let r) = event { deleted = r["deleted"]?.int ?? 0 }
            }
            if deleted > 0 { model.notice = Notice(text: "A rented GPU was left over. It is deleted now.") }
        } catch {
            model.alert = AlertMessage(title: "A rented GPU may still be running", text: "\(AppModel.plain(error)) Open console.runpod.io, choose Pods, and delete any pod whose name starts with “comfy-output-org-”. It costs money until it is deleted.")
        }
    }

    /// The most pictures one image can send: four hands seen twice, two mouths, three faces if they may go, and the whole
    /// image if that may go: once for mistakes and once for how real it looks. Then the main person goes, to see
    /// whether the face fits, and up to three places are checked again.
    /// The numbers are those of the engine (pipeline.py), and its tests check that they agree.
    nonisolated static func closeUpsPerImage(withFaces: Bool, withWhole: Bool = false) -> Int { 4 * 2 + 2 + (withFaces ? 3 : 0) + (withWhole ? 3 + 3 : 0) }

    /// Roughly what a run costs. The pod exists for as long as the run takes: about 15 seconds per image for the whole
    /// picture on this Mac, 10 more to check the scene, or 12 in all when the pod does that too, and at worst 1.5 seconds more for each close-up, unless the `pace` was measured.
    nonisolated static func estimate(images: Int, withFaces: Bool, withWhole: Bool = false, checksScene: Bool = false, pace: Double? = nil, price: Double, limit: Double) -> ClosedRange<Double> {
        let hourly = Double(images) / 3600 * price, here = checksScene && !withWhole ? 25.0 : 15
        let most = min(limit, hourly * (here + 1.5 * Double(closeUpsPerImage(withFaces: withFaces))))
        let least = min(limit, hourly * (pace ?? (withWhole ? usualPace(withWhole: true, checksScene: checksScene) : here)))
        return least...max(least, most)
    }

    nonisolated static func money(_ amount: Double) -> String {
        amount > 0 && amount < 0.01 ? "less than $0.01" : amount.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
    }
}
