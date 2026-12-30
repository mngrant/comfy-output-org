import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Group {
            switch model.phase {
            case .starting:
                StartingView()
            case .needsEngine(let message):
                EngineMissingView(message: message)
            case .failed(let message):
                ContentUnavailableView {
                    Label("The library didn’t open", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again") { Task { await model.start() } }
                }
            case .away(let problem):
                LibraryAwayView(problem: problem)
            case .moving:
                LibraryMovingView()
            case .ready:
                LibraryView()
            }
        }
        .frame(minWidth: 860, minHeight: 540)
        .alert(item: $model.alert) { message in
            if message.offersHealthCheck {
                Alert(title: Text(message.title), message: Text(message.text),
                      primaryButton: .default(Text("Open Health Check")) { model.openHealthCheck() },
                      secondaryButton: .cancel(Text("Not Now")))
            } else {
                Alert(title: Text(message.title), message: Text(message.text), dismissButton: .default(Text("OK")))
            }
        }
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .organize(let ids): OrganizeSheet(ids: ids)
            case .subject(let ids): SubjectSheet(ids: ids)
            case .prompt(let id): PromptSheet(id: id)
            case .health: HealthSheet()
            case .shortcuts: ShortcutsSheet()
            }
        }
    }
}

/// The first launch waits for macOS's permission question, so say what to do if it takes a while.
private struct StartingView: View {
    @State private var isSlow = false

    var body: some View {
        VStack(spacing: 12) {
            ProgressView("Opening the library…")
            if isSlow {
                Text("If macOS asks to let Comfy Output Org use a folder such as your Desktop, choose Allow. The analysis engine is stored there.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            try? await Task.sleep(for: .seconds(2))
            isSlow = true
        }
    }
}

struct LibraryView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 340)
        } detail: {
            content
                .frame(minWidth: 420)
                .safeAreaInset(edge: .bottom, spacing: 0) { VStack(spacing: 0) { WaitingBar(); RentedGPUBadge(); GPUTimeBar(); SavedQueueBar(); ProvisionalBar(); RecipeBar(); StatusBar() } }
                .inspector(isPresented: Binding(get: { model.showInspector && model.viewer != .live },
                                                set: { if model.viewer != .live { model.showInspector = $0 } })) {
                    Group { if model.query.scope == .recipes { RecipeInspector() } else { InspectorView() } }
                        .inspectorColumnWidth(min: 260, ideal: 310, max: 440)
                }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .toolbar { LibraryToolbar() }
        .searchable(text: $model.query.search, placement: .toolbar, prompt: "Name, prompt, model, LoRA, subject")
        .background(KeyMonitor(model: model))
        .modifier(RentedGPUQuestion())
        .modifier(RecipeQuestions())
        .modifier(VersionsQuestion())
        .confirmationDialog(trashTitle, isPresented: $model.isConfirmingTrash, titleVisibility: .visible) {
            let ids = model.trashable
            Button("Save Recipes, Then Move to Trash") { Task { await model.recipes.saveAndTrash(ids) } }
            Button("Move \(AppModel.count(ids.count, "Image")) to Trash", role: .destructive) {
                Task { await model.trash(ids) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(trashMessage)
        }
        .confirmationDialog("Analyze \(AppModel.count(model.cloudAnalysisRequest?.count ?? 0, "image")) from iCloud?",
                            isPresented: Binding(get: { model.cloudAnalysisRequest != nil }, set: { if !$0 { model.cloudAnalysisRequest = nil } }),
                            titleVisibility: .visible, presenting: model.cloudAnalysisRequest) { ids in
            Button("Analyze") { model.startCloudAnalysis(ids) }
            Button("Cancel", role: .cancel) {}
        } message: { ids in
            Text("While images are graded, the next \(AppModel.cloudAhead) are downloaded. Each copy is removed from this Mac once its image is graded. The originals stay in iCloud. This downloads \(model.downloadSize(ids).formatted(.byteCount(style: .file))) in total and takes \(AppModel.analysisTime(ids.count, checksScene: model.checksScene)) plus download time. You can stop and continue later.")
        }
        .confirmationDialog("Download \(AppModel.count(model.downloadRequest?.count ?? 0, "image")) from iCloud?",
                            isPresented: Binding(get: { model.downloadRequest != nil }, set: { if !$0 { model.downloadRequest = nil } }),
                            titleVisibility: .visible, presenting: model.downloadRequest) { ids in
            Button("Download") { Task { await model.download(ids) } }
            Button("Cancel", role: .cancel) {}
        } message: { ids in
            Text("This uses \(model.downloadSize(ids).formatted(.byteCount(style: .file))) on this Mac. You can stop at any time, and free the space later with Remove Download in Finder.")
        }
        .confirmationDialog(undoTitle, isPresented: $model.isConfirmingFileUndo, titleVisibility: .visible) {
            if let batch = model.latestBatch {
                Button("Put Files Back") { Task { await model.undoFiles(batch: batch.id) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each file returns to the folder it came from. Nothing is overwritten.")
        }
        .confirmationDialog("Remove “\(model.rootToRemove?.name ?? "")” from the library?",
                            isPresented: Binding(get: { model.rootToRemove != nil }, set: { if !$0 { model.rootToRemove = nil } }),
                            titleVisibility: .visible, presenting: model.rootToRemove) { root in
            Button("Remove Folder from Library", role: .destructive) { Task { await model.removeRoot(root) } }
            Button("Cancel", role: .cancel) {}
        } message: { root in
            Text("The image files stay on disk. Comfy Output Org forgets the grades, ratings, decisions and notes for the \(AppModel.count(model.arrangement.rootCounts[root.id] ?? 0, "image")) in this folder, and can no longer undo earlier moves of them. This can’t be undone.")
        }
    }

    @ViewBuilder private var content: some View {
        if model.query.scope == .recipes {
            RecipesView()  // also when every folder was removed
        } else if model.query.scope == .accuracy {
            AccuracyView()
        } else if model.roots.isEmpty && model.items.isEmpty {
            WelcomeView()
        } else {
            VStack(spacing: 0) {
                LibraryBanner()
                ZStack {
                    // Stays in place under the viewer, so its scroll position is kept.
                    GridView()
                        .opacity(model.viewer == .closed ? 1 : 0)
                        .allowsHitTesting(model.viewer == .closed)
                        .accessibilityHidden(model.viewer != .closed)
                    switch model.viewer {
                    case .closed: EmptyView()
                    case .single: ViewerView()
                    case .compare(let ids): CompareView(ids: ids)
                    case .live: LiveView()
                    }
                }
            }
        }
    }

    private var title: String {
        switch model.query.scope {
        case .smart(let list): list.label
        case .root(let id): model.roots.first { $0.id == id }?.name ?? "Folder"
        case .recipes: "Recipes"
        case .queue: "Queue"
        case .accuracy: "Accuracy"
        }
    }

    private var subtitle: String {
        if model.query.scope == .recipes { return AppModel.count(model.recipes.shown(search: model.query.search, filter: model.query.filter).count, "recipe") }
        if model.query.scope == .accuracy { return "" }
        let total = AppModel.count(model.arrangement.count, "image") + (model.query.filter.picked.map { ": \($0.title)" } ?? (model.query.filter.isActive ? ", filtered" : ""))
        return model.selection.count > 1 ? "\(total), \(model.selection.count.formatted()) selected" : total
    }

    private var trashTitle: String {
        "Move \(AppModel.count(model.trashable.count, "rejected image")) from “\(title)” to the Trash?"
    }

    private var trashMessage: String {
        let ids = model.trashable
        let saved = ids.count { model.recipes.ofImage[$0] != nil }
        var text = "They go to the Trash, not deleted for good. You can put them back with Undo until you empty the Trash."
        if ids.contains(where: { ICloud.contains(model.item($0)?.path ?? "") }) {
            text += " Some of these are in iCloud Drive, so they will also disappear from your other devices."
        }
        return text + "\n\nA recipe keeps an image’s workflow, prompt, settings and a small preview, so you can try it again later."
            + (saved == 0 ? "" : " \(saved == ids.count ? "All" : saved.formatted()) of these already have one, and it stays either way.")
    }

    private var undoTitle: String {
        guard let batch = model.latestBatch else { return "There is nothing to put back." }
        let date = Date(timeIntervalSince1970: batch.createdAt).formatted(date: .abbreviated, time: .shortened)
        let what = AppModel.count(batch.count, "image")
        return batch.isTrash ? "Take \(what) back out of the Trash? They were moved there \(date)."
                             : "Move \(what) back? They were organized \(date)."
    }
}

struct LibraryToolbar: ToolbarContent {
    @Environment(AppModel.self) private var model

    var body: some ToolbarContent {
        @Bindable var model = model
        let isBusy = model.job != nil
        let selected = model.reviewTargets
        ToolbarItemGroup(placement: .primaryAction) {
            Menu("Add Folder", systemImage: "folder.badge.plus") {
                Button("Add Image Folder…") { model.roots.isEmpty ? model.chooseSetupFolders() : model.addFolder() }
                Button("Add Source Photos Folder…") { model.chooseSourceFolders() }
            }
            .help("Add a folder of ComfyUI outputs, or of the source photos they were made from")
            .disabled(isBusy)
            Button("Refresh", systemImage: "arrow.clockwise") { model.refreshIndex() }
                .help("Look for new, moved and missing images in your folders")
                .disabled(isBusy || model.roots.isEmpty)
            Menu("Analyze", systemImage: "sparkle.magnifyingglass") {
                if model.queueIsOpen {
                    let new = model.queueable(selected)
                    Button("Add \(AppModel.count(new.count, "Selected Image")) to Queue") { model.addToQueue(new) }
                        .disabled(new.isEmpty)
                    Button("Watch Live") { model.openLive() }.disabled(model.viewer == .live)
                } else {
                    Button("Analyze \(AppModel.count(selected.count, "Selected Image"))") { model.analyze(selected) }
                        .disabled(selected.isEmpty)
                    Button("Analyze Everything New") { model.analyzeNew() }
                    Button("Analyze Selection Again") { model.analyze(selected, again: true) }
                        .disabled(selected.isEmpty)
                    Divider()
                    Toggle("Quick (Whole Image Only, No Close-Ups)", isOn: $model.quickAnalysis)
                }
            }
            .labelStyle(.titleAndIcon)
            .help("Grade images with the vision model on this Mac")
            .disabled(isBusy && !model.queueIsOpen || model.items.isEmpty)
            Button("Compare", systemImage: "rectangle.split.2x1") { model.openCompare() }
                .help("Compare 2 to 4 selected images side by side (C)")
                .disabled(!model.canCompare || model.viewer != .closed)
            Button("Organize", systemImage: "folder.badge.gearshape") {
                model.sheet = .organize(model.selection.count > 1 ? model.orderedSelection : model.arrangement.order)
            }
            .help("Move the selection, or everything in this list, into folders. You see a preview first.")
            .disabled(isBusy || model.arrangement.count == 0)
            Button("Move Rejects to Trash", systemImage: "trash") { model.isConfirmingTrash = true }
                .help(isBusy ? "Available when the current job finishes or is stopped" : "Move images marked Reject in this list to the Trash")
                .disabled(isBusy || model.trashable.isEmpty)
            Button("Inspector", systemImage: "sidebar.trailing") { model.showInspector.toggle() }
                .help("Show or hide details")
                .disabled(model.viewer == .live)
        }
    }
}

/// What an earlier analysis didn't get to.
struct SavedQueueBar: View {
    @Environment(AppModel.self) private var model
    @State private var isConfirming = false

    var body: some View {
        let count = model.job == nil ? model.stillWaiting.count : 0
        if count > 0 {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 12) {
                    Image(systemName: "list.bullet").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text("\(AppModel.count(count, "image")) still in the queue")
                    Spacer()
                    Button("Clear Queue…") { isConfirming = true }
                    Button("Continue Analyzing", systemImage: "play.fill") { model.continueQueue() }
                        .help("Goes on where the last analysis stopped")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .background(.bar)
            .confirmationDialog("Clear the queue?", isPresented: $isConfirming, titleVisibility: .visible) {
                Button("Clear Queue", role: .destructive) { model.forgetQueue() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The images stay in your library. They are only no longer lined up to be analyzed.")
            }
        }
    }
}

/// Grades that miss a check because this Mac was kept free.
private struct ProvisionalBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let ids = model.job == nil ? model.provisional : []
        if !ids.isEmpty {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 12) {
                    Image(systemName: "hourglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text("\(AppModel.count(ids.count, "grade")) \(ids.count == 1 ? "is" : "are") provisional. The hand or prompt check still has to be done on this Mac.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Finish Checks", systemImage: "play.fill") { model.finishProvisional(ids) }
                        .help("Uses the models on this Mac. Nothing is sent, and what the rented GPU answered stays.")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .background(.bar)
        }
    }
}

/// Says that nothing but rejects is left to grade. The analysis goes on unless the person ends it here.
private struct OnlyRejectsBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let count = model.onlyRejectsLeft {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.circle").foregroundStyle(.green).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(count == 1 ? "Only a rejected image is still waiting." : "Only \(count.formatted()) rejected images are still waiting.")
                        Text("The analysis goes on with \(count == 1 ? "it" : "them") unless you end it here.").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Skip Rejects") { model.skipRejects() }
                        .help("Finish the current image, then end the analysis. The rejects stay in your library without a grade.")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .background(.bar)
        }
    }
}

/// Progress while the engine works, then a short result.
struct StatusBar: View {
    @Environment(AppModel.self) private var model
    @State private var showsDetails = false

    var body: some View {
        if let job = model.job {
            OnlyRejectsBar()
            bar {
                VStack(alignment: .leading, spacing: 4) {
                    Text(job.isStopping ? "Stopping after the current image…" : label(job))
                        .monospacedDigit()
                    if let total = job.total, total > 0 {
                        ProgressView(value: min(Double(job.done), Double(total)), total: Double(total))
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                if job.isAnalysis, model.viewer != .live {
                    Button("Watch Live", systemImage: "eye") { model.openLive() }
                        .help("See what the vision model is looking at and what it finds")
                }
                if job.isAnalysis, !model.rented.isTimeUp, !WaitingBar.isShown(model) { JoinGPUButton() }  // the bar above has one then
                Button("Stop") { model.requestStop() }
                    .disabled(job.isStopping)
            }
        } else if let notice = model.notice {
            bar {
                Image(systemName: notice.isProblem ? "exclamationmark.triangle" : "checkmark.circle")
                    .foregroundStyle(notice.isProblem ? .orange : .green)
                    .accessibilityHidden(true)
                Text(notice.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !notice.details.isEmpty {
                    Button("\(AppModel.count(notice.details.count, "Note"))…") { showsDetails = true }
                        .popover(isPresented: $showsDetails) { details(notice.details) }
                }
                if let batch = notice.undoBatch {
                    Button("Undo") { Task { await model.undoFiles(batch: batch) } }
                }
                Button("Dismiss", systemImage: "xmark") { model.notice = nil }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Dismiss")
            }
        }
    }

    private func label(_ job: Job) -> String {
        guard let total = job.total, total > 0 else { return job.done > 0 ? "\(job.title): \(job.done.formatted())" : "\(job.title)…" }
        return "\(job.title): \(job.done.formatted()) of \(total.formatted())" + (job.step.map { ", \($0)" } ?? "")
            + (job.isAnalysis && model.rented.isHolding ? model.rented.readyCount == 0 ? ". Waiting for a rented GPU" : ". Waiting for your yes or this Mac" : "")
            + (job.isAnalysis ? timeLeft : "")
    }

    private var timeLeft: String {
        guard let left = model.rented.timeLeft() else { return "" }
        if let count = model.rented.uncovered() { return ". \(AppModel.count(count, "image")) won’t be done in the GPU’s time" }
        return model.rented.isRoughGuess ? ". Roughly \(RentedGPU.time(left)) left" : ". About \(RentedGPU.time(left)) left"
    }

    private func bar(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12, content: content)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .background(.bar)
    }

    private func details(_ lines: [String]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(Array(lines.enumerated()), id: \.offset) { Text($1).textSelection(.enabled) }
            }
            .padding()
        }
        .frame(width: 420)
        .frame(maxHeight: 320)
    }
}

/// Listens for review keys in the main window. Keys typed into text fields, sheets and other windows are left alone.
struct KeyMonitor: NSViewRepresentable {
    let model: AppModel

    func makeNSView(context: Context) -> MonitorView { MonitorView(model: model) }
    func updateNSView(_ view: MonitorView, context: Context) {}
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stop() }

    final class MonitorView: NSView {
        private let model: AppModel
        private var monitor: Any?

        init(model: AppModel) {
            self.model = model
            super.init(frame: .zero)
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
                return handled ? nil : event
            }
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, window.attachedSheet == nil, NSApp.modalWindow == nil,
                  let command = KeyCommand(characters: event.charactersIgnoringModifiers ?? "", keyCode: event.keyCode,
                                           modifiers: event.modifierFlags, focus: KeyCommand.focusKind(in: window), isViewing: model.viewer.showsPicked)
            else { return false }
            return model.handle(command)
        }
    }
}
