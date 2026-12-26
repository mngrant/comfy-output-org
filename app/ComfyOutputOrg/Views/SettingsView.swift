import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings() }
            Tab("Grading", systemImage: "checkmark.seal") { GradingSettings() }
            Tab("Source Photos", systemImage: "person.crop.square") { SourceSettings() }
            Tab("Library", systemImage: "externaldrive") { LibrarySettings() }
            Tab("Rented GPU", systemImage: "network") { RemoteSettings() }
            Tab("Health Check", systemImage: "stethoscope") { HealthPane() }
        }
        .frame(width: 700, height: 560)  // wide enough for every tab
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section("Analysis engine") {
                LabeledContent("Folder") {
                    Text(model.engineDirectory.path).lineLimit(1).truncationMode(.middle).help(model.engineDirectory.path)
                }
                HStack {
                    Spacer()
                    if let builtIn = EngineLocation.builtIn, builtIn.path != model.engineDirectory.path {
                        Button("Use Default") { model.engineDirectory = builtIn }
                    }
                    Button("Choose…") {
                        if let url = model.chooseFolders(prompt: "Choose", message: "Choose the project’s “engine” folder.", multiple: false).first {
                            model.engineDirectory = url
                        }
                    }
                }
            }
            Section {
                Toggle("Keep copies of source photos", isOn: Binding(
                    get: { model.setting("keep_source_copies") == "1" },
                    set: { model.setSetting("keep_source_copies", $0 ? "1" : "0") }))
            } footer: {
                Text("Copies are kept with the library, so likeness can still be graded if the original is moved.")
                    .foregroundStyle(.secondary)
            }
            ActivityLogSettings()
        }
        .formStyle(.grouped)
        .disabled(model.phase == .starting)
    }
}

struct ActivityLogSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage("keepsActivityLog") private var isOn = true
    @State private var isConfirming = false
    @State private var exists = false

    var body: some View {
        Section {
            Toggle("Keep an activity log on this Mac", isOn: $isOn)
            HStack {
                Spacer()
                Button("Show in Finder") {
                    model.log.flush()
                    NSWorkspace.shared.activateFileViewerSelecting([model.log.file])
                }
                Button("Delete Log…") { isConfirming = true }
            }
            .disabled(!exists)
        } footer: {
            Text("Notes what you do and what the app decides and why: how long runs take compared with the estimate, when the queue waits, what happens to rented GPUs, which lists and keys you use, and how often you agree with the grades. It never holds file names, folders, prompts or keys, and is never sent anywhere.")
                .foregroundStyle(.secondary)
        }
        .onChange(of: isOn) { model.log.isOn = isOn }
        .task { exists = FileManager.default.fileExists(atPath: model.log.file.path) }
        .confirmationDialog("Delete the activity log?", isPresented: $isConfirming, titleVisibility: .visible) {
            Button("Delete Log", role: .destructive) { model.log.clear(); exists = false }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Your images, grades and settings stay as they are.") }
    }
}

@MainActor
func settingBinding(_ model: AppModel, _ key: String) -> Binding<String> {
    Binding(get: { model.setting(key) }, set: { model.setSetting(key, $0) })
}

struct GradingSettings: View {
    @Environment(AppModel.self) private var model
    @State private var models: [AppModel.VisionModel]?
    @State private var modelProblem: String?
    @State private var calibration: AppModel.Calibration?
    @State private var calibrationProblem: String?

    var body: some View {
        Form {
            Section {
                Picker("Vision model", selection: settingBinding(model, "vision_model")) {
                    ForEach(choices, id: \.self) { name in Text(label(name)).tag(name) }
                }
                if let modelProblem { Text(modelProblem).foregroundStyle(.secondary) }
                HStack {
                    Spacer()
                    Button("Find Installed Models") { Task { await loadModels() } }.disabled(model.job != nil)
                }
            } footer: {
                Text("Only models installed on this Mac are listed.").foregroundStyle(.secondary)
            }
            Section {
                Toggle("Double-check hands with Clef 2", isOn: Binding(
                    get: { model.setting("hand_model") != "off" },
                    set: { model.setSetting("hand_model", $0 ? AppModel.handChecker : "off") }))
            } footer: {
                Text("A second model that only judges whether a hand looks right. It runs on this Mac and needs about 30 GB of memory while images are analyzed. If it isn’t installed, hands are checked by the vision model alone. Health Check shows whether it is there.").foregroundStyle(.secondary)
            }
            Section {
                Toggle("Check the whole scene for an artificial look", isOn: Binding(
                    get: { model.setting("scene_check") != "0" },
                    set: { model.setSetting("scene_check", $0 ? "1" : "0") }))
            } footer: {
                Text("Looks at skin on the whole body, hair, clothing, objects, background and light for anything that looks like plastic or a computer rendering, unless the prompt asked for it. It is a question of its own for each image, so on this Mac an image takes about 10 seconds longer. On a rented GPU that gets whole images it costs little time.").foregroundStyle(.secondary)
            }
            Section {
                threshold("Pass at or above", key: "pass_at", range: 1...100, step: 1, digits: 0)
                threshold("Fail below", key: "fail_below", range: 0...99, step: 1, digits: 0)
                if value("fail_below") >= value("pass_at") { Text("“Fail below” needs to be lower than “Pass at or above”.") }
            } header: {
                Text("Image grade, 0 to 100")
            } footer: {
                Text("Grades in between go to Needs a Look. New levels are applied to images you already graded, without analyzing them again.").foregroundStyle(.secondary)
            }
            Section {
                threshold("Pass at or above", key: "likeness_pass_cosine", range: 0.05...1, step: 0.01, digits: 2)
                threshold("Fail below", key: "likeness_fail_cosine", range: 0...0.95, step: 0.01, digits: 2)
                if value("likeness_fail_cosine") >= value("likeness_pass_cosine") {
                    Text("“Fail below” needs to be lower than “Pass at or above”.")
                }
            } header: {
                Text("Face match, 0 to 1")
            } footer: {
                Text("How close a face must be to its source photo. Higher is stricter. New levels are applied to earlier grades too.").foregroundStyle(.secondary)
            }
            Section {
                if let calibration { result(calibration) }
                if let calibrationProblem { Text(calibrationProblem) }
                HStack {
                    Spacer()
                    Button("Compare Grades with My Decisions") { Task { await calibrate() } }.disabled(model.job != nil)
                }
            } header: {
                Text("Calibrate")
            } footer: {
                Text("Uses the images you marked Keep or Reject to suggest better pass and fail levels.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .disabled(model.phase != .ready)
    }

    private var choices: [String] {
        let current = model.setting("vision_model")
        let names = (models ?? []).map(\.name)
        return names.contains(current) ? names : [current] + names
    }

    private func label(_ name: String) -> String {
        if let bytes = models?.first(where: { $0.name == name })?.bytes { return "\(name) (\(bytes.formatted(.byteCount(style: .file))))" }
        return models == nil ? name : "\(name) (not installed)"
    }

    private func value(_ key: String) -> Double { Double(model.setting(key)) ?? 0 }

    private func threshold(_ title: String, key: String, range: ClosedRange<Double>, step: Double, digits: Int) -> some View {
        let current = value(key)
        return Stepper(value: Binding(get: { current }, set: { model.setSetting(key, String(format: "%.\(digits)f", $0)) }),
                       in: range, step: step) {
            LabeledContent(title) { Text(current.formatted(.number.precision(.fractionLength(digits)))).monospacedDigit() }
        }
    }

    @ViewBuilder private func result(_ c: AppModel.Calibration) -> some View {
        LabeledContent("Images you decided on", value: c.reviewed.formatted())
        if let agreement = c.agreement {
            LabeledContent("Grades that matched you", value: (agreement <= 1 ? agreement : agreement / 100).formatted(.percent.precision(.fractionLength(0))))
        }
        if !c.note.isEmpty { Text(c.note) }
        if let fail = c.failBelow, let pass = c.passAt {
            LabeledContent("Suggested levels", value: "Pass at \(Int(pass.rounded())), fail below \(Int(fail.rounded()))")
            Button("Use Suggested Levels") {
                model.setSetting("pass_at", String(Int(pass.rounded())))
                model.setSetting("fail_below", String(Int(fail.rounded())))
            }
        }
    }

    private func loadModels() async {
        switch await model.visionModels() {
        case .success(let found):
            models = found
            modelProblem = found.isEmpty ? "No vision models were found. Install one in Ollama, then look again." : nil
        case .failure(let failure): modelProblem = failure.text
        }
    }

    private func calibrate() async {
        switch await model.calibrate() {
        case .success(let result): calibration = result; calibrationProblem = nil
        case .failure(let failure): calibrationProblem = failure.text
        }
    }
}

private struct SourceSettings: View {
    @Environment(AppModel.self) private var model
    @State private var selected: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Comfy Output Org looks in these folders for the face and reference photos named in your workflows. It looks in your image folders too.")
                .fixedSize(horizontal: false, vertical: true)
            List(model.sourceDirs, id: \.self, selection: $selected) { path in
                Label(path, systemImage: ICloud.contains(path + "/") ? "icloud" : "folder").lineLimit(1).truncationMode(.middle).help(path)
            }
            .listStyle(.bordered)
            .overlay {
                if model.sourceDirs.isEmpty { Text("No source photo folders added").foregroundStyle(.secondary) }
            }
            HStack {
                Button("Add…") {
                    let added = model.chooseFolders(prompt: "Add", message: "Choose folders that hold face or reference photos.").map(\.path)
                    if !added.isEmpty { model.setPendingSourceDirs(model.pendingSourceDirs + added.filter { !model.sourceDirs.contains($0) }) }
                }
                Button("Remove") {
                    if let path = selected { Task { await model.removeSourceDir(path) } }
                    selected = nil
                }
                .disabled(selected == nil || model.job != nil)
                .help("Stop looking in this folder. The files stay on disk.")
                Spacer()
                Button("Refresh Now") { model.refreshIndex() }.disabled(model.job != nil || model.roots.isEmpty)
            }
            Text("New folders are read at the next refresh. Removing a folder leaves its files on disk.").foregroundStyle(.secondary)
        }
        .padding(20)
        .disabled(model.phase != .ready)
    }
}

private struct HealthPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let health = model.health {
                ScrollView { HealthList(checks: health).frame(maxWidth: .infinity, alignment: .leading) }
            } else {
                ContentUnavailableView("Not checked yet", systemImage: "stethoscope",
                                       description: Text("Checks the engine, the vision model and the face models."))
            }
            HealthActions()
        }
        .padding(20)
    }
}

struct HealthSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HealthPane()
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }.padding([.horizontal, .bottom], 20)
        }
        .frame(width: 540, height: 440)
    }
}

struct HealthList: View {
    let checks: [HealthCheck]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(checks) { check in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: check.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(check.ok ? .green : .orange)
                        .accessibilityLabel(check.ok ? "Ready" : "Needs attention")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(check.name).fontWeight(.medium)
                        if !check.detail.isEmpty { Text(check.detail).foregroundStyle(.secondary).textSelection(.enabled) }
                        if !check.ok, let fix = check.fix { Text(fix).textSelection(.enabled) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct HealthActions: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(model.health == nil ? "Run Health Check" : "Check Again") { Task { await model.checkHealth() } }
                Button("Download Face Models") { Task { await model.downloadFaceModels() } }
                if let job = model.job {
                    ProgressView().controlSize(.small)
                    Text("\(job.title)…").foregroundStyle(.secondary)
                }
            }
            .disabled(model.job != nil)
            Text("Face models download once from the internet. Your images stay on this Mac unless you turn on Rented GPU.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}
