import Foundation

enum SmartList: String, CaseIterable, Sendable, Identifiable {
    case all, recentlyAnalyzed, notReviewed, versions, passed, needsLook, failed, likenessFailed, likenessNotGraded
    case keep, reject, notAnalyzed, cloudOnly, missing

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: "All Images"
        case .recentlyAnalyzed: "Recently Analyzed"
        case .notReviewed: "Not Reviewed"
        case .versions: "Versions"
        case .passed: "Passed"
        case .needsLook: "Needs a Look"
        case .failed: "Failed"
        case .likenessFailed: "Likeness Failed"
        case .likenessNotGraded: "Likeness Not Graded"
        case .keep: "Keep"
        case .reject: "Reject"
        case .notAnalyzed: "Not Analyzed"
        case .cloudOnly: "In iCloud Only"
        case .missing: "Missing"
        }
    }

    var symbol: String {
        switch self {
        case .all: "photo.on.rectangle"
        case .recentlyAnalyzed: "clock.arrow.circlepath"
        case .notReviewed: "circle.dashed"
        case .versions: "square.on.square"
        case .passed: "checkmark.seal"
        case .needsLook: "eye"
        case .failed: "exclamationmark.triangle"
        case .likenessFailed: "person.crop.circle.badge.xmark"
        case .likenessNotGraded: "person.crop.circle.badge.questionmark"
        case .keep: "checkmark.circle"
        case .reject: "xmark.circle"
        case .notAnalyzed: "sparkle.magnifyingglass"
        case .cloudOnly: "icloud"
        case .missing: "questionmark.folder"
        }
    }

    /// Missing files show up only in their own list, so every other list holds images that still exist.
    func contains(_ item: ImageItem) -> Bool {
        switch item.status {
        case .trashed: return false
        case .missing: return self == .missing
        case .present, .cloudOnly: break
        }
        switch self {
        case .all: return true
        case .recentlyAnalyzed: return item.hasAnalysis
        case .notReviewed: return item.review.decision == .none
        case .versions: return item.versionSet != nil && item.versionSetIsOpen
        case .passed: return item.verdict == .pass
        case .needsLook: return item.verdict == .review
        case .failed: return item.verdict == .fail
        case .likenessFailed: return item.likeness == .fail
        case .likenessNotGraded: return item.hasLikenessTransfer && item.isGraded && item.likeness == .notGraded
        case .keep: return item.review.decision == .keep
        case .reject: return item.review.decision == .reject
        case .notAnalyzed: return item.status == .present && !item.isGraded
        case .cloudOnly: return item.status == .cloudOnly
        case .missing: return false
        }
    }
}

enum Scope: Hashable, Sendable {
    case smart(SmartList)
    case root(Int64)
    /// Not a list of images: see `RecipesView`.
    case recipes
    /// What is being analyzed, what comes next and what was just graded.
    case queue
    /// Not a list of images: see `AccuracyView`.
    case accuracy

    /// For the activity log, which never names a folder.
    var logName: String {
        switch self {
        case .smart(let list): list.rawValue
        case .root: "folder"
        case .recipes: "recipes"
        case .queue: "queue"
        case .accuracy: "accuracy"
        }
    }

    /// Two lists keep their own grouping and sorting, because the usual ones would hide what they are for.
    var arrangementKeys: (groups: String, sort: String) {
        switch self {
        case .smart(.recentlyAnalyzed): ("analyzedGroups", "analyzedSort")
        case .smart(.versions): ("versionGroups", "versionSort")
        default: ("groups", "sort")
        }
    }

    func contains(_ item: ImageItem) -> Bool {
        switch self {
        case .smart(let list): list.contains(item)
        case .root(let id): item.rootID == id && SmartList.all.contains(item)
        case .recipes, .queue, .accuracy: false
        }
    }
}

/// Every word must appear somewhere in the filename, prompt, model, LoRAs or subject. Case is ignored.
struct SearchText: Sendable {
    private let words: [[UInt8]]

    init(_ text: String) {
        words = text.split(whereSeparator: \.isWhitespace).map { Self.bytes(String($0)) }
    }

    static func bytes(_ text: String) -> [UInt8] {
        Array(text.lowercased().precomposedStringWithCanonicalMapping.utf8)
    }

    func matches(_ item: ImageItem) -> Bool {
        if words.isEmpty { return true }
        let subject = item.effectiveSubject.map(Self.bytes) ?? []
        return words.allSatisfy { Self.contains(item.searchBytes, $0) || Self.contains(subject, $0) }
    }

    func matches(_ bytes: [UInt8]) -> Bool { words.allSatisfy { Self.contains(bytes, $0) } }

    private static func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        guard haystack.count >= needle.count, !needle.isEmpty else { return needle.isEmpty }
        return haystack.withUnsafeBytes { h in
            needle.withUnsafeBytes { n in memmem(h.baseAddress!, h.count, n.baseAddress!, n.count) != nil }
        }
    }
}
