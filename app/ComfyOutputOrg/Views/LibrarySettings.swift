import SwiftUI
import UniformTypeIdentifiers

/// Settings > Library: where the library is, and turning encryption on or off.
struct LibrarySettings: View {
    @Environment(AppModel.self) private var model
    @State private var move: MoveRequest?
    @State private var isUnlocking = false
    @State private var isCleaning = false

    struct MoveRequest: Identifiable {
        let kind: LibraryMove.Kind
        var id: String { "\(kind)" }
    }

    private var isBlocked: Bool { model.phase != .ready || model.location.isFixed }

    var body: some View {
        Form {
            Section {
                LabeledContent("Encryption", value: model.vault.isEncrypted ? "On" : "Off")
                LabeledContent("Location") {
                    let path = model.vault.record?.container ?? model.location.library.path
                    Text(path).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(path)
                }
                HStack {
                    Spacer()
                    if model.vault.isEncrypted {
                        Button("Turn Off Encryption…") { move = MoveRequest(kind: .decrypt) }
                        Button("Move Library…") { move = MoveRequest(kind: .relocate) }
                    } else {
                        Button("Open an Encrypted Library…") { isUnlocking = true }.disabled(model.job != nil)
                        Button("Turn On Encryption…") { move = MoveRequest(kind: .encrypt) }.buttonStyle(.borderedProminent)
                    }
                }
                .disabled(isBlocked)
            } footer: {
                Text(explanation).foregroundStyle(.secondary)
            }
            if !isBlocked {
                Section {
                    if model.vault.isEncrypted, !model.vault.leftovers.isEmpty {
                        Text("An earlier copy of your library is still on disk.")
                    }
                    HStack {
                        Text("Move sidecar files\(model.vault.leftovers.isEmpty ? "" : " or the earlier copy") to the Trash.")
                        Spacer()
                        Button("Clean Up…") { isCleaning = true }.disabled(model.job != nil)
                    }
                } footer: {
                    Text("Sidecars are plain text files with the prompt, notes and grade. A file goes only if the library holds the same content.")
                        .foregroundStyle(.secondary)
                }
            }
            if let summary = model.librarySummary {
                Section("Last change") { SummaryText(summary: summary) }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $move) { LibraryMoveSheet(kind: $0.kind) }
        .sheet(isPresented: $isUnlocking) { OpenEncryptedSheet() }
        .sheet(isPresented: $isCleaning) { CleanUpSheet() }
    }

    private var explanation: String {
        if model.location.isFixed { return "The library’s place is set by IMAGEORG_DB, so it can’t be encrypted or moved here." }
        if case .locked = model.phase { return "The encrypted library isn’t open. The main window shows why." }
        return model.vault.isEncrypted
            ? "Prompts, descriptions, notes, reviews and source photo copies are locked while the app is closed. Your images themselves aren’t encrypted."
            : "Anyone who can open your files can read the prompts, descriptions, notes and source photo copies in the library. Encryption locks them while the app is closed. Your images themselves aren’t encrypted."
    }
}

/// One sheet for turning encryption on, moving the encrypted library, and turning encryption off.
struct LibraryMoveSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let kind: LibraryMove.Kind

    @State private var folder: URL?
    @State private var password = RecoveryPassword.make()
    @State private var hasSaved = false
    @State private var trashesOld = true
    @State private var trashesSidecars = true
    @State private var stopsJob = false
    @State private var sidecars: Int?
    @State private var isCounting = true
    @State private var isRunning = false
    @State private var size: Int64 = 0

    private var place: URL { folder ?? model.location.home }
    private var placeProblem: String? {
        if kind == .decrypt { return nil }
        if kind == .relocate, folder == nil { return nil }
        return LibraryPlace.problem(with: place, needing: size + size / 5 + 200_000_000)
    }
    private var canStart: Bool {
        switch kind {
        case .encrypt: hasSaved && placeProblem == nil && !isCounting
        case .relocate: folder != nil && placeProblem == nil
        case .decrypt: true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2.weight(.semibold))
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
                    Button(action, action: begin).buttonStyle(.borderedProminent).disabled(!canStart || model.phase != .ready)
                }
            }
        }
        .padding(20)
        .frame(width: 540, height: kind == .encrypt ? 620 : 380)
        .interactiveDismissDisabled(isRunning && model.librarySummary == nil)
        .task {
            size = model.librarySize
            if kind == .encrypt { sidecars = await model.countSidecars() }
            isCounting = false
        }
    }

    private var title: String {
        switch kind {
        case .encrypt: "Turn on encryption"
        case .relocate: "Move the encrypted library"
        case .decrypt: "Turn off encryption"
        }
    }

    private var action: String {
        switch kind {
        case .encrypt: "Turn On Encryption"
        case .relocate: "Move Library"
        case .decrypt: "Turn Off Encryption"
        }
    }

    private func begin() {
        isRunning = true
        let move = LibraryMove(kind: kind, folder: kind == .decrypt ? nil : place, password: kind == .encrypt ? password : nil, trashesOld: trashesOld,
                               trashesSidecars: kind == .encrypt && trashesSidecars, stopsJob: stopsJob)
        Task { await model.moveLibrary(move) }
    }

    @ViewBuilder private var choices: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch kind {
            case .encrypt:
                Text("Your library is copied into an encrypted file, checked, and then used from there. If anything goes wrong, the library you have now stays in use.")
                placeRow
                passwordBox
                cleanup
            case .relocate:
                Text("The library is copied to the new place, checked, and then used from there. The recovery password stays the same.")
                placeRow
                Toggle("Move the copy in the old place to the Trash", isOn: $trashesOld)
            case .decrypt:
                Text("The library is copied back to its usual place on this Mac. Anyone who can open your files can then read the prompts, descriptions, notes and source photo copies.")
                Toggle("Move the encrypted copy to the Trash", isOn: $trashesOld)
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

    private var placeRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Where to keep it").font(.headline)
            HStack {
                Text(folder?.path ?? (kind == .relocate ? "No folder chosen" : "On this Mac, in the app’s own folder"))
                    .lineLimit(1).truncationMode(.middle).help(place.path)
                Spacer()
                Button("Choose…") {
                    if let url = model.chooseFolders(prompt: "Choose", message: "Choose a folder on this Mac or on a drive connected to it.", multiple: false).first { folder = url }
                }
            }
            if let placeProblem {
                Label(placeProblem, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
            } else if place.path.hasPrefix("/Volumes/") {
                Text("The app can open the library only while this drive is connected. Quit the app before you remove the drive.").foregroundStyle(.secondary)
            }
        }
    }

    private var passwordBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recovery password").font(.headline)
            HStack {
                Text(password).font(.body.monospaced()).accessibilityLabel("Recovery password")
                Spacer()
                Button(model.clipboard.isHolding ? "Copied" : "Copy") { model.clipboard.copy(password) }
            }
            .padding(10)
            .background(.quaternary, in: .rect(cornerRadius: 8))
            Text("A copied password is cleared from the clipboard after a minute and when you quit. It isn’t sent to your other devices. Paste it before then.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("This is shown only once. This Mac remembers it in the Keychain, so you won’t need to type it here. You need it on another Mac, or if the Keychain entry is lost. If you lose both, nobody can open the library, and there is no way to reset it.")
                .fixedSize(horizontal: false, vertical: true)
            Toggle("I saved this password in a safe place", isOn: $hasSaved)
        }
    }

    private var cleanup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("After the copy is checked").font(.headline)
            Toggle("Move the old unencrypted library to the Trash (\(size.formatted(.byteCount(style: .file))))", isOn: $trashesOld)
            Toggle(sidecarTitle, isOn: $trashesSidecars)
            Text("Sidecars are plain text files beside your images. They hold the full prompt, description, notes and source photo names, so encryption doesn’t protect them. Files that differ from the library or aren’t from this app stay, and are listed at the end.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !trashesOld || !trashesSidecars {
                Text("What you leave can still be read without the password. You can clean it up later in Settings > Library.").fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var sidecarTitle: String {
        if isCounting { return "Move sidecar files to the Trash and stop saving them (counting…)" }
        guard let sidecars else { return "Move sidecar files to the Trash and stop saving them" }
        return sidecars == 0 ? "Don’t save sidecar files (there are none now)"
                             : "Move \(AppModel.count(sidecars, "sidecar file")) to the Trash and stop saving them"
    }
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

    private var hasOld: Bool { !model.vault.leftovers.isEmpty }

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

/// For a library made on another Mac, or one that isn't in this Mac's settings.
private struct OpenEncryptedSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var file: URL?
    @State private var problem: String?
    @State private var isOpening = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Open an encrypted library").font(.title2.weight(.semibold))
            Text("The library on this Mac stays where it is, unencrypted, and isn’t used while the other one is open.").fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(file?.lastPathComponent ?? "No library chosen").foregroundStyle(file == nil ? .secondary : .primary).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Choose…") { if let url = LockedView.chooseLibrary() { file = url } }
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true) }
            if let file {
                PasswordEntry(isOpening: isOpening) { password in
                    isOpening = true
                    Task {
                        if let failure = await model.unlock(file, password: password) { problem = LockedView.explain(failure).text } else { dismiss() }
                        isOpening = false
                    }
                }
            }
            Spacer()
            HStack { Spacer(); Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(isOpening) }
        }
        .padding(20)
        .frame(width: 480, height: 300)
        .interactiveDismissDisabled(isOpening)
    }
}

struct PasswordEntry: View {
    var isOpening = false
    let open: (String) -> Void
    @State private var password = ""

    var body: some View {
        HStack {
            SecureField("Recovery password", text: $password).textFieldStyle(.roundedBorder).onSubmit(submit)
            Button("Unlock", action: submit).disabled(password.isEmpty || isOpening)
            if isOpening { ProgressView().controlSize(.small) }
        }
    }

    private func submit() {
        guard !password.isEmpty, !isOpening else { return }
        open(password)
        password = ""
    }
}

/// The main window while the encrypted library can't be opened.
struct LockedView: View {
    @Environment(AppModel.self) private var model
    let problem: VaultProblem
    @State private var isOpening = false

    var body: some View {
        let words = Self.explain(problem)
        ContentUnavailableView {
            Label(words.title, systemImage: words.symbol)
        } description: {
            Text(words.text)
        } actions: {
            if asksForPassword {
                PasswordEntry(isOpening: isOpening) { password in unlock(model.vault.candidate, password) }.frame(maxWidth: 420)
            }
            HStack {
                Button("Try Again") { Task { await model.start() } }
                    .buttonStyle(.borderedProminent)
                if problem != .anotherApp { Button("Locate Library…") { if let url = Self.chooseLibrary() { unlock(url, nil) } } }
                Button("Quit") { NSApp.terminate(nil) }
            }
            .disabled(isOpening)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            if case .driveMissing = problem, !isOpening { Task { await model.start() } }
        }
    }

    private var asksForPassword: Bool { problem == .needsPassword || problem == .wrongPassword }

    private func unlock(_ file: URL?, _ password: String?) {
        isOpening = true
        Task {
            _ = await model.unlock(file, password: password)
            isOpening = false
        }
    }

    static func chooseLibrary() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "sparsebundle")].compactMap { $0 }
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        panel.message = "Choose “\(LibraryVault.fileName)”."
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func explain(_ problem: VaultProblem) -> (title: String, text: String, symbol: String) {
        switch problem {
        case .driveMissing(let name):
            ("“\(name)” isn’t connected", "Your encrypted library is on that drive. Connect it to continue. Finished work is saved. Always quit Comfy Output Org before you remove the drive.", "externaldrive.badge.exclamationmark")
        case .notFound(let path):
            ("The library isn’t where it was", "It was at \(path). If you moved it, choose Locate Library. No new library was created.", "questionmark.folder")
        case .needsPassword:
            ("Enter the recovery password", "This Mac’s Keychain doesn’t have the password for this library. Without the recovery password, the library can’t be opened.", "lock")
        case .wrongPassword:
            ("That password didn’t open the library", "Check it and try again. If the recovery password and the Keychain entry are both lost, the library can’t be opened.", "lock.trianglebadge.exclamationmark")
        case .openElsewhere(let place):
            ("The library is open somewhere else", "macOS has it open at \(place). Eject it in Finder, then try again.", "lock.open.trianglebadge.exclamationmark")
        case .anotherApp:
            ("Comfy Output Org is already open", "Another copy of the app is using this library. Quit that copy, then try again.", "macwindow.on.rectangle")
        case .notALibrary:
            ("This isn’t a Comfy Output Org library", "The file opened, but there is no library in it. Choose another, or restore the library from a backup.", "questionmark.folder")
        case .notEncrypted:
            ("This library isn’t encrypted", "macOS couldn’t confirm that the file is encrypted, so it wasn’t opened. It may have been replaced or damaged. Try again, or choose another file.", "lock.slash")
        case .damaged:
            ("The app doesn’t know where the library is", "The file that remembers its place is damaged. Your library itself isn’t affected. Choose Locate Library, then enter the recovery password.", "exclamationmark.triangle")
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
