import AppKit
import Observation

/// Prompt from Image: the model on this Mac writes a prompt from an image, and a workflow takes it to ComfyUI.
///
/// Every question to the engine has a process of its own, so this also works during a long analysis.
@MainActor @Observable
final class PromptMaker {
    enum Mode: String, CaseIterable, Identifiable {
        case text, edit
        var id: Self { self }
        var label: String { self == .text ? "New Image" : "Change This Image" }
    }

    enum Part: String, CaseIterable, Identifiable {
        case background, character, clothing, item
        var id: Self { self }
        var label: String { switch self { case .background: "Background"; case .character: "Character"; case .clothing: "Clothing"; case .item: "Something Else" } }
        var example: String {
            switch self {
            case .background: "A snowy mountain village at night"
            case .character: "An older man with a gray beard and kind eyes"
            case .clothing: "A red raincoat and yellow boots"
            case .item: "A bunch of white tulips"
            }
        }
    }

    enum Style: String, Identifiable {
        case instruction, sentences, tags
        var id: Self { self }
        var label: String { switch self { case .instruction: "Edit instruction"; case .sentences: "Description"; case .tags: "Tags" } }
        var hint: String {
            switch self {
            case .instruction: "For editing models, such as Qwen Image Edit, Flux Kontext and Flux 2."
            case .sentences: "For models that read whole sentences, such as Flux, Qwen Image and Z-Image."
            case .tags: "For models that read keywords, such as SDXL, SD 1.5, Pony and Illustrious."
            }
        }
        static func choices(_ mode: Mode) -> [Style] { mode == .text ? [.sentences, .tags] : [.instruction, .sentences, .tags] }
    }

    /// A node of the workflow that an image goes into.
    struct Slot: Identifiable, Equatable { let node: String, title: String, file: String; var id: String { node } }

    enum Workflow: Equatable {
        case reading, missing(String)
        /// `opens`: ComfyUI's window can show it. Otherwise it can only be run.
        case ready(slots: [Slot], opens: Bool)

        var slots: [Slot] { if case .ready(let slots, _) = self { slots } else { [] } }
    }

    struct Server: Equatable { let address: String, version: String?, isHere: Bool }
    enum Connection: Equatable { case looking, none, problem(String), found(Server) }

    enum Delivery: String { case save, run }

    // MARK: What the person chose

    private(set) var imageID: Int64?
    var mode = Mode.text { didSet { if mode != oldValue { edited() } } }
    var part = Part.background { didSet { if part != oldValue { edited() } } }
    var item = ""
    var wish = ""
    private var chosenStyle: Style?
    /// The written prompt, which the person can change.
    var prompt = ""
    /// Nil uses the image's own workflow.
    private(set) var recipeID: Int64?
    var slot = ""

    // MARK: What is going on

    private(set) var writingSince: Date?
    private(set) var problem: String?
    private(set) var workflow = Workflow.reading
    private(set) var connection = Connection.looking
    private(set) var delivering: Delivery?
    private(set) var message: Notice?
    /// Waiting for a yes, because the ComfyUI isn't on this Mac.
    var question: Delivery?

    @ObservationIgnored weak var app: AppModel?
    @ObservationIgnored private var engines: [UUID: EngineClient] = [:]
    @ObservationIgnored private var writing: Task<Void, Never>?
    @ObservationIgnored private var reading: Task<Void, Never>?
    /// Its copy was downloaded from iCloud for this and goes again afterwards.
    @ObservationIgnored private var borrowedPath: String?

    /// The addresses that need no question. A yes for prompts and workflows never covers images.
    static let addressKey = "app_comfy_address", trustedKey = "app_comfy_trusted", trustedImagesKey = "app_comfy_trusted_images"

    // MARK: Opening and closing

    func open(_ id: Int64) {
        guard let app, app.phase == .ready, let image = app.item(id), [.present, .cloudOnly].contains(image.status) else { return }
        if id != imageID {
            (imageID, prompt, recipeID, slot, chosenStyle, problem) = (id, "", nil, "", nil, nil)
        }
        message = nil
        if app.borrowed[image.path] == nil, !app.cloudDownload.isLocal(image.path), let stamp = app.cloudDownload.stamp(image.path) {
            if let text = app.spaceProblem(for: [image]) {
                app.alert = AlertMessage(title: "Not enough space", text: text)
                return
            }
            app.borrowed[image.path] = stamp  // removed even if the app quits partway
            borrowedPath = image.path
        }
        app.log.count("prompt.open")
        app.sheet = .prompt(id)
        readWorkflow()
        look()
    }

    /// The prompt stays, in case the same image is opened again.
    func close() {
        writing?.cancel()
        reading?.cancel()
        question = nil
        let engines = Array(engines.values), path = borrowedPath, id = imageID
        borrowedPath = nil
        Task {
            for engine in engines { await engine.cancel() }
            while !self.engines.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
            guard let app, let path, let id, borrowedPath != path else { return }
            // A running analysis that wants this image removes the copy itself when it's done.
            if app.job == nil || app.inQueue([id]).isEmpty && app.live?.imageID != id { app.returnBorrowed([path]) }
        }
    }

    /// For quitting, and before the library moves.
    func stop() async {
        close()
        let limit = ContinuousClock.now + .seconds(2)
        while !engines.isEmpty, ContinuousClock.now < limit { try? await Task.sleep(for: .milliseconds(20)) }
        await kill()
    }

    func kill() async { for engine in engines.values { await engine.kill() } }

    // MARK: Writing

    /// The kind of text the workflow's model understands, until the person picks another.
    var style: Style {
        get {
            if let chosenStyle, Style.choices(mode).contains(chosenStyle) { return chosenStyle }
            if ["SDXL", "SD 1.5", "Pony", "Illustrious"].contains(family) { return .tags }
            return mode == .text ? .sentences : .instruction
        }
        set { chosenStyle = newValue }
    }

    private var family: String { (recipeID.flatMap { app?.recipes.recipe($0)?.family } ?? imageID.flatMap { app?.item($0)?.family }) ?? "" }

    var canWrite: Bool {
        writingSince == nil && (mode == .text || !wish.isBlank && (part != .item || !item.isBlank))
    }

    func write() {
        guard canWrite, let imageID else { return }
        (writingSince, problem, message) = (.now, nil, nil)
        app?.log.count("prompt.write.\(mode.rawValue)")
        writing = Task {
            defer { writingSince = nil }
            do {
                let result = try await ask(["describe"], ["image_id": .number(Double(imageID)), "mode": .string(mode.rawValue), "style": .string(style.rawValue),
                                                          "replace": .string(mode == .edit ? part.rawValue : ""), "item": .string(item), "wish": .string(wish)])
                if let text = result?["prompt"]?.string, self.imageID == imageID { prompt = text }
            } catch { problem = AppModel.plain(error) }
        }
    }

    func stopWriting() { writing?.cancel() }

    private func edited() { problem = nil }

    // MARK: The workflow

    /// Recipes whose workflow can be filled in. To change an image, it has to take one.
    var recipeChoices: [Recipe] {
        (app?.recipes.all ?? []).filter { $0.hasPromptData && (mode == .text || !$0.sources.isEmpty) }.sorted { $0.updatedAt > $1.updatedAt }
    }

    func choose(recipe: Int64?) {
        guard recipe != recipeID else { return }
        (recipeID, slot) = (recipe, "")
        readWorkflow()
    }

    private func readWorkflow() {
        reading?.cancel()
        workflow = .reading
        reading = Task {
            var found: Workflow
            do {
                guard let result = try await ask(["workflow", "look"], request) else { return }
                let slots = (result["slots"]?.array ?? []).compactMap { s in s["node"]?.string.map { Slot(node: $0, title: s["title"]?.string ?? $0, file: s["file"]?.string ?? "") } }
                found = .ready(slots: slots, opens: result["opens"]?.bool == true)
            } catch { found = .missing(AppModel.plain(error)) }
            guard !Task.isCancelled else { return }
            workflow = found
            if !found.slots.contains(where: { $0.node == slot }) { slot = found.slots.first?.node ?? "" }
        }
    }

    /// Why nothing can be sent or saved now, or nil.
    var workflowProblem: String? {
        switch workflow {
        case .reading: nil
        case .missing(let text): text
        case .ready(let slots, _):
            mode == .edit && slots.isEmpty ? "This workflow takes no input image, so it can’t change one. Choose a recipe of an image that was made from another." : nil
        }
    }

    var canDeliver: Bool {
        guard case .ready = workflow, workflowProblem == nil, delivering == nil, writingSince == nil else { return false }
        return !prompt.isBlank
    }

    /// Only the window needs the editor's layout. Running doesn't.
    var canAdd: Bool { if case .ready(_, let opens) = workflow { canDeliver && opens } else { false } }

    private var request: [String: JSONValue] {
        var q: [String: JSONValue] = ["image_id": .number(Double(imageID ?? 0)), "prompt": .string(prompt), "uses_image": .bool(mode == .edit), "slot": .string(slot)]
        if let recipeID { q["recipe_id"] = .number(Double(recipeID)) }
        return q
    }

    func saveWorkflow() async {
        guard canDeliver else { return }
        do {
            guard let result = try await ask(["workflow", "export"], request), let text = result["editor"]?.string ?? result["api"]?.string else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = (result["name"]?.string ?? "Workflow") + ".json"
            panel.allowedContentTypes = [.json]
            panel.message = "ComfyUI opens this file when you drag it into its window."
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try Data(text.utf8).write(to: url, options: .atomic)
            message = Notice(text: "Saved. Drag it into ComfyUI’s window to open it.\(mode == .edit ? " Then choose this image in its Load Image node." : "")")
        } catch { message = Notice(text: AppModel.plain(error), isProblem: true) }
    }

    // MARK: ComfyUI

    /// Empty looks on this Mac.
    var address: String { app?.setting(Self.addressKey) ?? "" }

    func setAddress(_ text: String) {
        app?.setSetting(Self.addressKey, text.trimmingCharacters(in: .whitespacesAndNewlines))
        look()
    }

    func look() {
        connection = .looking
        question = nil  // it was about the ComfyUI found before
        let address = address
        Task {
            var found: Connection
            do {
                guard let result = try await ask(["comfy"], ["address": .string(address)]) else { return }
                let servers = (result["found"]?.array ?? []).compactMap { s in
                    s["address"]?.string.map { Server(address: $0, version: s["version"]?.string, isHere: s["here"]?.bool == true) }
                }
                found = servers.first.map(Connection.found) ?? .none
            } catch { found = .problem(AppModel.plain(error)) }
            if address == self.address { connection = found }
        }
    }

    var server: Server? { if case .found(let server) = connection { server } else { nil } }

    /// Asks first when something would leave this Mac.
    func deliver(_ delivery: Delivery) {
        guard let server, delivery == .run ? canDeliver : canAdd else { return }
        if server.isHere || app?.setting(mode == .edit ? Self.trustedImagesKey : Self.trustedKey) == server.address { send(delivery, to: server) } else { question = delivery }
    }

    func confirm(_ delivery: Delivery, always: Bool) {
        question = nil
        guard let server else { return }
        if always {
            app?.setSetting(Self.trustedKey, server.address)
            if mode == .edit { app?.setSetting(Self.trustedImagesKey, server.address) }
        }
        send(delivery, to: server)
    }

    var warning: String {
        guard let server else { return "" }
        return "\(mode == .edit ? "This image, the prompt and the workflow leave" : "The prompt and the workflow leave") this Mac and go to \(server.address). A workflow also holds the names of the files it uses."
            + (server.address.hasPrefix("http://") ? " The connection isn’t encrypted, so only use it in a network you trust." : "")
            + " ComfyUI has no login of its own, so anyone who can open that address may see them."
    }

    private func send(_ delivery: Delivery, to server: Server) {
        (delivering, message) = (delivery, nil)
        var q = request
        q["address"] = .string(server.address)
        q["may_leave"] = .bool(!server.isHere)  // only after a yes, now or for this address before
        q["image_may_leave"] = .bool(!server.isHere && mode == .edit)
        app?.log.count("prompt.\(delivery.rawValue)")
        Task {
            defer { delivering = nil }
            do {
                guard let result = try await ask(["workflow", delivery.rawValue], q) else { return }
                if delivery == .save {
                    message = Notice(text: "Added to ComfyUI as “\(result["name"]?.string ?? "")”. Open it from the Workflows list there. If it isn’t in the list yet, refresh the list.")
                } else if let missing = result["partly"]?.string {
                    message = Notice(text: "ComfyUI runs only a part of this workflow. \(missing)", isProblem: true)
                } else {
                    message = Notice(text: "Sent. ComfyUI makes the image now, or as soon as its queue gets to it. It is saved in ComfyUI’s output folder.")
                }
            } catch { message = Notice(text: AppModel.plain(error), isProblem: true) }
        }
    }

    // MARK: The engine

    /// Nil when it was stopped. The question goes in on standard input, because prompts are private.
    private func ask(_ command: [String], _ question: [String: JSONValue]) async throws -> JSONValue? {
        guard let app else { return nil }
        await app.finishWrites()  // the model chosen in Settings
        if let borrowedPath { await CloudPreviews.shared.willDownload([borrowedPath]) }
        try Task.checkCancellation()
        let id = UUID(), engine = EngineClient()
        engines[id] = engine
        defer { engines[id] = nil }
        let text = String(decoding: try JSONEncoder().encode(question), as: UTF8.self)
        return try await withTaskCancellationHandler {
            var result: JSONValue?
            for try await event in try await app.launch(command, on: engine, keys: ["request": text]) {
                if case .result(let value) = event { result = value }
            }
            return result
        } onCancel: { Task { await engine.kill() } }  // it changes nothing in the library, so there is nothing to finish
    }
}

private extension String {
    var isBlank: Bool { allSatisfy(\.isWhitespace) }
}
