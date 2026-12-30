import SwiftUI

/// Build a folder layout, preview it, then move. Nothing moves until Move is pressed.
struct OrganizeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let ids: [Int64]
    /// Used by the layout check, which can't press buttons.
    var previewsAtOnce = false

    @State private var template = LayoutToken.presets[0].template
    @State private var destination = ""
    @AppStorage("organizeRemovesCopies") private var removesCopies = true
    @State private var plan: OrganizePlan?
    @State private var planned: String?
    @State private var problem: String?
    @State private var isPlanning = false

    private var movable: [Int64] { model.movable(ids) }
    private var templateProblem: String? { LayoutToken.problem(in: template) }
    /// Changes whenever the preview would no longer match what Move does.
    private var request: String { "\(template)\n\(destination)\n\(removesCopies)" }
    private var isCurrent: Bool { plan != nil && planned == request }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Organize \(AppModel.count(movable.count, "image"))").font(.title2.weight(.semibold))
                if movable.count < ids.count {
                    Text("\(AppModel.count(ids.count - movable.count, "image")) missing from this Mac will be left alone.")
                        .foregroundStyle(.secondary)
                }
            }
            layoutBuilder
            destinationRow
            Toggle("Move extra copies of the same image to the Trash", isOn: $removesCopies)
                .help("One copy always stays. Files are compared byte for byte before anything goes to the Trash.")
            if let cloudNote {
                Label(cloudNote, systemImage: "icloud").fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            preview.frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .padding(20)
        .frame(width: 760, height: 640)
        .interactiveDismissDisabled(isPlanning)
        .task {
            template = model.organizeChoice.template
            destination = model.organizeChoice.destination
            if previewsAtOnce { await makePlan() }
        }
    }

    private var layoutBuilder: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Folder layout").font(.headline)
                Spacer()
                Menu("Presets") {
                    ForEach(LayoutToken.presets, id: \.template) { preset in
                        Button(preset.name) { template = preset.template }
                    }
                }
                .fixedSize()
                Menu("Add Level") {
                    ForEach(LayoutToken.allCases) { token in
                        Button(token.label) { add(token) }
                    }
                }
                .fixedSize()
            }
            TextField("Folder layout", text: $template)
                .font(.body.monospaced())
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .accessibilityLabel("Folder layout")
            Text(templateProblem ?? "Each / starts a new folder inside the last one. You can type your own names too.")
                .font(.callout)
                .foregroundStyle(templateProblem == nil ? .secondary : .primary)
        }
    }

    private var destinationRow: some View {
        HStack {
            Text("Move into").font(.headline)
            Text(destination.isEmpty ? "No folder chosen" : destination)
                .foregroundStyle(destination.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(destination)
            Spacer()
            Button("Choose…") {
                if let url = model.chooseFolders(prompt: "Choose", message: "Choose the folder the new folders go in.", multiple: false).first {
                    destination = url.path
                }
            }
        }
    }

    @ViewBuilder private var preview: some View {
        if isPlanning {
            ProgressView("Working out where each file goes…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let problem {
            ContentUnavailableView("No preview", systemImage: "exclamationmark.triangle", description: Text(problem))
        } else if let plan, isCurrent {
            if plan.isEmpty {
                ContentUnavailableView("Nothing needs to move", systemImage: "checkmark.circle",
                                       description: Text("Every image is already in the right folder."))
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 12) {
                        FolderTree(title: "Now", nodes: FolderNode.tree(files: plan.moves.map(\.src)))
                        Image(systemName: "arrow.right").foregroundStyle(.secondary).padding(.top, 60).accessibilityHidden(true)
                        FolderTree(title: "After", nodes: FolderNode.tree(files: plan.moves.map(\.dst), base: plan.dest))
                    }
                    if !plan.renamed.isEmpty {
                        DisclosureGroup("\(AppModel.count(plan.renamed.count, "file")) will get a number added, because the name is already taken") {
                            List(plan.renamed, id: \.imageID) { move in
                                Text("\((move.src as NSString).lastPathComponent) becomes \((move.dst as NSString).lastPathComponent)")
                            }
                            .frame(height: 90)
                        }
                    }
                    if !plan.copies.isEmpty {
                        DisclosureGroup("\(AppModel.count(plan.copies.count, "extra copy", plural: "extra copies")) will go to the Trash, because the same image stays") {
                            List(plan.copies, id: \.imageID) { copy in
                                Text("\(Self.short(copy.path)) is the same as \(Self.short(copy.keep))")
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help("\(copy.path)\n\(copy.keep)")
                            }
                            .frame(height: 90)
                        }
                    }
                }
            }
        } else {
            ContentUnavailableView("Preview before moving", systemImage: "eye",
                                   description: Text("Choose a layout and a folder, then press Preview. Nothing moves until you press Move."))
        }
    }

    private var footer: some View {
        HStack {
            Text("You can put everything back with Undo.").foregroundStyle(.secondary)
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Preview") { Task { await makePlan() } }
                .disabled(isPlanning || model.job != nil || templateProblem != nil || destination.isEmpty || movable.isEmpty)
            Button(moveTitle) {
                dismiss()
                Task { await model.applyPlan() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!isCurrent || isPlanning || model.job != nil || plan?.isEmpty != false)
        }
    }

    private var moveTitle: String {
        let moves = isCurrent ? plan?.moves.count ?? 0 : 0, copies = isCurrent ? plan?.copies.count ?? 0 : 0
        let trash = "Trash \(AppModel.count(copies, "Copy", plural: "Copies"))"
        if copies == 0 { return "Move \(AppModel.count(moves, "Image"))" }
        return moves == 0 ? trash : "Move \(AppModel.count(moves, "Image")), \(trash)"
    }

    /// The folder and the file name, enough to tell two copies apart.
    private static func short(_ path: String) -> String {
        (path as NSString).pathComponents.suffix(2).joined(separator: "/")
    }

    private var cloudNote: String? {
        let stays = ICloud.contains(destination + "/"), leaves = movable.contains { ICloud.contains(model.item($0)?.path ?? "") }
        guard stays || leaves else { return nil }
        guard !stays, !destination.isEmpty else { return "Some of these folders are in iCloud Drive. Moving files there also moves them on your other devices." }
        let files = model.arriving(movable, in: destination), size = files.reduce(0) { $0 + ($1.sizeBytes ?? 0) }
        let note = "These images will leave iCloud Drive, so they won’t be on your other devices anymore."
        return files.isEmpty ? note : note + " \(AppModel.count(files.count, "image")) will arrive from iCloud during the move (\(size.formatted(.byteCount(style: .file))))."
    }

    private func add(_ token: LayoutToken) {
        let trimmed = template.trimmingCharacters(in: .whitespaces)
        template = trimmed.isEmpty ? token.token : trimmed.hasSuffix("/") ? trimmed + token.token : "\(trimmed)/\(token.token)"
    }

    private func makePlan() async {
        isPlanning = true
        model.organizeChoice = AppModel.OrganizeChoice(template: template, destination: destination)
        problem = nil
        plan = nil
        let asked = request
        switch await model.makePlan(template: template.trimmingCharacters(in: .whitespaces), destination: destination, ids: ids, removingCopies: removesCopies) {
        case .success(let result):
            plan = result
            planned = asked
        case .failure(let failure):
            problem = failure.text
        }
        isPlanning = false
    }
}

private struct FolderTree: View {
    let title: String
    let nodes: [FolderNode]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            List {
                ForEach(nodes) { FolderRow(node: $0, isOpen: true) }
            }
            .listStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct FolderRow: View {
    let node: FolderNode
    @State var isOpen = false

    var body: some View {
        if let children = node.children {
            DisclosureGroup(isExpanded: $isOpen) {
                ForEach(children) { FolderRow(node: $0) }
            } label: {
                label
            }
        } else {
            label
        }
    }

    private var label: some View {
        Label(node.name, systemImage: "folder")
            .badge(node.count)
            .help(node.id)
            .accessibilityLabel("\(node.name), \(AppModel.count(node.count, "image"))")
    }
}

struct SubjectSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let ids: [Int64]
    @State private var subject = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Set the subject for \(AppModel.count(ids.count, "image"))").font(.headline)
            TextField("Subject", text: $subject, prompt: Text("Name of the person or thing"))
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            Text("Leave this empty to go back to the automatic subject.").foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear { subject = ids.first.flatMap(model.item)?.effectiveSubject ?? "" }
    }

    private func save() {
        model.review(ReviewChange(subjectOverride: .some(subject)), for: ids, named: "Subject")
        dismiss()
    }
}

struct ShortcutsSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let rows: [(String, String)] = [
        ("A and F, or arrow keys", "Previous and next image"), ("Shift + arrow keys", "Extend the selection"),
        ("Space or Return", "Open or close the viewer"), ("Esc", "Close the viewer"),
        ("D or K", "Keep"), ("X", "Reject"), ("Z or U", "Clear the decision"), ("1 to 5", "Rate"), ("0", "Clear the rating"),
        ("S", "Save the recipe"), ("R", "Reject and save the recipe"), ("G", "Write a prompt from the image"),
        ("C", "Compare 2 to 4 selected images"), ("Command + K", "Keep the largest version, reject the others"), ("Command + A", "Select everything in the list"),
        ("Command + Z", "Undo the last review change"), ("Pinch or Command + scroll", "Zoom in the viewer"),
        ("Double-click", "Open an image, or zoom in the viewer"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Keyboard Shortcuts").font(.title2.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 7) {
                ForEach(rows, id: \.0) { key, action in
                    GridRow {
                        Text(key).fontWeight(.medium)
                        Text(action)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
