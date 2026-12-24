import SwiftUI

/// Everything saved to try again. Search is the window's own search field.
struct RecipesView: View {
    @Environment(AppModel.self) private var model
    private static let size = 190.0

    var body: some View {
        let book = model.recipes, shown = book.shown(search: model.query.search)
        VStack(spacing: 0) {
            RecipeFilterBar()
            Divider()
            if shown.isEmpty {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.size, maximum: .infinity), spacing: 14, alignment: .top)], spacing: 14) {
                        ForEach(shown) { recipe in
                            RecipeCard(recipe: recipe, isSelected: book.selection.contains(recipe.id)) { command, shift in
                                book.click(recipe.id, among: shown.map(\.id), command: command, shift: shift)
                                model.showInspector = true
                            }
                        }
                    }
                    .padding(16)
                    .background { Color.clear.contentShape(.rect).onTapGesture { book.selection = [] } }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var empty: some View {
        if model.recipes.all.isEmpty {
            ContentUnavailableView {
                Label("No Recipes Yet", systemImage: "bookmark")
            } description: {
                Text("A recipe keeps an image’s workflow, prompt, settings and a small preview, so you can delete the image and still try it again.\n\nSelect images and press S to save their recipes, or R to reject them and save their recipes.")
            }
        } else {
            ContentUnavailableView {
                Label("No Matching Recipes", systemImage: "bookmark")
            } description: {
                Text(model.recipes.state == .toTry ? "Nothing left to try here." : "Try another search or filter.")
            } actions: {
                Button("Show All Recipes") {
                    (model.recipes.state, model.recipes.model, model.query.search) = (nil, nil, "")
                }
            }
        }
    }
}

private struct RecipeFilterBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var book = model.recipes
        HStack(spacing: 14) {
            Picker("State", selection: $book.state) {
                ForEach(Recipe.State.allCases, id: \.self) { state in
                    Text("\(state.label) (\(book.all.count { $0.state == state }.formatted()))").tag(Recipe.State?.some(state))
                }
                Text("All").tag(Recipe.State?.none)
            }
            .pickerStyle(.segmented)
            .fixedSize()
            Picker("Model", selection: $book.model) {
                Text("Every Model").tag(String?.none)
                Divider()
                ForEach(book.models, id: \.self) { Text($0).tag(String?.some($0)) }
            }
            .frame(maxWidth: 240, alignment: .leading)
            Spacer(minLength: 0)
        }
        .labelsHidden()
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
    }
}

private struct RecipeCard: View {
    @Environment(AppModel.self) private var model
    let recipe: Recipe
    let isSelected: Bool
    let click: (_ command: Bool, _ shift: Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RecipePreview(recipe: recipe)
                .frame(height: 170)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .topLeading) { GradeBadge(letter: recipe.letter, grade: recipe.grade).padding(6) }
                .overlay(alignment: .topTrailing) {
                    if recipe.state == .done {
                        Text("Done").font(.caption.weight(.medium)).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.regularMaterial, in: .rect(cornerRadius: 5)).padding(6)
                    }
                }
                .clipShape(.rect(cornerRadius: 6))
            Text(recipe.title).lineLimit(2, reservesSpace: true)
            HStack(spacing: 6) {
                Text(recipe.model ?? "Unknown model").lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if recipe.runs.count > 1 { Text(AppModel.count(recipe.runs.count, "image")).fixedSize() }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            if let note = recipe.note {
                Label(note, systemImage: "arrow.turn.down.right").font(.callout).lineLimit(2)
            }
            if !recipe.hasWorkflow {
                Label("No workflow", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background(.background.secondary, in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 2) }
        .contentShape(.rect)
        .onTapGesture {
            NSApp.keyWindow?.makeFirstResponder(nil)
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            click(flags.contains(.command), flags.contains(.shift))
        }
        .contextMenu { RecipeMenu(ids: isSelected ? Array(model.recipes.selection) : [recipe.id]) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([recipe.title, recipe.model, recipe.letter.map { "grade \($0)" }, recipe.state.label, recipe.note.map { "Next: \($0)" }].compactMap(\.self).joined(separator: ", "))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { click(false, false) }
    }
}

private struct RecipePreview: View {
    @Environment(AppModel.self) private var model
    let recipe: Recipe
    @State private var image: CGImage?

    private struct Request: Equatable { let id: Int64; let version: Double; let exists: Bool }

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary.opacity(0.5))
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else if !recipe.hasPreview {
                Label("No preview", systemImage: "photo").labelStyle(.iconOnly).font(.title).foregroundStyle(.tertiary)
            }
        }
        .task(id: Request(id: recipe.id, version: recipe.updatedAt, exists: recipe.hasPreview)) {
            guard recipe.hasPreview, let data = await model.recipes.preview(recipe.id) else { return image = nil }
            image = await Self.decode(data)
        }
    }

    @concurrent private static func decode(_ data: Data) async -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) }
    }
}

private struct RecipeMenu: View {
    @Environment(AppModel.self) private var model
    let ids: [Int64]

    var body: some View {
        let book = model.recipes, recipes = ids.compactMap(book.recipe)
        if recipes.count == 1, let recipe = recipes.first {
            Button("Copy Prompt") { model.copy(recipe.prompt ?? "") }.disabled(recipe.prompt == nil)
            Button("Copy Workflow") { Task { await book.workflow(recipe.id)?.best.map { model.copy(String(decoding: $0, as: UTF8.self)) } } }
                .disabled(!recipe.hasWorkflow)
            Button("Save Workflow…") { Task { if let data = await book.workflow(recipe.id)?.best { book.chooseWhereToSave(data, of: recipe) } } }
                .disabled(!recipe.hasWorkflow)
            if let original = book.originals(recipe).first {
                Button("Show Image in Library") { Task { await book.showInLibrary(original) } }
            }
            Divider()
        }
        if recipes.contains(where: { $0.state == .toTry }) { Button("Mark as Done") { Task { await book.set(.done, for: ids) } } }
        if recipes.contains(where: { $0.state == .done }) { Button("Mark as To Try") { Task { await book.set(.toTry, for: ids) } } }
        Divider()
        Button(ids.count == 1 ? "Delete Recipe…" : "Delete \(ids.count.formatted()) Recipes…") { book.deleteRequest = ids }
    }
}

// MARK: - Details

/// Takes the inspector's place while the recipes are shown.
struct RecipeInspector: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let recipes = model.recipes.selection.compactMap(model.recipes.recipe)
        if recipes.count == 1, let recipe = recipes.first {
            ScrollView { RecipeDetails(recipe: recipe).id(recipe.id).padding(14) }
        } else if recipes.isEmpty {
            ContentUnavailableView("No Recipe Selected", systemImage: "bookmark", description: Text("Select a recipe to see its prompt, settings and workflow."))
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text("\(recipes.count.formatted()) recipes selected").font(.headline)
                Button("Mark as Done") { Task { await model.recipes.set(.done, for: recipes.map(\.id)) } }
                Button("Mark as To Try") { Task { await model.recipes.set(.toTry, for: recipes.map(\.id)) } }
                Button("Delete Recipes…") { model.recipes.deleteRequest = recipes.map(\.id) }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

private struct RecipeDetails: View {
    @Environment(AppModel.self) private var model
    let recipe: Recipe
    @State private var workflow: RecipeWorkflow?

    private var book: RecipeBook { model.recipes }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            RecipePreview(recipe: recipe)
                .frame(maxWidth: .infinity)
                .frame(height: 260)
                .clipShape(.rect(cornerRadius: 6))
            RecipeNote(recipe: recipe)
            workflowSection
            if recipe.letter != nil || !recipe.problems.isEmpty { wrong }
            if let prompt = recipe.prompt, !prompt.isEmpty {
                InspectorSection(title: "Prompt") {
                    Text(prompt).textSelection(.enabled)
                    Button("Copy Prompt", systemImage: "doc.on.doc") { model.copy(prompt) }.controlSize(.small)
                }
            }
            if let negative = recipe.negativePrompt, !negative.isEmpty {
                InspectorSection(title: "Negative Prompt") {
                    Text(negative).textSelection(.enabled)
                    Button("Copy Negative Prompt", systemImage: "doc.on.doc") { model.copy(negative) }.controlSize(.small)
                }
            }
            if !facts.isEmpty { InspectorSection(title: "Generation") { FactGrid(rows: facts) } }
            if !recipe.loras.isEmpty {
                InspectorSection(title: recipe.loras.count == 1 ? "LoRA" : "LoRAs") {
                    ForEach(Array(recipe.loras.enumerated()), id: \.offset) { _, lora in
                        HStack(alignment: .firstTextBaseline) {
                            Text(lora.name).textSelection(.enabled)
                            Spacer(minLength: 8)
                            if let strength = lora.strength {
                                Text(strength.formatted(.number.precision(.fractionLength(0...2)))).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                }
            }
            if !recipe.sources.isEmpty {
                InspectorSection(title: recipe.sources.count == 1 ? "Source Image" : "Source Images") {
                    ForEach(Array(recipe.sources.enumerated()), id: \.offset) { _, source in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(source.filename).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                            Text(source.role.label).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            images
            Button("Delete Recipe…", role: .destructive) { book.deleteRequest = [recipe.id] }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: recipe.updatedAt) { workflow = await book.workflow(recipe.id) }
    }

    private var facts: [(String, String)] {
        [("Model", recipe.model), ("Family", recipe.family), ("Seed", recipe.seed.map { String($0) }), ("Steps", recipe.steps.map { String($0) }),
         ("CFG", recipe.cfg.map { $0.formatted(.number.precision(.fractionLength(0...2))) }), ("Sampler", recipe.sampler), ("Scheduler", recipe.scheduler),
         ("Size", recipe.width.flatMap { w in recipe.height.map { "\(w) × \($0)" } }), ("Subject", recipe.subject),
         ("Created", recipe.madeAt.map { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened) })]
            .compactMap { label, value in value.map { (label, $0) } }
    }

    private var workflowSection: some View {
        InspectorSection(title: "Workflow") {
            if !recipe.hasWorkflow {
                Text("There was no readable workflow when this was saved. The recipe has what the library knew.").foregroundStyle(.secondary)
            } else if let data = workflow?.best {
                Label("Drag into ComfyUI", systemImage: "arrow.up.forward.app")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 1, dash: [5, 4])) }
                    .contentShape(.rect)
                    .onDrag { book.fileToDrag(data, of: recipe).map { NSItemProvider(object: $0 as NSURL) } ?? NSItemProvider() }
                    .help("Drag this onto ComfyUI’s window, or into a folder")
                HStack {
                    Button("Copy Workflow", systemImage: "doc.on.doc") { model.copy(String(decoding: data, as: UTF8.self)) }
                    Button("Save Workflow…", systemImage: "square.and.arrow.down") { book.chooseWhereToSave(data, of: recipe) }
                }
                .controlSize(.small)
                if workflow?.editor == nil {
                    Text("The file held only what was run, without the editor’s layout. ComfyUI opens that too, and arranges the nodes itself.").font(.callout).foregroundStyle(.secondary)
                } else if let api = workflow?.api {
                    Button("Save API Format…") { book.chooseWhereToSave(api, of: recipe) }.buttonStyle(.link).controlSize(.small)
                }
            }
        }
    }

    private var wrong: some View {
        InspectorSection(title: "What Was Wrong") {
            if recipe.letter != nil { GradeBadge(letter: recipe.letter, grade: recipe.grade) }
            if recipe.problems.isEmpty {
                Text(recipe.summary ?? "No issues were found.").foregroundStyle(.secondary)
            }
            ForEach(Array(recipe.problems.enumerated()), id: \.offset) { _, problem in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(SeverityStyle.color(problem.severity)).stroke(.secondary, lineWidth: 0.5).frame(width: 8, height: 8)
                    Text(problem.text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }
    }

    private var images: some View {
        InspectorSection(title: recipe.runs.count == 1 ? "Saved From" : "Saved From \(recipe.runs.count.formatted()) Images") {
            let here = Set(book.originals(recipe))
            ForEach(recipe.runs) { run in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(run.filename).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        if let seed = run.seed { Text("Seed \(String(seed))").font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
                    }
                    Spacer(minLength: 0)
                    GradeBadge(letter: run.letter, grade: run.grade)
                    if let id = run.imageID, here.contains(id) {
                        Button("Show in Library", systemImage: "photo.on.rectangle") { Task { await book.showInLibrary(id) } }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).help("Show this image in the library")
                    }
                }
            }
            if here.isEmpty { Text(recipe.runs.count == 1 ? "The image is no longer in the library." : "None of these images are in the library any more.").font(.callout).foregroundStyle(.secondary) }
        }
    }
}

/// What to try next, and whether that is done. Give it a new identity per recipe, so text is saved to the recipe it was typed for.
private struct RecipeNote: View {
    @Environment(AppModel.self) private var model
    let recipe: Recipe
    @State private var note = ""
    @State private var loaded = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        InspectorSection(title: "What to Try Next") {
            TextField("What to try next", text: $note, prompt: Text("Another model, a shorter prompt…"), axis: .vertical)
                .lineLimit(2...8)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .focused($isFocused)
                .onSubmit(save)
            Button(recipe.state == .toTry ? "Mark as Done" : "Mark as To Try", systemImage: recipe.state == .toTry ? "checkmark" : "arrow.uturn.backward") {
                Task { await model.recipes.set(recipe.state == .toTry ? .done : .toTry, for: [recipe.id]) }
            }
        }
        .onAppear(perform: load)
        .onDisappear(perform: save)
        .onChange(of: isFocused) { save() }
        .onChange(of: recipe.note) { if !isFocused { load() } }
    }

    private func load() {
        note = recipe.note ?? ""
        loaded = note
    }

    private func save() {
        guard note != loaded else { return }
        loaded = note
        let text = note, id = recipe.id
        Task { await model.recipes.setNote(id, text) }
    }
}

// MARK: - On images

/// The mark of an image that has a recipe.
struct RecipeMark: View {
    @Environment(AppModel.self) private var model
    let imageID: Int64

    var body: some View {
        let isSaved = model.recipes.ofImage[imageID] != nil
        if isSaved || model.recipes.saving.contains(imageID) {
            Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                .font(.caption)
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .background(.regularMaterial, in: .rect(cornerRadius: 5))
                .help(isSaved ? "Its recipe is saved" : "Saving its recipe")
                .accessibilityLabel(isSaved ? "Recipe saved" : "Saving recipe")
        }
    }
}

/// For the viewer: saves with a click, and shows that it is saved.
struct RecipeButton: View {
    @Environment(AppModel.self) private var model
    let imageID: Int64

    var body: some View {
        let isSaved = model.recipes.ofImage[imageID] != nil
        Button { model.recipes.save([imageID]) } label: { Label("Recipe", systemImage: isSaved ? "bookmark.fill" : "bookmark") }
            .buttonStyle(.bordered)
            .help(isSaved ? "Its recipe is saved. Click to save it again (S)" : "Save its recipe, to try it again later (S)")
            .accessibilityLabel(isSaved ? "Update recipe" : "Save recipe")
    }
}

/// The same commands in the image menu and in the menu bar.
struct RecipeCommands: View {
    let model: AppModel
    let ids: [Int64]
    var showsKeys = false

    var body: some View {
        Button((ids.count > 1 ? "Save Recipes" : "Save Recipe") + (showsKeys ? " (S)" : "")) { model.recipes.save(ids) }.disabled(ids.isEmpty)
        Button((ids.count > 1 ? "Reject and Save Recipes" : "Reject and Save Recipe") + (showsKeys ? " (R)" : "")) {
            if showsKeys { _ = model.handle(.saveRecipe(rejects: true)); return }  // goes on to the next image, like the key
            model.recipes.save(ids)
            model.review(ReviewChange(decision: .reject), for: ids, named: "Reject")
        }
        .disabled(ids.isEmpty)
        if ids.count == 1, let id = ids.first, model.recipes.ofImage[id] != nil {
            Button("Show Recipe") { model.recipes.show(image: id) }
        }
    }
}

/// In the inspector, below the review.
struct RecipeSection: View {
    @Environment(AppModel.self) private var model
    let ids: [Int64]

    var body: some View {
        let count = ids.count { model.recipes.ofImage[$0] != nil }
        InspectorSection(title: ids.count == 1 ? "Recipe" : "Recipes") {
            Text(count == 0 ? "Keeps the workflow, prompt and a small preview, also after the image is deleted."
                 : ids.count == 1 ? "Saved. It stays when you delete the image." : "\(count.formatted()) of these have a recipe.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(count == ids.count ? "Update" : ids.count == 1 ? "Save Recipe" : "Save Recipes", systemImage: "bookmark") { model.recipes.save(ids) }
                if ids.count == 1, count == 1 { Button("Show Recipe") { model.recipes.show(image: ids[0]) } }
            }
            .controlSize(.small)
        }
    }
}

// MARK: - Around the window

/// Saving works beside a long analysis, so it has its own line above the usual one.
struct RecipeBar: View {
    @Environment(AppModel.self) private var model
    @State private var showsDetails = false

    var body: some View {
        let book = model.recipes
        if let progress = book.progress, progress.total > 1 || progress.isDownloading {
            bar {
                Text(progress.isStopping ? "Stopping…" : "\(progress.isDownloading ? "Downloading and saving" : "Saving") recipes: \(progress.done.formatted()) of \(progress.total.formatted())").monospacedDigit()
                ProgressView(value: min(Double(progress.done), Double(progress.total)), total: Double(progress.total))
                Button("Stop") { book.requestStop() }.disabled(progress.isStopping)
            }
        } else if let message = book.message {
            bar {
                Image(systemName: message.isProblem ? "exclamationmark.triangle" : "bookmark.fill")
                    .foregroundStyle(message.isProblem ? .orange : .secondary).accessibilityHidden(true)
                Text(message.text).frame(maxWidth: .infinity, alignment: .leading)
                if !message.details.isEmpty {
                    Button("\(AppModel.count(message.details.count, "Note"))…") { showsDetails = true }
                        .popover(isPresented: $showsDetails) {
                            ScrollView { Text(message.details.joined(separator: "\n")).textSelection(.enabled).padding() }.frame(width: 420).frame(maxHeight: 320)
                        }
                }
                if model.query.scope != .recipes { Button("Show Recipes") { model.closeViewer(); model.show(.recipes); book.message = nil } }
                Button("Dismiss", systemImage: "xmark") { book.message = nil }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Dismiss")
            }
        }
    }

    private func bar(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12, content: content).padding(.horizontal, 14).padding(.vertical, 8)
        }
        .background(.bar)
    }
}

struct RecipeQuestions: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        let book = model.recipes
        content
            .confirmationDialog(cloudTitle, isPresented: Binding(get: { book.cloudQuestion != nil }, set: { if !$0 { book.cloudQuestion = nil } }),
                                titleVisibility: .visible, presenting: book.cloudQuestion) { question in
                Button("Download and Save") { book.answer(question, .download) }
                Button("Save Without Workflow") { book.answer(question, .withoutWorkflow) }
                Button(question.trashes ? "Leave Them There" : "Cancel", role: .cancel) {}
            } message: { question in
                let size = model.downloadSize(question.ids).formatted(.byteCount(style: .file))
                Text("The workflow is inside the file. Downloading takes \(size), and the copies are removed from this Mac again afterwards. Without the workflow, a recipe has only what the library already knows.\(question.trashes ? " Either way, the images go to the Trash once their recipes are saved. Until then they stay where they are." : "")")
            }
            .confirmationDialog(deleteTitle, isPresented: Binding(get: { book.deleteRequest != nil }, set: { if !$0 { book.deleteRequest = nil } }),
                                titleVisibility: .visible, presenting: book.deleteRequest) { ids in
                Button(ids.count == 1 ? "Delete Recipe" : "Delete Recipes", role: .destructive) { Task { await book.delete(ids) } }
                Button("Cancel", role: .cancel) {}
            } message: { ids in
                Text(ids.contains { book.recipe($0).map { book.originals($0).isEmpty } ?? true }
                     ? "Where the image is already gone, this deletes the last copy of its workflow. This can’t be undone." : "The images stay in the library. This can’t be undone.")
            }
    }

    private var cloudTitle: String {
        let count = model.recipes.cloudQuestion?.ids.count ?? 0
        return count == 1 ? "This image is only in iCloud. Download it to save its recipe?" : "\(count.formatted()) images are only in iCloud. Download them to save their recipes?"
    }

    private var deleteTitle: String {
        let ids = model.recipes.deleteRequest ?? []
        return ids.count == 1 ? "Delete this recipe?" : "Delete \(ids.count.formatted()) recipes?"
    }
}
