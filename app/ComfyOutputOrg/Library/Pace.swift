import Foundation

/// How fast the analysis really is, from when it opened its latest images. Measured apart for this Mac alone and with
/// each number of rented GPUs, because those differ a lot.
struct Pace: Equatable, Sendable {
    enum Place: Hashable, Sendable {
        case mac, gpus(Int)
        static let gpu = gpus(1)
    }

    private static let window = 40, enough = 6

    private(set) var place = Place.mac
    private var opened: [Date] = []
    /// Seconds per image, from the last time there was enough to measure.
    private var known: [Place: Double] = [:]

    /// A new run, or a break in this one. What was measured stays known.
    mutating func restart() { opened = [] }

    mutating func open(at now: Date = .now, on place: Place) {
        if place != self.place { opened = [] }
        self.place = place
        opened = (opened + [now]).suffix(Self.window)
        if opened.count >= Self.enough { known[place] = measured(at: now) }
    }

    /// Seconds per image. Nil until enough images were seen there.
    func seconds(on place: Place, at now: Date = .now) -> Double? {
        place == self.place && opened.count >= Self.enough ? measured(at: now) : known[place]
    }

    /// Without the first image, during which a model may still be loading. When nothing moves any more, that counts too.
    private func measured(at now: Date) -> Double {
        let steady = opened.dropFirst(), first = steady.first ?? now, last = steady.last ?? now
        return max(last.timeIntervalSince(first) / Double(max(1, steady.count - 1)), now.timeIntervalSince(first) / Double(steady.count + 1))
    }
}

extension RentedGPU {
    /// How long one pod may stay, and what it may cost.
    struct Terms: Equatable, Sendable {
        var minutes: Double
        var spend: Double

        /// Whichever ends first.
        func seconds(at price: Double) -> Double { min(minutes * 60, price > 0 ? spend / price * 3600 : .infinity) }

        func text(at price: Double) -> String { "\(RentedGPU.time(seconds(at: price))) (at most \(RentedGPU.money(spend)))" }
    }

    /// Whether the queue will be done before the pod has to go, and what the person can do about it.
    enum Outlook: Equatable {
        /// This many images will still be waiting then. Another pod could take them on these terms.
        case short(images: Int, Terms)
        /// Another pod is rented when this one's time is up.
        case planned(Terms)
        /// The pod's time or money was used up, and this many images wait.
        case timeUp(images: Int)
    }

    /// Until a new pod is ready. The first real ones took 4 to 8 minutes.
    nonisolated static let startTime = 600.0

    /// Enough for a run, with room to spare. In half hours or another `step`, and never more than the engine allows.
    nonisolated static func terms(images: Int, pace: Double, isMeasured: Bool, price: Double, step: Double = 1800) -> Terms {
        let seconds = Double(images) * pace * (isMeasured ? 1.25 : 1.5) + startTime
        let hours = min(12, (seconds / step).rounded(.up) * step / 3600)
        return Terms(minutes: hours * 60, spend: min(500, (hours * price * 1.005 * 10).rounded(.up) / 10))  // deleting takes a moment too
    }

    /// Seconds per image before anything was measured. With whole images, from the first long run: 12 to 14, although the pod could do more. The others are guesses.
    nonisolated static func usualPace(withWhole: Bool, checksScene: Bool) -> Double { withWhole ? 12 : checksScene ? 25 : 15 }

    /// Images that have to come from iCloud first hardly came faster than this, whatever looked at them.
    nonisolated static let usualCloudPace = 20.0

    /// "50 minutes", "1.5 hours"
    nonisolated static func time(_ seconds: Double) -> String {
        let minutes = Int((max(0, seconds) / 60).rounded())
        if minutes < 60 || minutes < 90 && minutes % 30 != 0 { return AppModel.count(max(1, minutes), "minute") }
        let hours = (Double(minutes) / 60 * 10).rounded() / 10
        return hours == 1 ? "1 hour" : "\(hours.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US")))) hours"
    }
}
