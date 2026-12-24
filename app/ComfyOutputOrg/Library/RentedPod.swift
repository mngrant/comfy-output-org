import Foundation

/// One rented GPU of a run. Each has its own engine process, key, note and limits, so whatever happens to one leaves the
/// others alone. Only the pod in the first place can wait for the next run.
@MainActor @Observable
final class RentedPod: Identifiable {
    nonisolated static let most = 4  // remote.MOST_PODS in the engine

    nonisolated let place: Int
    let key: String
    var status: RentedGPU.Status
    @ObservationIgnored let engine = EngineClient()
    @ObservationIgnored var watching: Task<Void, Never>?

    nonisolated var id: Int { place }
    var isUsable: Bool { status.state != .ending }

    init(place: Int, key: String, status: RentedGPU.Status) {
        self.place = place
        self.key = key
        self.status = status
    }

    /// What the engine notes down about the pod in this place.
    static func note(_ place: Int, in home: URL) -> URL { home.appending(path: place == 1 ? "rented-pod.json" : "rented-pod-\(place).json") }
}

/// What an image costs, measured by the engine. More GPUs make a queue faster only until the work that this Mac has to do
/// itself takes as long: finding faces and hands, and above all the hand checker.
struct Speed: Equatable, Sendable {
    /// Seconds of one GPU.
    var gpu: Double
    /// Seconds of this Mac.
    var mac: Double
    /// Images don't come faster than this for another reason, such as downloads from iCloud.
    var other = 0.0

    func pace(with gpus: Int) -> Double { max(gpu / Double(max(1, gpus)), mac, other) }

    /// What `seconds` per image with this many GPUs, measured, say beyond that.
    func seeing(_ seconds: Double, with gpus: Int) -> Speed {
        var speed = self
        speed.other = seconds > pace(with: gpus) * 1.25 ? seconds : 0
        return speed
    }

    var text: String { [gpu, mac, other].map { String(format: "%.2f", locale: Locale(identifier: "en_US"), $0) }.joined(separator: " ") }

    init(gpu: Double, mac: Double, other: Double = 0) {
        self.gpu = gpu
        self.mac = mac
        self.other = other
    }

    init?(_ text: String) {
        let parts = text.split(separator: " ").compactMap { Double($0) }
        guard parts.count == 3, parts[0] > 0, parts.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        self.init(gpu: parts[0], mac: parts[1], other: parts[2])
    }
}

extension RentedGPU {
    /// One position of the slider.
    struct Plan: Equatable, Sendable {
        /// Side by side, with the ones that are there already.
        let gpus: Int
        /// Until the queue is done, with the start of the new ones.
        let seconds: Double
        /// What all of them will probably cost for that.
        let cost: Double
        /// For each new one.
        let terms: Terms
        let new: Int
        /// The new ones can't cost more than this together.
        var most: Double { Double(new) * terms.spend }
    }

    /// From as many GPUs as there are (or one) to as many as really help, and why it ends there.
    nonisolated static func plans(images: Int, having: Int, price: Double, isMeasured: Bool, sendsWhole: Bool, speed: Speed) -> (plans: [Plan], limit: String?) {
        func plan(_ gpus: Int) -> Plan {
            let pace = speed.pace(with: gpus), new = gpus - having
            // Whatever is there already goes on while the others start.
            let before = having > 0 && new > 0 ? min(Double(images), startTime / speed.pace(with: having)) : 0
            let seconds = having > 0 && new > 0 ? before * speed.pace(with: having) + (Double(images) - before) * pace
                : Double(images) * pace + (having > 0 ? 0 : startTime)
            let work = Double(images) - before
            return Plan(gpus: gpus, seconds: seconds, cost: Double(gpus) * seconds / 3600 * price,
                        terms: terms(images: Int(work.rounded(.up)), pace: pace, isMeasured: isMeasured, price: price, step: 600), new: new)
        }
        var plans = [plan(max(1, having))]
        while let last = plans.last, last.gpus < RentedPod.most {
            guard sendsWhole else { return (plans, "This Mac looks at the whole images itself, so more GPUs would only wait. That changes with “Send whole images too” in Settings.") }
            let next = plan(last.gpus + 1), saved = last.seconds - next.seconds
            guard saved >= 120, saved >= last.seconds * 0.07 else {
                guard isMeasured else { return (plans, "Whether more GPUs would help is measured during the run. The app then offers them.") }
                let pace = speed.pace(with: next.gpus), each = speed.mac.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US")))
                let why = pace > speed.gpu / Double(next.gpus) * 1.05
                    ? (speed.other > speed.mac ? "Something else holds the queue up, such as downloads from iCloud."
                       : "This Mac checks the hands itself, and any look the prompt may have asked for, because prompts are never sent. That takes about \(each) seconds per image.")
                    : "They take minutes to start, which is more than they would save."
                return (plans, "More than \(last.gpus) wouldn’t help. \(why)")
            }
            plans.append(next)
        }
        return (plans, nil)
    }
}
