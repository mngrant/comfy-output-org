import Foundation

/// What it takes to try an image again. It stays when the image, its file or its folder is gone.
struct Recipe: Identifiable, Sendable, Equatable {
    enum State: String, Sendable, CaseIterable {
        case toTry = "try", done

        var label: String { self == .toTry ? "To Try" : "Done" }
    }

    struct Model: Sendable, Equatable { var kind: String, name: String, strength: Double? }
    struct Source: Sendable, Equatable { var role: ImageSource.Role, filename: String }
    struct Problem: Sendable, Equatable { var category: String, severity: Int, text: String }

    /// One image the recipe was saved from. Runs of one workflow with other seeds share a recipe.
    struct Run: Identifiable, Sendable, Equatable {
        let id: Int64
        /// Nil once the image has left the library.
        var imageID: Int64?
        var filename: String
        var seed: Int64?
        var grade: Double?
        var letter: String?
        /// The one whose workflow and preview the recipe holds.
        var isShown: Bool
    }

    let id: Int64
    var state = State.toTry
    var note: String?
    var updatedAt = 0.0
    var filename = ""
    var madeAt: Double?
    var subject: String?
    var width: Int64?, height: Int64?
    var prompt: String?, negativePrompt: String?
    var model: String?, family: String?
    var seed: Int64?, steps: Int64?, cfg: Double?, sampler: String?, scheduler: String?
    var grade: Double?, letter: String?, summary: String?
    var hasPromptData = false, hasWorkflowData = false, hasPreview = false
    var models: [Model] = [], sources: [Source] = [], problems: [Problem] = []
    var runs: [Run] = []
    /// Everything the search looks through, prepared once.
    var searchBytes: [UInt8] = []

    var hasWorkflow: Bool { hasPromptData || hasWorkflowData }
    var loras: [Model] { models.filter { $0.kind == "lora" } }
    var title: String { prompt.flatMap { $0.isEmpty ? nil : $0 } ?? filename }

    /// The engine writes this part as JSON.
    mutating func readDetails(_ text: String?) {
        guard let text, let json = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return }
        models = (json["models"]?.array ?? []).compactMap { m in
            m["name"]?.string.map { Model(kind: m["kind"]?.string ?? "other", name: $0, strength: m["strength"]?.double) }
        }
        sources = (json["sources"]?.array ?? []).compactMap { s in
            s["filename"]?.string.map { Source(role: s["role"]?.string.flatMap(ImageSource.Role.init) ?? .unknown, filename: $0) }
        }
        problems = (json["issues"]?.array ?? []).compactMap { i in
            i["description"]?.string.map { Problem(category: i["category"]?.string ?? "other", severity: i["severity"]?.int ?? 0, text: $0) }
        }
    }

    mutating func finalize() {
        let parts = [filename, prompt, model, family, subject, note, summary].compactMap(\.self) + models.map(\.name) + sources.map(\.filename) + runs.map(\.filename)
        searchBytes = SearchText.bytes(parts.joined(separator: "\n"))
    }
}

/// The two texts ComfyUI puts into an image, exactly as they were in the file.
struct RecipeWorkflow: Sendable, Equatable {
    /// What ComfyUI's editor saves and opens.
    var editor: Data?
    /// What was run, for ComfyUI's API. The editor opens it too, but without the layout.
    var api: Data?

    var best: Data? { editor ?? api }
}

/// The engine makes recipes. The app changes only the note, the state and a missing preview, and deletes them.
extension LibraryDatabase {
    /// A library made by an earlier version has no recipes until the engine has opened it once.
    private var hasRecipes: Bool {
        get throws { try connection.query("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name IN ('recipes', 'recipe_images')") { $0.int(0) }.first == 2 }
    }

    func recipes() throws -> [Recipe] {
        guard try hasRecipes else { return [] }
        var runs: [Int64: [Recipe.Run]] = [:]
        _ = try connection.query("SELECT id, recipe_id, image_id, filename, seed, grade, letter, is_shown FROM recipe_images ORDER BY is_shown DESC, grade DESC, id") { row in
            runs[row.int(1), default: []].append(Recipe.Run(
                id: row.int(0), imageID: row.optInt(2), filename: row.text(3) ?? "", seed: row.optInt(4), grade: row.optDouble(5), letter: row.text(6), isShown: row.bool(7)))
        }
        return try connection.query("""
            SELECT id, state, note, updated_at, filename, made_at, subject, width, height, positive_prompt, negative_prompt, model_name, model_family,
                   seed, steps, cfg, sampler, scheduler, grade, letter, summary, prompt_data IS NOT NULL, workflow_data IS NOT NULL, preview IS NOT NULL, details
            FROM recipes ORDER BY updated_at DESC, id DESC
            """) { row in
            var r = Recipe(id: row.int(0))
            r.state = row.text(1).flatMap(Recipe.State.init) ?? .toTry
            r.note = row.text(2)
            r.updatedAt = row.double(3)
            r.filename = row.text(4) ?? ""
            r.madeAt = row.optDouble(5)
            r.subject = row.text(6)
            (r.width, r.height) = (row.optInt(7), row.optInt(8))
            (r.prompt, r.negativePrompt) = (row.text(9), row.text(10))
            (r.model, r.family) = (row.text(11), row.text(12))
            (r.seed, r.steps, r.cfg, r.sampler, r.scheduler) = (row.optInt(13), row.optInt(14), row.optDouble(15), row.text(16), row.text(17))
            (r.grade, r.letter, r.summary) = (row.optDouble(18), row.text(19), row.text(20))
            (r.hasPromptData, r.hasWorkflowData, r.hasPreview) = (row.bool(21), row.bool(22), row.bool(23))
            r.readDetails(row.text(24))
            r.runs = runs[r.id] ?? []
            r.finalize()
            return r
        }
    }

    func recipePreview(_ id: Int64) throws -> Data? {
        try connection.query("SELECT preview FROM recipes WHERE id = ?", [.int(id)]) { $0.data(0) }.first ?? nil
    }

    func recipeWorkflow(_ id: Int64) throws -> RecipeWorkflow {
        /// The engine packs them as raw DEFLATE, which is what Foundation calls zlib.
        func unpack(_ data: Data?) throws -> Data? { try data.map { try ($0 as NSData).decompressed(using: .zlib) as Data } }
        return try connection.query("SELECT workflow_data, prompt_data FROM recipes WHERE id = ?", [.int(id)]) {
            RecipeWorkflow(editor: try unpack($0.data(0)), api: try unpack($0.data(1)))
        }.first ?? RecipeWorkflow()
    }

    func setRecipeNote(_ id: Int64, _ note: String?) throws { try connection.run("UPDATE recipes SET note = ? WHERE id = ?", [SQLValue(note), .int(id)]) }

    func setRecipeState(_ ids: [Int64], _ state: Recipe.State) throws {
        try connection.transaction { for id in ids { try connection.run("UPDATE recipes SET state = ? WHERE id = ?", [.text(state.rawValue), .int(id)]) } }
    }

    func deleteRecipes(_ ids: [Int64]) throws {
        try connection.transaction { for id in ids { try connection.run("DELETE FROM recipes WHERE id = ?", [.int(id)]) } }
    }

    /// For an image whose file couldn't be read. Never replaces a preview.
    func addRecipePreview(_ data: Data, image: Int64) throws {
        try connection.run("UPDATE recipes SET preview = ? WHERE preview IS NULL AND id IN (SELECT recipe_id FROM recipe_images WHERE image_id = ? AND is_shown = 1)",
                           [.data(data), .int(image)])
    }
}
