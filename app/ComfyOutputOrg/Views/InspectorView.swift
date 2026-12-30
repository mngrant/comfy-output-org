import SwiftUI

struct InspectorView: View {
    @Environment(AppModel.self) private var model
    @State private var detail: ImageDetail?

    private var ids: [Int64] {
        if model.viewer == .closed, model.selection.count > 1 { return model.orderedSelection }
        guard model.viewer != .closed || !model.selection.isEmpty else { return [] }
        return model.cursor.map { [$0] } ?? []
    }

    var body: some View {
        let ids = ids
        Group {
            if ids.isEmpty {
                ContentUnavailableView("No Image Selected", systemImage: "photo",
                                       description: Text("Select an image to see its grade, issues and settings."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if ids.count == 1, let item = model.item(ids[0]) {
                            let detail = detail?.id == item.id ? detail : nil
                            SingleImageDetails(part: .grading, item: item, detail: detail)
                            ReviewEditor(ids: ids).id(ids)
                            RecipeSection(ids: ids)
                            SingleImageDetails(part: .workflow, item: item, detail: detail)
                        } else {
                            SelectionSummary(ids: ids)
                            ReviewEditor(ids: ids).id(ids)
                            RecipeSection(ids: ids)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .task(id: DetailKey(id: ids.count == 1 ? ids[0] : nil, revision: model.revision)) {
            guard ids.count == 1 else { return }
            detail = await model.detail(ids[0])
        }
    }
}

struct InspectorSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SelectionSummary: View {
    @Environment(AppModel.self) private var model
    let ids: [Int64]

    var body: some View {
        let items = ids.compactMap(model.item)
        let grades = items.compactMap(\.grade)
        InspectorSection(title: AppModel.count(ids.count, "image") + " selected") {
            if !grades.isEmpty {
                Text("Average grade \(Int((grades.reduce(0, +) / Double(grades.count)).rounded())), from \(AppModel.count(grades.count, "graded image")).")
            }
            Text("\(items.count { $0.review.decision == .keep }) to keep, \(items.count { $0.review.decision == .reject }) rejected, \(items.count { $0.review.decision == .none }) not reviewed.")
                .foregroundStyle(.secondary)
        }
        if model.canCompare && model.viewer == .closed {
            Button("Compare Side by Side") { model.openCompare() }
        }
    }
}

private struct SingleImageDetails: View {
    enum Part { case grading, workflow }

    @Environment(AppModel.self) private var model
    let part: Part
    let item: ImageItem
    let detail: ImageDetail?

    var body: some View {
        switch part {
        case .grading:
            grade
            if let detail {
                if !detail.issues.isEmpty { issues(detail.issues) }
                if item.isGraded { likeness(detail) }
            }
        case .workflow:
            if let detail {
                sources(detail)
                generation(detail)
                prompt(detail)
                models(detail)
            }
            file
        }
    }

    private var grade: some View {
        InspectorSection(title: item.isGraded ? item.verdict?.label ?? "Grade" : "Not graded yet") {
            if item.isGraded {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let letter = item.letter { Text(letter).font(.system(.largeTitle, design: .rounded).weight(.bold)) }
                    if let grade = item.grade { Text("\(Int(grade.rounded())) of 100").foregroundStyle(.secondary).monospacedDigit() }
                }
                .accessibilityElement(children: .combine)
                if let summary = detail?.summary, !summary.isEmpty { Text(summary).textSelection(.enabled) }
            } else if item.analysisFailed {
                Text(detail?.analysisError ?? "This image couldn’t be analyzed.")
                Button("Try Again") { model.analyze([item.id], again: true) }.disabled(model.job != nil)
            } else if item.status == .cloudOnly {
                Text("Only a preview is on this Mac. The workflow, subject and grade need the original.")
                Button("Analyze, Then Remove Copy") { model.requestCloudAnalysis([item.id]) }.disabled(model.job != nil)
                Button("Download and Keep") { model.requestDownload([item.id]) }.disabled(model.job != nil)
            } else if item.status == .missing {
                Text("The file is no longer where it was. If you moved it into another added folder, choose Refresh.")
            } else {
                Button("Analyze This Image") { model.analyze([item.id]) }.disabled(model.job != nil)
            }
            if item.isProvisional {
                Label("Provisional grade. The hand or prompt check still has to be done on this Mac.", systemImage: "hourglass")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Finish Check") { model.finishProvisional([item.id]) }.disabled(model.job != nil)
            }
            if let date = item.analyzedAt {
                Text("Analyzed \(Date(timeIntervalSince1970: date).formatted(date: .abbreviated, time: .shortened))")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let places = CloseUpPlace.summary(detail?.closeUps ?? []) {  // for failed images too
                Label(places, systemImage: "network").font(.callout).foregroundStyle(.secondary)
            }
            if let picture = item.shows.flatMap(model.item) {
                Label("This comparison sheet shows \(picture.filename) beside its inputs, so it has the same grade.", systemImage: "rectangle.split.3x1")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Show Finished Image") { model.openViewer(picture.id) }
            } else if item.isComposite {
                Label("This looks like a comparison sheet or several images joined together.", systemImage: "rectangle.split.3x1")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let sheet = model.sheet(of: item.id) {
                Button("Show Comparison Sheet") { model.openViewer(sheet.id) }
            }
        }
    }

    private func issues(_ issues: [Issue]) -> some View {
        InspectorSection(title: AppModel.count(issues.count, "Issue")) {
            ForEach(issues) { issue in
                Button {
                    let isOn = model.highlightedIssue == issue.id
                    if model.viewer == .closed { model.openViewer(item.id) }
                    model.showIssueBoxes = true
                    model.highlightedIssue = isOn ? nil : issue.id
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle().fill(SeverityStyle.color(issue.severity)).stroke(.secondary, lineWidth: 0.5).frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(issue.categoryLabel): \(SeverityStyle.label(issue.severity).lowercased())").fontWeight(.medium)
                            Text(issue.text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(6)
                    .contentShape(.rect)
                    .background(model.highlightedIssue == issue.id ? AnyShapeStyle(.selection.opacity(0.35)) : AnyShapeStyle(.clear),
                                in: .rect(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    guard model.viewer != .closed else { return }
                    if inside { model.highlightedIssue = issue.id }
                }
                .help(issue.box == nil ? "This issue has no exact place in the image" : "Show where this is in the image")
                .accessibilityLabel("\(issue.categoryLabel), severity \(issue.severity) of 5. \(issue.text)")
            }
        }
        .onHover { inside in if !inside, model.viewer != .closed { model.highlightedIssue = nil } }
    }

    @ViewBuilder private func likeness(_ detail: ImageDetail) -> some View {
        if let verdict = item.likeness {
            InspectorSection(title: "Likeness") {
                Label(verdict.label, systemImage: LikenessMark.symbol(verdict)).foregroundStyle(.primary)
                if verdict == .notGraded {
                    Text(detail.likenessReason ?? "No reason was recorded.").foregroundStyle(.secondary)
                } else {
                    if let score = item.likenessScore { Text("\(Int(score.rounded())) of 100").monospacedDigit() }
                    if let source = detail.sources.first(where: { $0.id == detail.likenessSourceID }) {
                        Text("Compared with \(source.name)").foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let reason = detail.likenessReason, !reason.isEmpty { Text(reason).foregroundStyle(.secondary) }
                }
            }
        }
    }

    @ViewBuilder private func generation(_ detail: ImageDetail) -> some View {
        let rows: [(String, String)] = [
            ("Model", item.model), ("Family", item.family),
            ("Seed", detail.seed.map { String($0) }), ("Steps", detail.steps.map { String($0) }),
            ("CFG", detail.cfg.map { $0.formatted(.number.precision(.fractionLength(0...2))) }),
            ("Sampler", detail.sampler), ("Scheduler", detail.scheduler), ("Face method", detail.likenessMethod),
        ].compactMap { label, value in value.map { (label, $0) } }
        InspectorSection(title: "Generation") {
            if rows.isEmpty {
                Text("No workflow was found in this file.").foregroundStyle(.secondary)
            } else {
                FactGrid(rows: rows)
            }
        }
    }

    @ViewBuilder private func prompt(_ detail: ImageDetail) -> some View {
        InspectorSection(title: "Prompt from Image") {
            Text("Describes this image for a new one, or for changing a part of it.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Write Prompt…", systemImage: "text.below.photo") { model.prompts.open(item.id) }.controlSize(.small)
                .disabled(![.present, .cloudOnly].contains(item.status))
        }
        if let prompt = item.prompt, !prompt.isEmpty {
            InspectorSection(title: "Prompt") {
                Text(prompt).textSelection(.enabled)
                Button("Copy Prompt", systemImage: "doc.on.doc") { model.copy(prompt) }.controlSize(.small)
            }
        }
        if let negative = detail.negativePrompt, !negative.isEmpty {
            DisclosureGroup("Negative Prompt") {
                Text(negative).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private func models(_ detail: ImageDetail) -> some View {
        let loras = detail.models.filter { $0.kind == "lora" }
        if !loras.isEmpty {
            InspectorSection(title: loras.count == 1 ? "LoRA" : "LoRAs") {
                ForEach(loras) { lora in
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
    }

    @ViewBuilder private func sources(_ detail: ImageDetail) -> some View {
        if !detail.sources.isEmpty {
            InspectorSection(title: detail.sources.count == 1 ? "Source Image" : "Source Images") {
                ForEach(detail.sources) { source in
                    HStack(alignment: .top, spacing: 10) {
                        if let path = source.resolvedPath {
                            SourceThumbnail(path: path, size: 84)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(source.name).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                            Text(source.role.label).foregroundStyle(.secondary)
                            if source.finderPath != nil {
                                Button("Show in Finder") { source.showInFinder() }.controlSize(.small)
                            } else {
                                Text(source.problem).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .contextMenu {
                        if source.finderPath != nil { Button("Show in Finder") { source.showInFinder() } }
                        Button("Copy Name") { model.copy(source.name) }
                    }
                }
            }
        }
    }

    private var file: some View {
        InspectorSection(title: "File") {
            FactGrid(rows: [
                ("Name", item.filename),
                ("Size", [item.width.flatMap { w in item.height.map { "\(w) × \($0)" } },
                          item.sizeBytes.map { $0.formatted(.byteCount(style: .file)) }].compactMap(\.self).joined(separator: ", ")),
                ("Created", Date(timeIntervalSince1970: item.createdAt).formatted(date: .abbreviated, time: .shortened)),
                ("Folder", item.folder),
            ].filter { !$0.1.isEmpty })
        }
    }
}

struct FactGrid: View {
    let rows: [(String, String)]

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 4) {
            ForEach(rows, id: \.0) { label, value in
                GridRow {
                    Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    Text(value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

/// Decision, rating, subject and notes for one image or the whole selection.
/// Give it `.id(ids)`, so a half-typed note is always saved to the images it was typed for.
private struct ReviewEditor: View {
    @Environment(AppModel.self) private var model
    let ids: [Int64]
    @State private var subject = ""
    @State private var notes = ""
    /// What the fields showed before typing. SwiftUI may set a field to its own text, so only a real difference is saved.
    @State private var loadedSubject = ""
    @State private var loadedNotes = ""
    @FocusState private var focus: Field?

    private enum Field { case subject, notes }

    private func shared<T: Equatable>(_ value: (ImageItem) -> T) -> T? {
        guard let first = model.item(ids[0]).map(value) else { return nil }
        return ids.dropFirst().allSatisfy { model.item($0).map(value) == first } ? first : nil
    }

    var body: some View {
        let hasOverride = ids.contains { model.item($0)?.review.subjectOverride != nil }
        InspectorSection(title: "Your Review") {
            DecisionButtons(decision: shared(\.review.decision)) { decision in
                model.review(ReviewChange(decision: decision), for: ids, named: decision == .none ? "Clear Decision" : decision.label)
            }
            RatingControl(rating: shared(\.review.rating)) { model.review(ReviewChange(rating: $0), for: ids, named: "Rating") }

            Text("Subject").foregroundStyle(.secondary).padding(.top, 4)
            TextField("Subject", text: $subject,
                      prompt: Text(shared(\.effectiveSubject) == nil && ids.count > 1 ? "Different subjects" : "Unknown subject"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .focused($focus, equals: .subject)
                .onSubmit { save() }
            if hasOverride {
                Button("Use Automatic Subject") {
                    subject = loadedSubject
                    model.review(ReviewChange(subjectOverride: .some(nil)), for: ids, named: "Automatic Subject")
                }
                .controlSize(.small)
            }

            Text("Notes").foregroundStyle(.secondary).padding(.top, 4)
            TextField("Notes", text: $notes,
                      prompt: Text(shared(\.review.notes) == nil && ids.count > 1 ? "Different notes" : "Add a note"), axis: .vertical)
                .lineLimit(2...8)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .focused($focus, equals: .notes)
                .onSubmit { save() }
        }
        .onAppear(perform: load)
        .onDisappear(perform: save)
        .onChange(of: focus) { save() }
        .onChange(of: shared(\.review)) { if focus == nil { load() } }
        .onChange(of: shared(\.effectiveSubject)) { if focus == nil { load() } }
    }

    private func load() {
        subject = (shared(\.effectiveSubject) ?? nil) ?? ""
        notes = (shared(\.review.notes) ?? nil) ?? ""
        loadedSubject = subject
        loadedNotes = notes
    }

    private func save() {
        if subject != loadedSubject {
            loadedSubject = subject
            model.review(ReviewChange(subjectOverride: .some(subject)), for: ids, named: "Subject")
        }
        if notes != loadedNotes {
            loadedNotes = notes
            model.review(ReviewChange(notes: .some(notes)), for: ids, named: "Notes")
        }
    }
}
