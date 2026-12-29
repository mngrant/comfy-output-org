import Foundation

enum FileStatus: String, Sendable, CaseIterable {
    case present, cloudOnly = "cloud_only", missing, trashed
}

enum Verdict: String, Sendable, CaseIterable {
    case fail, review, pass

    var label: String {
        switch self {
        case .pass: "Passed"
        case .review: "Needs a look"
        case .fail: "Failed"
        }
    }
}

enum LikenessVerdict: String, Sendable, CaseIterable {
    case pass, review, fail, notGraded = "not_graded"

    var label: String {
        switch self {
        case .pass: "Likeness passed"
        case .review: "Likeness needs a look"
        case .fail: "Likeness failed"
        case .notGraded: "Likeness not graded"
        }
    }
}

enum Decision: String, Sendable {
    case none, keep, reject

    var label: String {
        switch self {
        case .none: "Not reviewed"
        case .keep: "Keep"
        case .reject: "Reject"
        }
    }
}

/// What a person decided about an image. The only per-image data the app writes.
struct Review: Sendable, Equatable {
    var decision: Decision = .none
    var rating = 0
    var subjectOverride: String?
    var notes: String?

    var isEmpty: Bool { self == Review() }
}

/// One library row, light enough to keep 10,000 or more in memory.
struct ImageItem: Identifiable, Sendable, Equatable {
    let id: Int64
    var rootID: Int64 = 0
    var path = ""
    var filename = ""
    var folder = ""
    var sizeBytes: Int64?
    var width: Int?
    var height: Int?
    var modifiedAt = 0.0
    var createdAt = 0.0
    var status = FileStatus.present
    var isComposite = false
    /// For a comparison sheet: the finished picture it shows, which was saved as well. Both have the same grade.
    var shows: Int64?
    var prompt: String?
    var model: String?
    var family: String?
    var hasLikenessTransfer = false
    var workflowSignature: String?
    var promptGroup: Int64?
    var promptLabel: String?
    var sourceKey: String?
    var sourceLabel: String?
    var subject: String?
    var loras: [String] = []

    var hasAnalysis = false
    var analysisFailed = false
    /// When the last analysis of this image ended, and how long it took.
    var analyzedAt: Double?
    var analysisSeconds: Double?
    var grade: Double?
    var letter: String?
    var verdict: Verdict?
    var likenessScore: Double?
    var likeness: LikenessVerdict?
    var issueCount = 0
    /// The kinds of its issues, such as "hands".
    var issueKinds: Set<String> = []
    /// The grade still misses a check that only this Mac can do, because it was kept free.
    var isProvisional = false

    var review = Review()

    /// When the run that analyzed this image began. Set by `AnalysisBatches` when the library is arranged.
    var batchStart: Double?
    /// Shared by images that show one picture in several versions.
    var versionSet: Int64?
    /// Some image of that set has no decision yet. Set by `VersionSets` when the library is arranged.
    var versionSetIsOpen = false
    /// `2026-12-22` in local time.
    var day = ""
    /// Lowercased bytes of everything the search field covers except the subject, which can be edited.
    var searchBytes: [UInt8] = []

    var effectiveSubject: String? {
        if let override = review.subjectOverride, !override.isEmpty { return override }
        return subject
    }
    var month: String { String(day.prefix(7)) }
    var isGraded: Bool { hasAnalysis && !analysisFailed }

    mutating func finalize() {
        day = LocalDay.string(createdAt)
        let text = [filename, prompt ?? "", model ?? "", family ?? "", loras.joined(separator: "\n")]
            .joined(separator: "\n")
        searchBytes = SearchText.bytes(text)
    }
}

enum LocalDay {
    static func string(_ epoch: Double) -> String {
        var seconds = time_t(epoch)
        var parts = tm()
        localtime_r(&seconds, &parts)
        func pad(_ n: Int32) -> String { n < 10 ? "0\(n)" : "\(n)" }
        return "\(parts.tm_year + 1900)-\(pad(parts.tm_mon + 1))-\(pad(parts.tm_mday))"
    }
}

struct LibraryRoot: Identifiable, Sendable, Equatable {
    let id: Int64
    let path: String
    let lastIndexedAt: Double?
    var name: String { (path as NSString).lastPathComponent }
}

struct ImageSource: Identifiable, Sendable, Equatable {
    enum Role: String, Sendable {
        case face, body, reference, unknown
        var label: String {
            switch self {
            case .face: "Face source"
            case .body: "Body source"
            case .reference: "Reference"
            case .unknown: "Input image"
            }
        }
    }
    enum Match: String, Sendable {
        case found, ambiguous, cloudOnly = "cloud_only", missing
        var label: String {
            switch self {
            case .found: "Found"
            case .ambiguous: "Several files have this name"
            case .cloudOnly: "In iCloud only"
            case .missing: "File not found"
            }
        }
    }
    let id: Int64
    let role: Role
    /// As the workflow has it. Comfy Cloud uses a fingerprint of the contents instead of the file's name.
    let filename: String
    /// The app's saved copy when there is one, otherwise the photo itself.
    let resolvedPath: String?
    let match: Match
    /// Where the photo itself is.
    var originalPath: String?

    /// The library's own copy is of no use in Finder when it is encrypted.
    var finderPath: String? { originalPath ?? (isSealed ? nil : resolvedPath) }
    private var isSealed: Bool { resolvedPath?.hasSuffix(LibrarySeal.ending) == true }
    var name: String { originalPath.map { ($0 as NSString).lastPathComponent } ?? filename }

    /// Why there is no photo to show.
    var problem: String {
        if isSealed { return "The original wasn’t found on this Mac. This is the library’s own encrypted copy." }
        switch match {
        case .cloudOnly: return "“\(filename)” is in iCloud only. Download it in Finder, then choose Refresh."
        case .ambiguous: return "More than one file is named “\(filename)”, so Comfy Output Org can’t tell which was used."
        case .missing, .found:
            let stem = (filename as NSString).deletingPathExtension
            if stem.count == 64, stem.allSatisfy(\.isHexDigit) {
                return "Not found. Comfy Cloud renames source photos, so the original is found by its contents. Add the folder that holds it with Add Source Photos, then choose Refresh."
            }
            return "Not found. Add the folder that holds “\(filename)” with Add Source Photos, then choose Refresh."
        }
    }
}

struct Issue: Identifiable, Sendable, Equatable {
    let id: Int64
    let category: String
    let severity: Int
    let confidence: Double
    let text: String
    let detector: String
    let box: NormalizedBox?

    var categoryLabel: String { Self.kindLabel(category, detector: detector) }

    static func kindLabel(_ kind: String, detector: String? = nil) -> String {
        kind == "other" ? detector == "vlm:scene" ? "Artificial look" : "Other issue" : kind.capitalized
    }
}

struct NamedModel: Identifiable, Sendable, Equatable {
    let id: Int
    let kind: String
    let name: String
    let strength: Double?
}

/// Everything the inspector and viewer show, loaded only for the image in focus.
/// Where one view of a close-up was checked. Hands have two views. Recorded only for runs that used a rented GPU.
struct CloseUpPlace: Sendable, Equatable {
    enum Place: Sendable { case rentedGPU, thisMac, nowhere }
    let kind: String
    let place: Place
    /// The pixels left this Mac, even if the answer then came from here.
    let wasSent: Bool

    static func read(_ raw: String?) -> [CloseUpPlace] {
        guard let raw, let json = try? JSONDecoder().decode(JSONValue.self, from: Data(raw.utf8)) else { return [] }
        // `interrupted`: sent for a newer analysis that never finished. The grade is from before.
        return ((json["whole"].map { [$0] } ?? []) + (json["crops"]?.array ?? []) + (json["interrupted"]?.array ?? [])).flatMap { crop in
            (crop["checks"]?.array ?? []).map { check in
                let place: Place = switch check["on"]?.string { case "runpod": .rentedGPU; case "mac": .thisMac; default: .nowhere }
                // "words": no picture was looked at, only what the GPU wrote was compared with the prompt.
                let kind = check["view"]?.string == "words" ? "words" : crop["kind"]?.string ?? ""
                return CloseUpPlace(kind: kind, place: place, wasSent: check["sent"]?.bool == true)
            }
        }
    }

    /// Nil when nothing is recorded.
    static func summary(_ places: [CloseUpPlace]) -> String? {
        func list(_ some: [CloseUpPlace]) -> String {
            [("full", "whole image"), ("face", "face"), ("fit", "person"), ("mouth", "mouth"), ("hand", "view of hands"), ("spot", "place checked again"), ("words", "")].compactMap { kind, name in
                let n = some.count { $0.kind == kind || kind == "full" && $0.kind == "scene" }
                if kind == "full", n > 0 { return "the whole image" }  // a second look shows the same picture
                if kind == "words", n > 0 { return "whether your prompt asked for this look" }
                return n == 0 ? nil : AppModel.count(n, name, plural: ["hand": "views of hands", "fit": "people", "spot": "places checked again"][kind])
            }.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        }
        let away = places.filter { $0.place == .rentedGPU }, here = places.filter { $0.place == .thisMac }
        let unused = places.filter { $0.wasSent && $0.place != .rentedGPU }
        guard !places.isEmpty else { return nil }
        let what = places.contains { ["full", "scene"].contains($0.kind) } ? "Pictures" : "Close-ups"
        if away.isEmpty, here.isEmpty { return "\(what) were sent to a rented GPU, but the answers weren’t used: \(list(unused))." }
        var parts: [String] = []
        if !away.isEmpty { parts.append("checked on a rented GPU: \(list(away))") }
        if !here.isEmpty { parts.append("checked on this Mac: \(list(here))") }
        return "\(what) " + parts.joined(separator: "; ") + "." + (unused.isEmpty ? "" : " Sent, but the answer wasn’t used: \(list(unused)).")
    }
}

struct ImageDetail: Sendable, Equatable {
    let id: Int64
    var negativePrompt: String?
    var seed: Int64?
    var steps: Int64?
    var cfg: Double?
    var sampler: String?
    var scheduler: String?
    var likenessMethod: String?
    var models: [NamedModel] = []
    var sources: [ImageSource] = []
    var issues: [Issue] = []
    var summary: String?
    var analysisModel: String?
    var analyzedAt: Double?
    var analysisError: String?
    var likenessCosine: Double?
    var likenessReason: String?
    var likenessSourceID: Int64?
    var closeUps: [CloseUpPlace] = []

    /// The image to show beside this one: what likeness was compared to, else a face, reference, then any input.
    var bestSource: ImageSource? {
        let usable = sources.filter { $0.match == .found && $0.resolvedPath != nil }
        if let compared = usable.first(where: { $0.id == likenessSourceID }) { return compared }
        for role in [ImageSource.Role.face, .reference, .unknown, .body] {
            if let match = usable.first(where: { $0.role == role }) { return match }
        }
        return nil
    }
}

struct FileBatch: Sendable, Equatable {
    let id: Int64
    let isTrash: Bool
    let createdAt: Double
    let count: Int
}

struct LibrarySnapshot: Sendable {
    var items: [ImageItem] = []
    var roots: [LibraryRoot] = []
    var sourceDirs: [String] = []
    var settings: [String: String] = [:]
    var latestBatch: FileBatch?
    /// Images that weren't compared with others yet. Nil when the library is from before versions, or nothing was looked at.
    var notCompared: [Int64]?
}
