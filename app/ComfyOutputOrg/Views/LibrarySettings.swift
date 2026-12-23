import SwiftUI

/// Settings > Library: where the library is, moving it, and using another one.
struct LibrarySettings: View {
    @Environment(AppModel.self) private var model
    @State private var move: MoveRequest?
    @State private var isCleaning = false
    @State private var isLeaving = false
    @State private var problem: LibraryProblem?
    @State private var sidecars: Int?
    @State private var previews = PreviewStore.Status()

    struct MoveRequest: Identifiable {
        /// Back to the app's own folder on this Mac.
        let isHome: Bool
        var id: Bool { isHome }
    }

    /// Counts again when a job ends, because it may have written or removed some.
    private struct CountKey: Equatable { let isReady: Bool; let isBusy: Bool; let place: String }

    private var isAway: Bool { if case .away = model.phase { true } else { false } }
    private var isBlocked: Bool { model.phase != .ready || model.location.isFixed }

    var body: some View {
        Form {
            Section {
                LabeledContent("Location") {
                    let path = model.store.record?.folder ?? model.location.library.path
                    Text(path).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(path)
                }
                if !isAway {
                    LabeledContent("Encryption") {
                        Label(model.isLibraryEncrypted ? "Encrypted" : "Not encrypted", systemImage: model.isLibraryEncrypted ? "lock.fill" : "lock.open")
                    }
                }
                HStack {
                    Spacer()
                    if model.store.isMoved { Button("Move Back to This Mac…") { move = MoveRequest(isHome: true) } }
                    Button("Move Library…") { move = MoveRequest(isHome: false) }.buttonStyle(.borderedProminent)
                }
                .disabled(isBlocked)
            } footer: {
                Text(explanation).foregroundStyle(.secondary)
            }
            if !isBlocked {
                Section {
                    HStack {
                        Text("Use a library that is already in another folder.")
                        Spacer()
                        Button("Open…") { if let url = LibraryAwayView.chooseLibrary(model) { open(url) } }
                    }
                    if model.store.isMoved {
                        HStack {
                            Text("Use the app’s own folder on this Mac instead.")
                            Spacer()
                            Button("Switch…") { isLeaving = true }
                        }
                    }
                } footer: {
                    Text("Nothing is moved. The library in use now stays where it is.").foregroundStyle(.secondary)
                }
                .disabled(model.job != nil)
                Section {
                    Toggle("Save previews of images", isOn: Binding { model.setting("app_keep_previews") == "1" } set: { model.setSetting("app_keep_previews", $0 ? "1" : "0") })
                    HStack {
                        Text(previews.count == 0 ? "None saved" : "\(AppModel.count(previews.count, "preview")), \(previews.bytes.formatted(.byteCount(style: .file)))")
                        Spacer()
                        Button("Clear") { Task { await model.previews.clear(); previews = await model.previews.status } }.disabled(previews.count == 0)
                    }
                    if previews.isPaused { Text("No new previews are saved, because the library’s drive is nearly full or can’t be saved to.") }
                } footer: {
                    Text("Small copies, up to 1024 pixels, saved as you browse and analyze. Images then show faster, and iCloud images also show when you’re offline. \(model.isLibraryEncrypted ? "They are locked together with the library." : "Anyone who can open your files can see them.") A preview is deleted when its image goes to the Trash. Clear doesn’t touch your images, and new previews are saved while this is on.")
                        .foregroundStyle(.secondary)
                }
                .task(id: model.phase) {
                    while !Task.isCancelled {
                        previews = await model.previews.status
                        try? await Task.sleep(for: .seconds(2))
                    }
                }
                Section {
                    Picker("Save sidecar files", selection: settingBinding(model, "sidecar_location")) {
                        Text("Beside each image").tag("beside")
                        Text("In a hidden folder").tag("hidden")
                        Text("Don’t save").tag("off")
                    }
                    .disabled(model.isLibraryEncrypted)
                    if let sidecars, sidecars > 0 {
                        LabeledContent("On disk now", value: "\(AppModel.count(sidecars, "sidecar file")), in plain text")
                    }
                    if !model.store.leftovers.isEmpty { Text("An earlier copy of your library is still on disk.") }
                    HStack {
                        Text("Move sidecar files\(model.store.leftovers.isEmpty ? "" : " or the earlier copy") to the Trash.")
                        Spacer()
                        Button("Clean Up…") { isCleaning = true }.disabled(model.job != nil)
                    }
                } footer: {
                    Text(model.isLibraryEncrypted
                         ? "Off, because the library is encrypted and sidecars are plain text. Prompts, grades and reviews are saved only in the library."
                         : "Prompts, grades and reviews are always saved in the library. Sidecars are extra copies of them as plain text files that travel with your images. Anyone who can open the folder can read them.")
                        .foregroundStyle(.secondary)
                }
            }
            if let summary = model.librarySummary {
                Section("Last change") { SummaryText(summary: summary) }
            }
        }
        .formStyle(.grouped)
        .task(id: CountKey(isReady: !isBlocked, isBusy: model.job != nil, place: model.setting("sidecar_location"))) {
            if !isBlocked, model.job == nil { sidecars = await model.countSidecars() }
        }
        .sheet(item: $move) { LibraryMoveSheet(isHome: $0.isHome) }
        .sheet(isPresented: $isCleaning) { CleanUpSheet() }
        .leavingLibrary($isLeaving) { open(nil) }
        .alert(problem.map { LibraryAwayView.explain($0).title } ?? "", isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } }) {
            Button("OK") {}
        } message: {
            Text(problem.map { LibraryAwayView.explain($0).text } ?? "")
        }
    }

    private func open(_ folder: URL?) { Task { problem = await model.openLibrary(folder) } }

    private var explanation: String {
        if model.location.isFixed { return "The library’s place is set by IMAGEORG_DB, so it can’t be moved here." }
        if isAway { return "The library can’t be reached. The main window shows why." }
        let holds = "The library holds prompts, descriptions, notes, grades, copies of source photos and small previews of your images. "
        return holds + (model.isLibraryEncrypted
            ? "It is locked when you eject its drive or disk image, and readable while that is open. The original images aren’t part of it."
            : "Anyone who can open your files can read it. To lock it with a password, move it to an encrypted drive, or to an encrypted disk image you made in Disk Utility. The original images stay where they are.")
    }
}

extension View {
    /// Asks before using whatever is in the app's own folder.
    func leavingLibrary(_ isPresented: Binding<Bool>, action: @escaping () -> Void) -> some View { modifier(LeavingLibrary(isPresented: isPresented, action: action)) }
}

private struct LeavingLibrary: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var isPresented: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(model.store.homeHasLibrary ? "Use the library in the app’s own folder?" : "Start a new, empty library on this Mac?", isPresented: $isPresented) {
            Button(model.store.homeHasLibrary ? "Use That Library" : "Start New Library", action: action)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(model.store.homeHasLibrary ? "It may be older than the one you use now. " : "")The other library isn’t changed. You can go back to it with Open… in Settings > Library.")
        }
    }
}

/// Moves the library to a folder, or back to the app's own.
struct LibraryMoveSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let isHome: Bool

    @State private var folder: URL?
    @State private var trashesOld = true
    @State private var trashesSidecars = false
    @State private var isEncrypted = false
    @State private var stopsJob = false
    @State private var sidecars: Int?
    @State private var isRunning = false
    @State private var needed: Int64 = 0

    private var problem: String? { folder == nil && !isHome ? nil : model.moveProblem(folder, needing: needed) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isHome ? "Move the library back to this Mac" : "Move the library").font(.title2.weight(.semibold))
            if isRunning, let summary = model.librarySummary {
                ScrollView { SummaryText(summary: summary).frame(maxWidth: .infinity, alignment: .leading) }
                HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            } else if isRunning {
                MoveProgress()
                Spacer()
                HStack {
                    Spacer()
                    Button("Stop") { model.stopJob() }.disabled(model.job?.isStopping != false)
                }
            } else {
                ScrollView { choices.frame(maxWidth: .infinity, alignment: .leading) }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Move Library", action: begin).buttonStyle(.borderedProminent)
                        .disabled((folder == nil && !isHome) || problem != nil || model.phase != .ready)
                }
            }
        }
        .padding(20)
        .frame(width: 540, height: 440)
        .interactiveDismissDisabled(isRunning && model.librarySummary == nil)
        .task {
            needed = model.neededSpace
            sidecars = await model.countSidecars()
        }
    }

    private func begin() {
        isRunning = true
        let move = LibraryMove(folder: folder, trashesOld: trashesOld, trashesSidecars: trashesSidecars, stopsJob: stopsJob)
        Task { await model.moveLibrary(move) }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("The library is copied, checked, and then used from the new place. If anything goes wrong, the one you have now stays in use. Your images aren’t moved.")
            if isHome {
                Text("It goes back to the app’s own folder on this Mac.")
                if let problem { warning(problem) }
            } else {
                place
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("After the copy is checked").font(.headline)
                Toggle("Move the old copy to the Trash", isOn: $trashesOld)
                if let sidecars, sidecars > 0 {
                    Toggle("Move \(AppModel.count(sidecars, "sidecar file")) to the Trash\(isEncrypted ? "" : " and stop saving them")", isOn: $trashesSidecars)
                    Text("Sidecars are plain text files beside your images, with the prompt, notes and grade. \(isEncrypted ? "New ones aren’t saved while the library is encrypted. The ones you keep can still be read." : "The library has the same information.")").foregroundStyle(.secondary)
                }
            }
            if let job = model.job {
                VStack(alignment: .leading, spacing: 6) {
                    Label("“\(job.title)” is still running.", systemImage: "hourglass")
                    Picker("When to start", selection: $stopsJob) {
                        Text("Wait until it finishes").tag(false)
                        Text("Stop it first. Finished work is kept.").tag(true)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var place: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Where to keep it").font(.headline)
            HStack {
                Text(folder?.path ?? "No folder chosen").foregroundStyle(folder == nil ? .secondary : .primary).lineLimit(1).truncationMode(.middle).help(folder?.path ?? "")
                Spacer()
                Button("Choose…") {
                    if let url = model.chooseFolders(prompt: "Choose", message: "Choose a folder, a connected drive, or a disk image you have opened.", multiple: false).first {
                        folder = url
                        isEncrypted = LibraryPlace.isEncrypted(url)
                        trashesSidecars = isEncrypted  // still only a suggestion: the box can be unticked
                    }
                }
            }
            if let problem {
                warning(problem)
            } else if let folder {
                Label(isEncrypted ? "This place is encrypted." : "This place isn’t encrypted.", systemImage: isEncrypted ? "lock.fill" : "lock.open")
                Text("A folder named “\(LibraryStore.folderName)” is made there.").foregroundStyle(.secondary)
                if folder.path.hasPrefix("/Volumes/") {
                    Text("Connect this drive or open this disk image before you open the app, and quit the app before you eject it.").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func warning(_ text: String) -> some View { Label(text, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true) }
}

/// The steps of a move, as they happen.
struct MoveProgress: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let job = model.job {
                if let total = job.total, total > 0 {
                    ProgressView(value: min(Double(job.done), Double(total)), total: Double(total))
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                Text(text(job)).monospacedDigit()
            } else {
                ProgressView().progressViewStyle(.linear)
            }
        }
        .frame(maxWidth: 420)
    }

    private func text(_ job: Job) -> String {
        if model.phase == .ready || model.phase == .moving, let step = job.step {
            return "\(job.isStopping ? "Stopping" : step.prefix(1).uppercased() + step.dropFirst())…"
        }
        return job.isStopping ? "Stopping after the current image…" : "Waiting for “\(job.title)” to finish…"
    }
}

struct SummaryText: View {
    let summary: LibrarySummary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(summary.title, systemImage: summary.isProblem ? "exclamationmark.triangle" : "checkmark.circle").font(.headline)
            ForEach(summary.lines, id: \.self) { Text($0) }
            if !summary.kept.isEmpty {
                Text("What stayed, and why").font(.headline).padding(.top, 4)
                ForEach(Array(summary.kept.enumerated()), id: \.offset) { Text($1).foregroundStyle(.secondary) }
            }
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct CleanUpSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var sidecars: Int?
    @State private var isCounting = true
    @State private var trashesOld = true
    @State private var trashesSidecars = true
    @State private var isRunning = false

    private var hasOld: Bool { !model.store.leftovers.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Clean up").font(.title2.weight(.semibold))
            if isRunning, let summary = model.librarySummary {
                ScrollView { SummaryText(summary: summary).frame(maxWidth: .infinity, alignment: .leading) }
                HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            } else if isRunning {
                MoveProgress()
                Spacer()
                HStack { Spacer(); Button("Stop") { model.stopJob() } }
            } else {
                if hasOld { Toggle("Move the earlier copy of the library to the Trash", isOn: $trashesOld) }
                if isCounting {
                    ProgressView("Counting sidecar files…").controlSize(.small)
                } else if let sidecars, sidecars > 0 {
                    Toggle("Move \(AppModel.count(sidecars, "sidecar file")) to the Trash and stop saving them", isOn: $trashesSidecars)
                } else {
                    Text(sidecars == nil ? "The sidecar files couldn’t be counted." : "There are no sidecar files.")
                }
                Text("Each sidecar is compared with the library first. Files that differ or aren’t from this app stay, and are listed at the end. Sidecars that are only in iCloud are downloaded to compare them. Nothing is deleted for good until you empty the Trash.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Move to Trash", role: .destructive) {
                        let old = hasOld && trashesOld, files = (sidecars ?? 0) > 0 && trashesSidecars
                        model.librarySummary = nil
                        isRunning = true
                        Task { await model.cleanUpLibrary(old: old, sidecars: files) }
                    }
                    .disabled(model.job != nil || isCounting || !(hasOld && trashesOld) && !((sidecars ?? 0) > 0 && trashesSidecars))
                }
            }
        }
        .padding(20)
        .frame(width: 500, height: 340)
        .interactiveDismissDisabled(isRunning && model.librarySummary == nil)
        .task {
            sidecars = await model.countSidecars()
            isCounting = false
        }
    }
}

/// The main window while the library's folder can't be reached.
struct LibraryAwayView: View {
    @Environment(AppModel.self) private var model
    let problem: LibraryProblem
    @State private var isLeaving = false
    @State private var failure: LibraryProblem?

    var body: some View {
        let words = Self.explain(failure ?? problem)
        ContentUnavailableView {
            Label(words.title, systemImage: words.symbol)
        } description: {
            Text(words.text)
        } actions: {
            HStack {
                Button("Try Again") { Task { await model.start() } }.buttonStyle(.borderedProminent)
                Button("Locate Library…") { if let url = Self.chooseLibrary(model) { open(url) } }
                Button("Use This Mac’s Folder…") { isLeaving = true }
                Button("Quit") { NSApp.terminate(nil) }
            }
            .fixedSize()  // or the labels are cut off
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .leavingLibrary($isLeaving) { open(nil) }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            switch problem {
            case .driveMissing, .notFound: Task { await model.start() }
            default: break
            }
        }
    }

    private func open(_ folder: URL?) { Task { failure = await model.openLibrary(folder) } }

    static func chooseLibrary(_ model: AppModel) -> URL? {
        model.chooseFolders(prompt: "Open", message: "Choose the folder “\(LibraryStore.folderName)”.", multiple: false).first
    }

    static func explain(_ problem: LibraryProblem) -> (title: String, text: String, symbol: String) {
        switch problem {
        case .driveMissing(let name):
            ("“\(name)” isn’t open", "Your library is there. Connect the drive, or open the disk image in Finder and enter its password. The app then continues by itself. Finished work is saved.", "externaldrive.badge.exclamationmark")
        case .notFound(let path):
            ("The library isn’t where it was", "It was at \(path). If it is in a disk image, open the image. If you moved the folder, choose Locate Library. No new library was created.", "questionmark.folder")
        case .notALibrary:
            ("There is no library in this folder", "Choose the folder that holds the file library.sqlite.", "questionmark.folder")
        case .oldImage(let path):
            ("The app no longer opens encrypted libraries itself", "Open \(path) in Finder with your recovery password. Then choose Locate Library and choose the opened volume.", "lock")
        case .damaged:
            ("The app doesn’t know where the library is", "The file that remembers its place is damaged. Your library itself isn’t affected. Choose Locate Library.", "exclamationmark.triangle")
        case .failed(let text):
            ("The library didn’t open", text, "exclamationmark.triangle")
        }
    }
}

struct LibraryMovingView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 14) {
            Text(model.job?.title ?? "Finishing").font(.title2.weight(.semibold))
            MoveProgress()
            Text("Your images come back when this is done. If you quit, your library stays as it was.").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
