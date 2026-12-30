import SwiftUI

/// Follows the analysis image by image: what the model is looking at, and what it says.
struct LiveView: View {
    @Environment(AppModel.self) private var model
    @State private var zoom = ZoomState()

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            if let live = model.live, live.imageID != nil || !model.queue.isEmpty {
                HStack(spacing: 0) {
                    if let id = live.imageID { picture(live, id) } else { gettingReady }
                    Divider()
                    VStack(spacing: 0) {
                        RentedGPUPanel()
                        if live.imageID != nil { LiveSteps(live: live).frame(maxHeight: .infinity) }
                        if model.queueIsOpen {
                            if live.imageID != nil { Divider() }
                            LiveQueue().frame(maxHeight: model.queue.isEmpty ? nil : .infinity)
                        }
                    }
                    .frame(width: 330)
                }
                if !live.recent.isEmpty {
                    Divider()
                    recent(live.recent)
                }
            } else {
                gettingReady
            }
        }
        .background(.background)
        .onChange(of: model.live?.imageID) { zoom = ZoomState() }
    }

    private var gettingReady: some View {
        ContentUnavailableView {
            Label(model.job == nil ? "Nothing to watch" : "Getting ready", systemImage: "hourglass")
        } description: {
            Text(model.job == nil ? "Nothing is being analyzed. Go back to the grid and choose Analyze."
                                  : "The first image can take a minute, because the vision model has to load.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button("Back to Grid", systemImage: "square.grid.2x2") { model.closeViewer() }
                .help("Back to the grid (Esc). The analysis continues.")
            if let live = model.live, live.imageID != nil {
                Text((live.path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                if model.job != nil, live.graded == nil {
                    Text(live.startedAt, style: .timer)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Time on this image")
                }
                Spacer()
                Label(live.modelName, systemImage: "cpu")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help("The vision model in use. It runs on this Mac. Change it in Settings. Pictures go to a rented GPU only while the orange bar says so.")
            } else {
                Spacer()
            }
            Button("Fit") { zoom = ZoomState() }.disabled(zoom.isFit)
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    @ViewBuilder private func picture(_ live: LiveAnalysis, _ id: Int64) -> some View {
        let item = model.item(id)
        ImagePane(id: item?.id, path: live.path, status: item?.status ?? .present, version: item?.modifiedAt ?? 0,
                  name: (live.path as NSString).lastPathComponent, issues: live.issues, zoom: $zoom,
                  focus: ImagePane.Focus(area: live.current?.box, marks: live.graded == nil ? live.faces + live.hands : []))
            .id(id)
            .background(Color(nsColor: .underPageBackgroundColor))
            .overlay(alignment: .bottomLeading) {
                if live.graded == nil, let step = live.current {
                    PaneCaption(text: step.box == nil ? step.title : "\(step.title). The model sees only the bright area.")
                }
            }
    }

    private func recent(_ images: [LiveAnalysis.Graded]) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                Text("Just graded").foregroundStyle(.secondary)
                ForEach(images) { image in
                    let name = (image.path as NSString).lastPathComponent
                    Button { model.openViewer(image.id, among: images.map(\.id).filter { model.item($0) != nil }) } label: {
                        HStack(spacing: 5) {
                            GradeBadge(letter: image.letter, grade: image.grade)
                            Text(name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 130)
                        }
                    }
                    .help("Open \(name). The analysis continues.")
                    .disabled(model.item(image.id) == nil)
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
        }
        .scrollIndicators(.never)
    }
}

/// What comes next. Drag to reorder.
private struct LiveQueue: View {
    @Environment(AppModel.self) private var model
    @State private var dropTarget: Int64?
    private static let dragged = "comfy-output-org-queue:"

    var body: some View {
        let isStopping = model.job?.isStopping ?? true
        let filter = model.query.filter, shown = filter.isActive ? model.queue.filter { model.item($0).map(filter.matches) ?? false } : model.queue
        VStack(spacing: 0) {
            HStack {
                Text(model.queue.isEmpty ? "Nothing else is waiting" : "Up Next: \(model.queue.count.formatted())").font(.headline)
                if !model.queue.isEmpty {
                    Text(model.rented.timeLeft().map { "about \(RentedGPU.time($0))" } ?? "").foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    Spacer()
                    FilterButton(isCompact: true).controlSize(.small)
                    Button("Remove All") { model.removeFromQueue(model.queue) }
                        .controlSize(.small)
                        .help("Finish the current image, then stop. Nothing is deleted.")
                } else {
                    Spacer()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            let later = model.queueable(model.stillWaiting)
            if !later.isEmpty {
                HStack {
                    Text("\(AppModel.count(later.count, "image")) from an earlier queue").foregroundStyle(.secondary)
                    Spacer()
                    Button("Add") { model.continueQueue() }.help("Put them at the end of this queue")
                }
                .controlSize(.small)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }
            if shown.isEmpty, !model.queue.isEmpty {
                Text("None of them match the filter.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !model.queue.isEmpty {
                // Not a List: SwiftUI's own ends the app when a long one goes away after its order was changed (macOS 27).
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(shown.compactMap(model.item)) { item in
                            row(item, among: shown, isFirst: item.id == model.queue.first)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 5)
                                .background(dropTarget == item.id ? AnyShapeStyle(.selection) : AnyShapeStyle(.clear))
                                .draggable("\(Self.dragged)\(item.id)")
                                .dropDestination(for: String.self) { texts, _ in
                                    guard !filter.isActive, let text = texts.first, text.hasPrefix(Self.dragged), let id = Int64(text.dropFirst(Self.dragged.count)) else { return false }
                                    model.moveInQueue(id, to: item.id)
                                    return true
                                } isTargeted: { isOver in
                                    if isOver, !filter.isActive { dropTarget = item.id } else if dropTarget == item.id { dropTarget = nil }
                                }
                            Divider().padding(.leading, 14)
                        }
                    }
                }
            }
        }
        .disabled(isStopping)
    }

    private func row(_ item: ImageItem, among shown: [Int64], isFirst: Bool) -> some View {
        HStack(spacing: 8) {
            ThumbnailView(item: item, size: 42)
                .clipShape(.rect(cornerRadius: 4))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.filename).lineLimit(1).truncationMode(.middle)
                if item.review.decision == .reject {
                    Label("Rejected, so it comes last", systemImage: "xmark.circle.fill").labelStyle(.titleAndIcon).font(.caption).foregroundStyle(.red)
                } else if let subject = item.effectiveSubject {
                    Text(subject).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            DecisionMark(decision: item.review.decision)
            if model.rented.status != nil, model.rented.agreed.contains(item.id) {
                Image(systemName: "network").foregroundStyle(.orange)
                    .help(model.rented.sendsWholeImages ? "This image may be sent to the rented GPU" : "Close-ups of this image may be sent to the rented GPU")
                    .accessibilityLabel("May use the rented GPU")
            }
            Button("Analyze \(item.filename) Next", systemImage: "arrow.up.to.line") { model.analyzeNext(item.id) }
                .help("Analyze this one next")
                .disabled(isFirst)
            Button("Remove \(item.filename) from Queue", systemImage: "xmark") { model.removeFromQueue([item.id]) }
                .help("Take this out of the queue. The image isn’t deleted.")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .contentShape(.rect)
        .onTapGesture { model.openViewer(item.id, among: shown) }
        .help("Open \(item.filename) to rate, keep or reject it. The analysis continues.")
        .accessibilityAction(named: "Open") { model.openViewer(item.id, among: shown) }
        .contextMenu {
            Button("Open in Viewer") { model.openViewer(item.id, among: shown) }
            Button("Analyze Next") { model.analyzeNext(item.id) }.disabled(isFirst)
            Button("Remove from Queue") { model.removeFromQueue([item.id]) }
        }
    }
}

/// Every step for this image, with what the model said during each.
private struct LiveSteps: View {
    let live: LiveAnalysis

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(live.steps) { step($0).id($0.id) }
                    if let graded = live.graded {
                        VStack(alignment: .leading, spacing: 6) {
                            GradeBadge(letter: graded.letter, grade: graded.grade)
                            if let summary = live.summary { Text(summary) }
                            Text("Close-ups can cancel or confirm what the model reported from the whole image, so the final list may be shorter.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .id("grade")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            .onChange(of: live.current) { _, step in
                if let step { reader.scrollTo(step.id, anchor: .center) } else if live.graded != nil { reader.scrollTo("grade", anchor: .bottom) }
            }
        }
    }

    private func step(_ step: LiveAnalysis.Step) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Group {
                switch step.progress {
                case .waiting: Image(systemName: "circle").foregroundStyle(.tertiary).accessibilityLabel("Waiting")
                case .now: Image(systemName: "eye.fill").foregroundStyle(.tint).accessibilityLabel("Now")
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary).accessibilityLabel("Done")
                }
            }
            .frame(width: 18)
            VStack(alignment: .leading, spacing: 5) {
                Text(step.title)
                    .fontWeight(step.progress == .now ? .semibold : .regular)
                    .foregroundStyle(step.progress == .waiting ? .secondary : .primary)
                ForEach(Array(step.lines.enumerated()), id: \.offset) { line($1) }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func line(_ line: LiveAnalysis.Line) -> some View {
        switch line {
        case .note(let text):
            Text(text).font(.callout).foregroundStyle(.secondary)
        case .place(let text, let wasSent):
            Label(text, systemImage: wasSent ? "network" : "desktopcomputer")
                .font(.callout)
                .foregroundStyle(wasSent ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        case .issue(let issue):
            let isRuledOut = live.ruledOut.contains(issue.text)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(issue.categoryLabel) \(issue.severity)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(SeverityStyle.color(issue.severity), in: .rect(cornerRadius: 3))
                    .fixedSize()
                    .accessibilityLabel("\(issue.categoryLabel), \(SeverityStyle.label(issue.severity))")
                VStack(alignment: .leading, spacing: 1) {
                    Text(issue.text).strikethrough(isRuledOut)
                    if isRuledOut { Text("Ruled out by the close-up").foregroundStyle(.secondary) }
                }
                .font(.callout)
            }
            .opacity(isRuledOut ? 0.6 : 1)
        }
    }
}
