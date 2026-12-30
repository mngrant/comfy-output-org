import SwiftUI

struct PromptSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let id: Int64

    var body: some View {
        @Bindable var maker = model.prompts
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 20) {
                if let item = model.item(id) {
                    VStack(alignment: .leading, spacing: 8) {
                        ThumbnailView(item: item, size: 230).clipShape(.rect(cornerRadius: 6))
                        Text(item.filename).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(width: 224)
                        Label("The model on this Mac looks at the image. It isn’t sent anywhere to write the prompt.", systemImage: "lock")
                            .font(.callout).foregroundStyle(.secondary).frame(width: 224, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    }
                }
                VStack(alignment: .leading, spacing: 14) {
                    wishes
                    result
                    Divider()
                    ComfyPart()
                }
            }
            .padding(20)
            Divider()
            HStack {
                if let message = maker.message {
                    Label(message.text, systemImage: message.isProblem ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(.callout).lineLimit(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                Spacer(minLength: 12)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 820)
        .onDisappear { maker.close() }
        .confirmationDialog("Send this to another computer?", isPresented: Binding(get: { maker.question != nil }, set: { if !$0 { maker.question = nil } }),
                            titleVisibility: .visible, presenting: maker.question) { delivery in
            Button("Send") { maker.confirm(delivery, always: false) }
            Button(maker.mode == .edit ? "Send, and Don’t Ask Again for Images to This Address" : "Send, and Don’t Ask Again for Prompts to This Address") { maker.confirm(delivery, always: true) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text(maker.warning) }
    }

    @ViewBuilder private var wishes: some View {
        @Bindable var maker = model.prompts
        VStack(alignment: .leading, spacing: 10) {
            Text("Prompt from Image").font(.title2.weight(.semibold))
            Picker("Purpose", selection: $maker.mode) { ForEach(PromptMaker.Mode.allCases) { Text($0.label).tag($0) } }
                .pickerStyle(.segmented).labelsHidden()
            if maker.mode == .text {
                Text("Describes everything in the image, including the character, so that a text-to-image workflow can make it again.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Picker("Replace", selection: $maker.part) { ForEach(PromptMaker.Part.allCases) { Text($0.label).tag($0) } }.fixedSize()
                if maker.part == .item { LabeledContent("What") { TextField("What", text: $maker.item, prompt: Text("The bag on the chair")).textFieldStyle(.roundedBorder).labelsHidden() } }
                LabeledContent("With") { TextField("With", text: $maker.wish, prompt: Text(maker.part.example), axis: .vertical).lineLimit(1...3).textFieldStyle(.roundedBorder).labelsHidden() }
                Text("Everything else is to stay as it is.").foregroundStyle(.secondary)
            }
        }
        .disabled(maker.writingSince != nil)
    }

    @ViewBuilder private var result: some View {
        @Bindable var maker = model.prompts
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Written as", selection: $maker.style) { ForEach(PromptMaker.Style.choices(maker.mode)) { Text($0.label).tag($0) } }
                    .fixedSize().help(maker.style.hint).disabled(maker.writingSince != nil)
                Spacer()
                if let since = maker.writingSince {
                    ProgressView().controlSize(.small)
                    Text(since, style: .timer).monospacedDigit().foregroundStyle(.secondary)
                    Button("Stop") { maker.stopWriting() }
                } else {
                    Button(maker.prompt.isEmpty ? "Write Prompt" : "Write Again") { maker.write() }
                        .keyboardShortcut(.return, modifiers: .command).disabled(!maker.canWrite)
                }
            }
            Text(maker.style.hint).font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $maker.prompt)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 170)
                .background(.background, in: .rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
                .overlay(alignment: .topLeading) {
                    if maker.prompt.isEmpty {
                        Text(maker.writingSince == nil ? "The prompt appears here. You can change it." : "Looking at the image. This takes longer while this Mac analyzes or generates images.")
                            .foregroundStyle(.secondary).padding(.horizontal, 11).padding(.vertical, 6).allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("Prompt")
            if let problem = maker.problem { Label(problem, systemImage: "exclamationmark.triangle").font(.callout).fixedSize(horizontal: false, vertical: true) }
            Button("Copy Prompt", systemImage: "doc.on.doc") { model.copy(maker.prompt) }.disabled(maker.prompt.isEmpty)
        }
    }
}

/// Which workflow takes the prompt, and where it goes.
private struct ComfyPart: View {
    @Environment(AppModel.self) private var model
    @State private var address = ""
    @FocusState private var isTyping: Bool

    var body: some View {
        @Bindable var maker = model.prompts
        VStack(alignment: .leading, spacing: 10) {
            Text("ComfyUI").font(.headline)
            Picker("Workflow", selection: Binding(get: { maker.recipeID }, set: { maker.choose(recipe: $0) })) {
                Text("The one that made this image").tag(Int64?.none)
                let recipes = maker.recipeChoices
                if !recipes.isEmpty { Divider() }
                ForEach(recipes) { Text("Recipe: \([$0.family ?? $0.model, String($0.title.prefix(50))].compactMap(\.self).joined(separator: ", "))").tag(Int64?.some($0.id)) }
            }
            .frame(maxWidth: 480, alignment: .leading)
            if maker.mode == .edit, maker.workflow.slots.count > 1 {
                Picker("This image goes into", selection: $maker.slot) { ForEach(maker.workflow.slots) { Text("\($0.title) (was \($0.file))").tag($0.node) } }
                    .frame(maxWidth: 480, alignment: .leading)
            }
            if maker.workflow == .reading {
                Text("Reading the workflow…").font(.callout).foregroundStyle(.secondary)
            } else if let problem = maker.workflowProblem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                TextField("Address", text: $address, prompt: Text("On this Mac")).textFieldStyle(.roundedBorder).frame(width: 200).focused($isTyping)
                    .onSubmit { maker.setAddress(address) }
                    .onChange(of: isTyping) { if !isTyping, address != maker.address { maker.setAddress(address) } }
                    .help("Leave this empty for ComfyUI on this Mac. For another computer or a cloud GPU, enter its address and port, such as 192.168.1.20:8188.")
                status
                Button("Look Again", systemImage: "arrow.clockwise") { maker.setAddress(address) }.labelStyle(.iconOnly).disabled(maker.connection == .looking)
            }
            HStack {
                Button("Run Now", systemImage: "play") { maker.deliver(.run) }.disabled(!maker.canDeliver || maker.server == nil)
                    .help("ComfyUI makes the image right away, with a new seed")
                Button("Add Without Running", systemImage: "tray.and.arrow.down") { maker.deliver(.save) }.disabled(!maker.canAdd || maker.server == nil)
                    .help(maker.canDeliver && !maker.canAdd ? "This workflow has no layout for ComfyUI’s window, so it can only be run or saved" : "Adds it to the Workflows list in ComfyUI, where you open and run it yourself")
                Button("Save Workflow…", systemImage: "square.and.arrow.down") { Task { await maker.saveWorkflow() } }.disabled(!maker.canDeliver)
                if maker.delivering != nil { ProgressView().controlSize(.small) }
            }
        }
        .onAppear { address = maker.address }
    }

    @ViewBuilder private var status: some View {
        switch model.prompts.connection {
        case .looking: Text("Looking…").foregroundStyle(.secondary)
        case .none: Text("No ComfyUI is running on this Mac.").foregroundStyle(.secondary)
        case .problem(let text): Label(text, systemImage: "exclamationmark.triangle").font(.callout).fixedSize(horizontal: false, vertical: true)
        case .found(let server):
            Label("ComfyUI\(server.version.map { " \($0)" } ?? "") \(server.isHere ? "is running on this Mac" : "answers at this address")", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        }
    }
}

/// The same command in every place that has one.
struct PromptCommand: View {
    let model: AppModel
    let ids: [Int64]
    var showsKey = false

    var body: some View {
        Button("Prompt from Image…\(showsKey ? " (G)" : "")") { ids.first.map(model.prompts.open) }
            .disabled(ids.count != 1 || !ids.allSatisfy { [.present, .cloudOnly].contains(model.item($0)?.status) })
    }
}
