import Foundation

/// Narrows any list down further. It stays on when the person goes to another list, and every list says so.
struct ImageFilter: Sendable, Equatable {
    /// A to F, or an empty text for images without a grade.
    var letters: Set<String> = []
    var decisions: Set<Decision> = []
    var leastRating = 0
    /// With an issue of one of these kinds.
    var issues: Set<String> = []
    var likeness: Set<LikenessVerdict> = []
    /// An empty text is an unknown one.
    var families: Set<String> = []
    var places: Set<FileStatus> = []
    var onlyProvisional = false
    var picked: Picked?

    /// Exactly these images, such as those behind a number in the Accuracy view.
    struct Picked: Sendable, Equatable {
        let title: String
        let ids: Set<Int64>
    }

    static let letters = ["A", "B", "C", "D", "F"]

    var isActive: Bool { self != ImageFilter() }

    func matches(_ item: ImageItem) -> Bool {
        (letters.isEmpty || letters.contains(item.isGraded ? item.letter ?? "" : ""))
            && (decisions.isEmpty || decisions.contains(item.review.decision))
            && item.review.rating >= leastRating
            && (issues.isEmpty || !issues.isDisjoint(with: item.issueKinds))
            && (likeness.isEmpty || item.likeness.map(likeness.contains) ?? false)
            && (families.isEmpty || families.contains(item.family ?? ""))
            && (places.isEmpty || places.contains(item.status))
            && (!onlyProvisional || item.isProvisional)
            && (picked.map { $0.ids.contains(item.id) } ?? true)
    }

    /// Recipes have a grade and a list of issues, and the rest doesn't apply to them.
    func matches(_ recipe: Recipe) -> Bool {
        (letters.isEmpty || letters.contains(recipe.letter ?? "")) && (issues.isEmpty || recipe.problems.contains { issues.contains($0.category) })
    }

    var isActiveForRecipes: Bool { !letters.isEmpty || !issues.isEmpty }

    /// What it shows, such as “Grade A or B, Not reviewed”.
    func summary(forRecipes: Bool = false) -> String {
        func either(_ words: [String]) -> String { words.formatted(.list(type: .or).locale(Locale(identifier: "en_US"))) }
        var parts: [String] = []
        if !letters.isEmpty {
            let graded = Self.letters.filter(letters.contains)
            parts.append(either((graded.isEmpty ? [] : ["Grade " + either(graded)]) + (letters.contains("") ? ["No grade"] : [])))
        }
        if !issues.isEmpty { parts.append("Issues with " + either(issues.sorted().map { Issue.kindLabel($0).lowercased() })) }
        if forRecipes { return parts.joined(separator: ", ") }
        if let picked { parts.append(picked.title) }
        if !decisions.isEmpty { parts.append(either([Decision.keep, .reject, .none].filter(decisions.contains).map(\.label))) }
        if leastRating > 0 { parts.append(leastRating == 5 ? "5 stars" : "\(leastRating) stars or more") }
        if !likeness.isEmpty { parts.append(either(LikenessVerdict.allCases.filter(likeness.contains).map(\.label))) }
        if !families.isEmpty { parts.append(either(families.sorted().map { $0.isEmpty ? "Unknown model family" : $0 })) }
        if !places.isEmpty { parts.append(either(places.map { $0 == .cloudOnly ? "In iCloud only" : "On this Mac" }.sorted())) }
        if onlyProvisional { parts.append("Provisional") }
        return parts.joined(separator: ", ")
    }
}

/// The analysis queue as a list of images, in its own order.
struct QueueLine: Sendable, Equatable {
    var now: [Int64] = []
    var next: [Int64] = []
    /// Left over from an earlier analysis.
    var earlier: [Int64] = []
    /// Graded in this run, or the last one, latest first.
    var done: [Int64] = []

    var parts: [(id: String, title: String, items: [Int64])] {
        [("now", "Being Analyzed", now), ("next", "Up Next", next), ("earlier", "Waiting to Continue", earlier), ("done", "Graded in This Run", done)]
    }
}
