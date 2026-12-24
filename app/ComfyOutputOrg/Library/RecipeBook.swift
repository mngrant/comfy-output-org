import AppKit
import Observation

/// The recipes in the library: saving them from images, and what the Recipes list shows.
///
/// Saving has an engine process of its own, so it also works during a long analysis.
@MainActor @Observable
final class RecipeBook {
    private(set) var all: [Recipe] = []
    /// The recipe of each image that is still in the library.
    private(set) var ofImage: [Int64: Int64] = [:]
    /// Images whose recipe is being saved.
    private(set) var saving: Set<Int64> = []

    // MARK: The list

    var state: Recipe.State? = .toTry
    /// Nil shows every model.
    var model: String?
    var selection: Set<Int64> = []
    private var anchor: Int64?
    /// Waiting for a yes.
    var deleteRequest: [Int64]?

    // MARK: What is going on

    struct Progress {
        var done = 0
        var total: Int
        var isDownloading = false
        var isStopping = false
    }
    private(set) var progress: Progress?
    var message: Notice?

    /// Images whose workflow is only in iCloud. Nothing is downloaded until the person has chosen.
    struct CloudQuestion { var ids: [Int64], picked: Bool, trashes: Bool }
    var cloudQuestion: CloudQuestion?

    enum Cloud { case ask, download, withoutWorkflow }
    private struct Request { var ids: [Int64], picked: Bool, cloud: Cloud }
    private struct Result { var left: [Int64] = [], failed: [Int64] = [], isComplete = false }

    @ObservationIgnored weak var app: AppModel?
    @ObservationIgnored let engine = EngineClient()
    @ObservationIgnored private var waiting: [Request] = []
    @ObservationIgnored private var worker: Task<Void, Never>?

    // MARK: Reading

    func load() async {
        guard let database = app?.database, let recipes = try? await database.recipes() else { return }
        all = recipes
        ofImage = Dictionary(recipes.flatMap { r in r.runs.compactMap { run in run.imageID.map { ($0, r.id) } } }, uniquingKeysWith: { a, _ in a })
        selection.formIntersection(recipes.map(\.id))
        if let model, !models.contains(model) { self.model = nil }
    }

    func recipe(_ id: Int64) -> Recipe? { all.first { $0.id == id } }

    var models: [String] { Set(all.compactMap(\.model)).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    func shown(search: String) -> [Recipe] {
        let search = SearchText(search)
        return all.filter { (state == nil || $0.state == state) && (model == nil || $0.model == model) && search.matches($0.searchBytes) }
    }

    func click(_ id: Int64, among order: [Int64], command: Bool, shift: Bool) {
        if shift, let anchor, let a = order.firstIndex(of: anchor), let b = order.firstIndex(of: id) {
            selection = Set(order[min(a, b)...max(a, b)])
            return
        }
        if command { if selection.remove(id) == nil { selection.insert(id) } } else { selection = [id] }
        anchor = id
    }

    func preview(_ id: Int64) async -> Data? { try? await app?.database?.recipePreview(id) }
    func workflow(_ id: Int64) async -> RecipeWorkflow? { try? await app?.database?.recipeWorkflow(id) }

    /// The images of a recipe that are still in the library, the one it shows first.
    func originals(_ recipe: Recipe) -> [Int64] {
        recipe.runs.compactMap(\.imageID).filter { [.present, .cloudOnly].contains(app?.item($0)?.status) }
    }

    /// From an image to its recipe.
    func show(image: Int64) {
        guard let app, let id = ofImage[image] else { return }
        app.closeViewer()
        (state, model) = (nil, nil)
        app.query.search = ""
        app.show(.recipes)
        app.showInspector = true
        selection = [id]
    }

    /// And back.
    func showInLibrary(_ image: Int64) async {
        guard let app, app.item(image) != nil else { return }
        app.query.search = ""
        app.show(.smart(.all))
        await app.settle()
        app.click(image, command: false, shift: false)
        app.openViewer(image)
    }

    // MARK: Changing

    func setNote(_ id: Int64, _ text: String) async {
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        await change { try await $0.setRecipeNote(id, note.isEmpty ? nil : note) }
    }

    func set(_ state: Recipe.State, for ids: [Int64]) async { await change { try await $0.setRecipeState(ids, state) } }

    func delete(_ ids: [Int64]) async { await change { try await $0.deleteRecipes(ids) } }

    private func change(_ body: @Sendable (LibraryDatabase) async throws -> Void) async {
        guard let app, let database = app.database else { return }
        do { try await body(database) } catch { app.alert = AlertMessage(title: "That change wasn’t saved", text: AppModel.plain(error)) }
        await load()
    }

    // MARK: Saving

    /// For images the person picked. A recipe then shows the picked image, and is one to try again.
    func save(_ ids: [Int64]) { enqueue(Request(ids: ids, picked: true, cloud: .ask)) }

    /// Answers `cloudQuestion`.
    func answer(_ question: CloudQuestion, _ cloud: Cloud) {
        if question.trashes {
            Task { await saveAndTrash(question.ids, cloud: cloud) }
        } else {
            enqueue(Request(ids: question.ids, picked: question.picked, cloud: cloud))
        }
    }

    /// An image goes to the Trash only when its recipe is saved.
    func saveAndTrash(_ ids: [Int64], cloud: Cloud = .ask) async {
        guard let app, !ids.isEmpty else { return }
        await finish()
        let work = Task { await run(Request(ids: ids, picked: false, cloud: cloud), trashes: true) }
        worker = Task { _ = await work.value }  // so that quitting and moving the library wait for it
        let result = await work.value
        worker = nil
        startWorker()
        guard result.isComplete else { return }
        let kept = Set(result.left + result.failed)
        await app.trash(ids.filter { !kept.contains($0) })
        if cloud == .ask, !result.left.isEmpty { cloudQuestion = CloudQuestion(ids: result.left, picked: false, trashes: true) }
    }

    private func enqueue(_ request: Request) {
        guard app?.phase == .ready, !request.ids.isEmpty else { return }
        saving.formUnion(request.ids)
        // Images picked one after another while the engine is busy go together in its next run.
        if request.cloud == .ask, let last = waiting.last, last.cloud == .ask, last.picked == request.picked {
            waiting[waiting.count - 1].ids = last.ids.filter { !request.ids.contains($0) } + request.ids
        } else {
            waiting.append(request)
        }
        startWorker()
    }

    private func startWorker() {
        guard worker == nil, !waiting.isEmpty else { return }
        worker = Task {
            while !waiting.isEmpty { _ = await run(waiting.removeFirst(), trashes: false) }
            worker = nil
        }
    }

    private func run(_ request: Request, trashes: Bool) async -> Result {
        guard let app, app.database != nil else { return Result() }
        await app.finishWrites()  // the subject and notes go into the recipe
        let ids = request.ids
        saving.formUnion(ids)
        progress = Progress(total: ids.count, isDownloading: request.cloud == .download)
        defer {
            progress = nil
            saving.subtract(ids)
        }
        var arguments = ["save-recipes"] + (request.picked ? ["--picked"] : [])
        var borrowed: [String: String] = [:]
        switch request.cloud {
        case .ask: break
        case .withoutWorkflow: arguments.append("--without-file")
        case .download:
            let files = app.cloudOnly(ids).compactMap(app.item)
            if let problem = app.spaceProblem(for: files) {
                app.alert = AlertMessage(title: "Not enough space", text: problem)
                return Result()
            }
            arguments.append("--include-cloud")
            // Copies that are here already, or that an analysis is using, aren't this one's to remove.
            for path in files.map(\.path) where !app.cloudDownload.isLocal(path) && app.borrowed[path] == nil { borrowed[path] = app.cloudDownload.stamp(path) }
            app.borrowed.merge(borrowed) { old, _ in old }  // removed even if the app quits partway
            await CloudPreviews.shared.willDownload(files.map(\.path))
        }
        var values: JSONValue?, notes: [String] = []
        do {
            let file = try app.writeIDs(ids)
            defer { try? FileManager.default.removeItem(at: file) }
            for try await event in try await app.launch(arguments + ["--ids-file", file.path], on: engine) {
                switch event {
                case .progress(let done, _, _, _): progress?.done = done
                case .warning(let text, let path): notes.append([path.map { ($0 as NSString).lastPathComponent }, text].compactMap(\.self).joined(separator: ": "))
                case .result(let result): values = result
                default: break
                }
            }
        } catch {
            app.alert = AlertMessage(title: "The recipe couldn’t be saved", text: AppModel.plain(error))
        }
        if !borrowed.isEmpty { app.returnBorrowed(Array(borrowed.keys)) }
        guard let values else {
            await load()
            if progress?.isStopping == true { message = Notice(text: "Stopped. The recipes saved so far were kept.\(trashes ? " Nothing was moved to the Trash." : "")") }
            return Result()
        }
        func list(_ key: String) -> [Int64] { (values[key]?.array ?? []).compactMap { $0.int.map(Int64.init) } }
        for id in list("no_preview") {
            guard let item = app.item(id), let data = await app.previews.file(id, version: item.modifiedAt, acceptsCloud: true)?.read() else { continue }
            try? await app.database?.addRecipePreview(data, image: id)
        }
        await load()
        let result = Result(left: list("left"), failed: list("failed"), isComplete: true)
        if request.cloud == .ask, !trashes, !result.left.isEmpty { cloudQuestion = CloudQuestion(ids: result.left, picked: request.picked, trashes: false) }
        message = Self.summary(values, of: ids.count, left: request.cloud == .ask ? 0 : result.left.count, trashes: trashes, notes: notes)
        return result
    }

    /// Nil when the mark on the image says it all.
    private static func summary(_ values: JSONValue, of count: Int, left: Int, trashes: Bool, notes: [String]) -> Notice? {
        let saved = values["saved"]?.int ?? 0, recipes = values["recipes"]?.int ?? 0, bare = values["no_workflow"]?.int ?? 0
        let problems = (values["failed"]?.array?.count ?? 0) + left
        guard count > 1 || bare > 0 || problems > 0 || trashes else { return nil }
        var text = saved == 0 ? "No recipe was saved." : saved == recipes ? "Saved \(AppModel.count(recipes, "recipe"))."
            : "Saved \(AppModel.count(recipes, "recipe")) from \(AppModel.count(saved, "image"))."
        if bare > 0 { text += count == 1 ? " Its workflow couldn’t be read, so the recipe has only what the library knows." : " \(AppModel.count(bare, "image")) had no readable workflow, so only what the library knows was saved for \(bare == 1 ? "it" : "them")." }
        if problems > 0 { text += " \(AppModel.count(problems, "image")) couldn’t be read\(trashes ? " and stayed where \(problems == 1 ? "it was" : "they were")" : "")." }
        return Notice(text: text, details: notes, isProblem: problems > 0)
    }

    // MARK: Stopping

    func requestStop() {
        waiting = []
        progress?.isStopping = true
        Task { await engine.cancel() }
    }

    /// Waits for everything to be saved.
    func finish() async { while let task = worker { await task.value; await Task.yield() } }

    /// For quitting. A download would take too long to wait for.
    func stop() async {
        removeDraggedFiles()
        guard worker != nil else { return }
        if progress?.isDownloading == true { requestStop() }
        await finish()
    }

    // MARK: Taking the workflow out

    /// What a saved workflow is called.
    static func fileName(_ recipe: Recipe) -> String { (recipe.filename as NSString).deletingPathExtension + ".json" }

    func chooseWhereToSave(_ data: Data, of recipe: Recipe) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.fileName(recipe)
        panel.allowedContentTypes = [.json]
        panel.message = "ComfyUI opens this file when you drag it into its window."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try data.write(to: url, options: .atomic) } catch {
            app?.alert = AlertMessage(title: "The workflow couldn’t be saved", text: "Choose another folder, or check that this disk isn’t full.")
        }
    }

    /// A browser takes only real files, so dragging needs one. It is removed soon after, and at the next launch at the latest.
    func fileToDrag(_ data: Data, of recipe: Recipe) -> URL? {
        guard let folder = dragFolder?.appending(path: UUID().uuidString) else { return nil }
        let url = folder.appending(path: Self.fileName(recipe))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: url)
        } catch { return nil }
        Task {
            try? await Task.sleep(for: .seconds(120))
            try? FileManager.default.removeItem(at: folder)
        }
        return url
    }

    private var dragFolder: URL? { app?.workFolder.appending(path: "imageorg-dragged-workflows") }

    func removeDraggedFiles() {
        guard let dragFolder, !ComfyOutputOrgApp.isTesting else { return }  // tests share the temporary folder
        try? FileManager.default.removeItem(at: dragFolder)
    }
}
