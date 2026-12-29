import Foundation

/// A graded image that the person decided on. Rejected images count too after they went to the Trash.
struct Choice: Sendable, Equatable {
    /// Something serious that was found, and by which check.
    struct Flaw: Hashable, Sendable {
        let kind: String
        let detector: String
    }

    let id: Int64
    var isKept: Bool
    var grade: Double
    var verdict: Verdict
    var analyzedAt = 0.0
    /// Still in the library, so it can be shown.
    var isHere = true
    var versionSet: Int64?
    /// The same for images made with the same seed and prompt.
    var origin: String?
    var flaws: Set<Flaw> = []
}

/// How well the grades match what the person kept and rejected. Only counts; no image is looked at.
struct Accuracy: Sendable, Equatable {
    enum Opinion: Sendable, Equatable {
        case tooFew, tooStrict, mixed, useful
    }

    /// Images with a serious flaw of one kind, and what became of them.
    struct Kind: Sendable, Equatable, Identifiable {
        let name: String
        var kept: [Int64] = []
        var rejected: [Int64] = []
        var id: String { name }
        var count: Int { kept.count + rejected.count }

        /// Judged only when chance is an unlikely reason for the difference.
        var opinion: Opinion {
            guard count >= Accuracy.fewestFlaws else { return .tooFew }
            let range = Accuracy.likelyRange(kept.count, of: count)
            return range.lowerBound > 0.5 ? .tooStrict : range.upperBound < 0.5 ? .useful : .mixed
        }
    }

    struct Levels: Sendable, Equatable {
        let failBelow: Int
        /// Nil when no level separates the images well enough.
        let passAt: Int?
    }

    static let fewestFlaws = 10
    static let fewestChoices = 20

    private(set) var choices: [Choice] = []
    /// Rejected although nothing was wrong with them: the person kept another version of the same picture.
    private(set) var otherVersions = 0
    private(set) var kinds: [Kind] = []
    /// The same, split by the check that found the flaw. Only for the copied summary.
    private(set) var checks: [Kind] = []
    private(set) var levels: Levels?

    init(_ all: [Choice], since: Double = 0) {
        let kept = all.filter(\.isKept), sets = Set(kept.compactMap(\.versionSet)), origins = Set(kept.compactMap(\.origin))
        let recent = all.filter { $0.analyzedAt >= since }
        choices = recent.filter { $0.isKept || !($0.versionSet.map(sets.contains) ?? false) && !($0.origin.map(origins.contains) ?? false) }
        otherVersions = recent.count - choices.count
        kinds = Self.kinds(choices) { $0.kind }
        checks = Self.kinds(choices) { "\($0.kind), \(Self.checkName($0.detector))" }
        levels = Self.levels(choices)
    }

    func ids(_ verdict: Verdict, kept: Bool) -> [Int64] { choices.filter { $0.verdict == verdict && $0.isKept == kept }.map(\.id) }

    /// Images that passed or failed. The others only asked for a look, which is neither right nor wrong.
    var judged: Int { choices.count { $0.verdict != .review } }
    var agreeing: Int { choices.count { $0.verdict == .pass && $0.isKept || $0.verdict == .fail && !$0.isKept } }

    private static func kinds(_ choices: [Choice], _ name: (Choice.Flaw) -> String) -> [Kind] {
        var found: [String: Kind] = [:]
        for choice in choices {
            for name in Set(choice.flaws.map(name)) {
                if choice.isKept { found[name, default: Kind(name: name)].kept.append(choice.id) } else { found[name, default: Kind(name: name)].rejected.append(choice.id) }
            }
        }
        return found.values.sorted { ($1.count, $0.name) < ($0.count, $1.name) }
    }

    static func checkName(_ detector: String) -> String {
        switch detector {
        case "vlm:full": "whole image"
        case "vlm:scene": "scene check"
        case "vlm:fit": "face and scene check"
        case "vlm:face": "face close-up"
        case "vlm:hand": "hand close-up"
        case "vlm:mouth": "mouth close-up"
        case "likeness": "face match"
        default: "measured"
        }
    }

    /// The share this count stands for, with 95% certainty (Wilson's method, which also holds for small counts).
    static func likelyRange(_ part: Int, of whole: Int) -> ClosedRange<Double> {
        guard whole > 0 else { return 0...1 }
        let n = Double(whole), p = Double(part) / n, z = 1.96, middle = (p + z * z / (2 * n)) / (1 + z * z / n)
        let half = z * (p * (1 - p) / n + z * z / (4 * n * n)).squareRoot() / (1 + z * z / n)
        return max(0, middle - half)...min(1, middle + half)
    }

    private static func levels(_ choices: [Choice]) -> Levels? {
        let keeps = choices.filter(\.isKept).map(\.grade), rejects = choices.filter { !$0.isKept }.map(\.grade)
        guard choices.count >= fewestChoices, keeps.count >= 5, rejects.count >= 5 else { return nil }
        // Catches the most rejects while losing at most 5% of the keeps; the lowest such level, to stay cautious.
        var fail = 0, caught = 0
        for level in 0...99 where Double(keeps.count { $0 < Double(level) }) <= 0.05 * Double(keeps.count) {
            let count = rejects.count { $0 < Double(level) }
            if count > caught { (fail, caught) = (level, count) }
        }
        // At least 90% of what passes was kept; the highest level that passes the most, so doubtful ones get a look.
        var pass: Int?, passed = 0
        for level in (fail + 1)...100 {
            let good = keeps.count { $0 >= Double(level) }, bad = rejects.count { $0 >= Double(level) }
            if good > 0, Double(good) >= 0.9 * Double(good + bad), good >= passed { (pass, passed) = (level, good) }
        }
        return Levels(failBelow: fail, passAt: pass)
    }

    /// Counts only, so it can be shared: no file names, folders or prompts.
    func summary(period: String, passAt: String, failBelow: String) -> String {
        func line(_ kind: Kind) -> String { "\(kind.name): kept \(kind.kept.count) of \(kind.count)" }
        var lines = ["Comfy Output Org accuracy, \(period)",
                     "\(choices.count) images decided on, \(otherVersions) other versions left out. Pass at \(passAt), fail below \(failBelow).",
                     "Passed or failed as decided: \(agreeing) of \(judged)"]
        lines += [("Passed", Verdict.pass), ("Needs a look", .review), ("Failed", .fail)].map { "\($0): kept \(ids($1, kept: true).count), rejected \(ids($1, kept: false).count)" }
        lines += ["", "Serious flaws by kind"] + kinds.map(line) + ["", "Serious flaws by check"] + checks.map(line)
        if let levels { lines += ["", "Suggested: pass at \(levels.passAt.map(String.init) ?? "none"), fail below \(levels.failBelow)"] }
        return lines.joined(separator: "\n")
    }
}
