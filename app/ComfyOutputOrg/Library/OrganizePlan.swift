import Foundation

/// The engine's PLAN.json.
struct OrganizePlan: Decodable, Sendable, Equatable {
    struct Move: Decodable, Sendable, Equatable {
        let imageID: Int64
        let src: String
        let dst: String
        let renamed: Bool

        enum CodingKeys: String, CodingKey { case imageID = "image_id", src, dst, renamed }
    }
    /// An extra copy that goes to the Trash, and the same image that stays.
    struct Duplicate: Decodable, Sendable, Equatable {
        let imageID: Int64
        let path: String
        let keep: String

        enum CodingKeys: String, CodingKey { case imageID = "image_id", path, keep }
    }
    let version: Int
    let template: String
    let dest: String
    let moves: [Move]
    let duplicates: [Duplicate]?

    var copies: [Duplicate] { duplicates ?? [] }
    var isEmpty: Bool { moves.isEmpty && copies.isEmpty }

    var renamed: [Move] { moves.filter(\.renamed) }

    static func load(_ url: URL) throws -> OrganizePlan {
        let plan = try JSONDecoder().decode(OrganizePlan.self, from: Data(contentsOf: url))
        guard plan.version == 1 else { throw CocoaError(.fileReadUnknown) }
        return plan
    }
}

/// Folders with counts, for the before and after preview.
struct FolderNode: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    /// Includes subfolders.
    let count: Int
    let children: [FolderNode]?

    /// - Parameter base: Folders above this are folded into one top row.
    static func tree(files: [String], base: String? = nil) -> [FolderNode] {
        guard !files.isEmpty else { return [] }
        let folders = files.map { ($0 as NSString).deletingLastPathComponent }
        let root = base ?? commonAncestor(folders)
        var counts: [[String]: Int] = [:]
        let rootParts = (root as NSString).pathComponents
        for folder in folders {
            let parts = (folder as NSString).pathComponents
            let relative = parts.starts(with: rootParts) ? Array(parts.dropFirst(rootParts.count)) : [folder]
            counts[relative, default: 0] += 1
        }
        return [build(path: root, name: (root as NSString).lastPathComponent, counts: counts, depth: 0)]
    }

    private static func build(path: String, name: String, counts: [[String]: Int], depth: Int) -> FolderNode {
        var byChild: [String: [[String]: Int]] = [:]
        for (parts, count) in counts where parts.count > depth { byChild[parts[depth], default: [:]][parts] = count }
        let children = byChild
            .map { build(path: "\(path)/\($0.key)", name: $0.key, counts: $0.value, depth: depth + 1) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return FolderNode(id: path, name: name, count: counts.values.reduce(0, +), children: children.isEmpty ? nil : children)
    }

    private static func commonAncestor(_ folders: [String]) -> String {
        var common = (folders[0] as NSString).pathComponents
        for folder in folders.dropFirst() {
            let parts = (folder as NSString).pathComponents
            common = Array(zip(common, parts).prefix { $0 == $1 }.map(\.0))
        }
        return NSString.path(withComponents: common)
    }
}

enum LayoutToken: String, CaseIterable, Identifiable, Sendable {
    case subject, model, family, date, month, source, prompt, lora, grade, verdict, decision, workflow

    var id: String { rawValue }
    var token: String { "{\(rawValue)}" }

    var label: String {
        switch self {
        case .subject: "Subject"
        case .model: "Model"
        case .family: "Model Family"
        case .date: "Date"
        case .month: "Month"
        case .source: "Source Image"
        case .prompt: "Similar Prompt"
        case .lora: "LoRA"
        case .grade: "Grade"
        case .verdict: "Verdict"
        case .decision: "Keep or Reject"
        case .workflow: "Workflow"
        }
    }

    static let presets: [(name: String, template: String)] = [
        ("Subject, then model, then date", "{subject}/{model}/{date}"),
        ("Subject, then similar prompt", "{subject}/{prompt}"),
        ("Month, then subject", "{month}/{subject}"),
        ("Model, then similar prompt", "{model}/{prompt}"),
        ("Source image, then model", "{source}/{model}"),
        ("Keep or reject, then subject", "{decision}/{subject}"),
    ]

    /// `nil` when the layout can be used, otherwise what to fix.
    static func problem(in template: String) -> String? {
        let trimmed = template.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Add at least one folder level." }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") { return "Start with a folder name, not a full path." }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        if parts.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) { return "Remove the empty folder level between slashes." }
        if parts.contains("..") || parts.contains(".") { return "Folder names can’t be “.” or “..”." }
        var rest = Substring(trimmed)
        while let open = rest.firstIndex(where: { $0 == "{" || $0 == "}" }) {
            guard rest[open] == "{", let close = rest[open...].firstIndex(of: "}") else { return "A { or } is missing its pair." }
            let name = String(rest[rest.index(after: open)..<close])
            if LayoutToken(rawValue: name) == nil { return "“{\(name)}” isn’t a value Comfy Output Org knows." }
            rest = rest[rest.index(after: close)...]
        }
        return nil
    }
}
