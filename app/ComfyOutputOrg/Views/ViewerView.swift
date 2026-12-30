import SwiftUI

/// One large image, with the source photo beside it when wanted.
struct ViewerView: View {
    @Environment(AppModel.self) private var model
    @State private var zoom = ZoomState()
    @State private var detail: ImageDetail?

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            topBar
            Divider()
            if let id = model.cursor, let item = model.item(id) {
                let detail = detail?.id == id ? detail : nil
                HStack(spacing: 1) {
                    ImagePane(id: item.id, path: item.path, status: item.status, version: item.modifiedAt, name: item.spokenDescription,
                              issues: model.showIssueBoxes ? detail?.issues ?? [] : [], zoom: $zoom)
                        .overlay(alignment: .top) {
                            if item.status == .cloudOnly {
                                HStack(spacing: 10) {
                                    Label("Small preview from iCloud", systemImage: "icloud")
                                    Button("Download Original") { model.requestDownload([item.id]) }.disabled(model.job != nil)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(.regularMaterial, in: .rect(cornerRadius: 8))
                                .padding(10)
                            }
                        }
                    if model.showSource { sourcePane(detail) }
                }
                .background(Color(nsColor: .underPageBackgroundColor))
                Divider()
                bottomBar(item)
            } else {
                ContentUnavailableView("This image is no longer in the library", systemImage: "photo",
                                       description: Text("Press Esc to go back to the grid."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(.background)
        .task(id: DetailKey(id: model.cursor, revision: model.revision)) {
            guard let id = model.cursor else { return }
            detail = await model.detail(id)
        }
        .task(id: model.cursor) {
            zoom = ZoomState()
            await preloadNeighbors()
        }
    }

    private var topBar: some View {
        @Bindable var model = model
        return HStack(spacing: 12) {
            Button(model.returnsToLive ? "Back to Live View" : "Back to Grid", systemImage: model.returnsToLive ? "eye" : "square.grid.2x2") { model.goBack() }
                .help(model.returnsToLive ? "Back to the live view (Esc)" : "Back to the grid (Esc)")
            Button("Previous Image", systemImage: "chevron.left") { model.step(-1) }
                .labelStyle(.iconOnly)
                .help("Previous image (A or Left Arrow)")
                .disabled(model.viewerPosition == 0)
            Button("Next Image", systemImage: "chevron.right") { model.step(1) }
                .labelStyle(.iconOnly)
                .help("Next image (F or Right Arrow)")
                .disabled(model.viewerPosition == model.viewerOrder.count - 1)
            if let position = model.viewerPosition {
                Text("\((position + 1).formatted()) of \(model.viewerOrder.count.formatted())")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            FilterButton()
            Spacer()
            Button("Fit") { zoom = ZoomState() }
                .disabled(zoom.isFit)
                .help("Fit the image to the window (or double-click it)")
            Toggle("Issue Boxes", systemImage: "viewfinder.rectangular", isOn: $model.showIssueBoxes)
                .toggleStyle(.button)
                .help("Show or hide boxes around issues")
            Toggle("Source Photo", systemImage: "person.2.crop.square.stack", isOn: $model.showSource)
                .toggleStyle(.button)
                .help("Show the face or reference photo beside this image")
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    private func bottomBar(_ item: ImageItem) -> some View {
        @Bindable var model = model
        return HStack(spacing: 14) {
            GradeBadge(item: item)
            Text(item.filename).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Spacer()
            RatingControl(rating: item.review.rating) { rating in
                model.review(ReviewChange(rating: rating), for: [item.id], named: "Rating")
            }
            DecisionButtons(decision: item.review.decision) { model.decide($0) }
            RecipeButton(imageID: item.id)
            Button("Prompt", systemImage: "text.below.photo") { model.prompts.open(item.id) }.buttonStyle(.bordered).help("Write a prompt from this image, to make it again or change a part of it (G)")
            Toggle("Go to next after deciding", isOn: $model.autoAdvance)
                .toggleStyle(.checkbox)
                .help("Move to the next image after Keep or Reject")
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    @ViewBuilder private func sourcePane(_ detail: ImageDetail?) -> some View {
        if let detail {
            if let source = detail.bestSource, let path = source.resolvedPath {
                ImagePane(path: path, status: .present, version: 0, name: "\(source.role.label), \(source.name)",
                          issues: [], zoom: .constant(ZoomState()))
                    .overlay(alignment: .bottomLeading) { PaneCaption(text: "\(source.role.label): \(source.name)") }
                    .contextMenu { if source.finderPath != nil { Button("Show in Finder") { source.showInFinder() } } }
            } else {
                ContentUnavailableView("No source photo to show", systemImage: "person.crop.square.badge.questionmark",
                                       description: Text(sourceProblem(detail)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            Color.clear
        }
    }

    private func sourceProblem(_ detail: ImageDetail) -> String {
        detail.sources.first?.problem ?? "This image’s workflow doesn’t name a source photo."
    }

    private func preloadNeighbors() async {
        guard let position = model.viewerPosition else { return }
        for offset in [1, -1] where model.viewerOrder.indices.contains(position + offset) {
            guard let item = model.item(model.viewerOrder[position + offset]) else { continue }
            _ = try? await ImageStore.shared.full(path: item.path, status: item.status, version: item.modifiedAt, saved: model.savedPreview(item.id))
            if Task.isCancelled { return }
        }
    }
}

struct DetailKey: Equatable {
    let id: Int64?
    let revision: Int
}

struct PaneCaption: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: .rect(cornerRadius: 6))
            .padding(8)
    }
}

/// Two to four images with shared zoom and pan. The outlined one gets the review keys.
struct CompareView: View {
    @Environment(AppModel.self) private var model
    let ids: [Int64]
    @State private var zoom = ZoomState()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button("Back to Grid", systemImage: "square.grid.2x2") { model.closeViewer() }
                    .help("Back to the grid (Esc)")
                Text("Comparing \(ids.count) images. Zoom and pan move together.").foregroundStyle(.secondary)
                Spacer()
                Button("Fit") { zoom = ZoomState() }.disabled(zoom.isFit)
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            Divider()
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(rows, id: \.self) { row in
                    GridRow { ForEach(row, id: \.self) { pane($0) } }
                }
            }
            .padding(6)
            .background(Color(nsColor: .underPageBackgroundColor))
        }
        .background(.background)
    }

    private var rows: [[Int64]] { ids.count == 4 ? [Array(ids[0..<2]), Array(ids[2...])] : [ids] }

    @ViewBuilder private func pane(_ id: Int64) -> some View {
        if let item = model.item(id) {
            VStack(spacing: 0) {
                ImagePane(id: item.id, path: item.path, status: item.status, version: item.modifiedAt, name: item.spokenDescription,
                          issues: [], zoom: $zoom, onClick: { model.cursor = id })
                HStack(spacing: 8) {
                    GradeBadge(item: item)
                    LikenessMark(item: item)
                    Text(item.filename).font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    RecipeMark(imageID: id)
                    DecisionButtons(decision: item.review.decision, showsTitles: false) { decision in
                        model.cursor = id
                        model.review(ReviewChange(decision: decision), for: [id], named: decision.label)
                    }
                }
                .controlSize(.small)
                .padding(6)
                .background(.background)
            }
            .overlay {
                Rectangle().strokeBorder(model.cursor == id ? Color.accentColor : .clear, lineWidth: 2)
            }
            .contextMenu { ImageMenu(ids: [id]) }
        }
    }
}

/// An image with zoom, pan and issue boxes. Boxes keep a constant line width at any zoom.
struct ImagePane: View {
    @Environment(AppModel.self) private var model
    /// Nil for a source photo.
    var id: Int64?
    let path: String
    let status: FileStatus
    let version: Double
    let name: String
    let issues: [Issue]
    @Binding var zoom: ZoomState
    var onClick: () -> Void = {}
    var focus: Focus?

    /// What the model is looking at, for the live view.
    struct Focus: Equatable {
        /// Everything outside this is dimmed.
        var area: NormalizedBox?
        var marks: [NormalizedBox] = []
    }

    @State private var image: DecodedImage?
    @State private var failure: LocalFile.Failure?

    private struct Request: Equatable { let path: String; let status: FileStatus; let version: Double }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                if let image {
                    let frame = zoom.frame(image: image.size, container: geometry.size)
                    Image(decorative: image.cgImage, scale: 1)
                        .resizable()
                        .interpolation(frame.width > image.size.width * 2 ? .none : .high)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                        .allowsHitTesting(false)  // `clipped` hides what sticks out but still takes clicks meant for the bars
                    if let focus { FocusOverlay(focus: focus, frame: frame) }
                    IssueBoxes(issues: issues, frame: frame, highlighted: model.highlightedIssue)
                    PointerCatcher(
                        onZoom: { factor, point in zoom.zoom(by: factor, at: point, image: image.size, container: geometry.size) },
                        onPan: { zoom.pan(by: $0, image: image.size, container: geometry.size) },
                        onClick: { click(at: $0, frame: frame) },
                        onDoubleClick: { point in
                            if zoom.isFit {
                                zoom.zoom(by: 3, at: point, image: image.size, container: geometry.size)
                            } else {
                                zoom = ZoomState()
                            }
                        })
                } else if let failure {
                    FileProblemView(failure: failure).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .clipped()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityAddTraits(.isImage)
        .accessibilityZoomAction { action in
            let factor: CGFloat = action.direction == .zoomIn ? 1.5 : 1 / 1.5
            zoom.scale = min(max(zoom.scale * factor, ZoomState.range.lowerBound), ZoomState.range.upperBound)
        }
        .task(id: Request(path: path, status: status, version: version)) {
            do {
                let loaded = try await ImageStore.shared.full(path: path, status: status, version: version, saved: id.map(model.savedPreview), seal: model.seal)
                try Task.checkCancellation()
                image = loaded
                failure = nil
            } catch let problem as LocalFile.Failure {
                image = nil
                failure = problem
            } catch {}
        }
    }

    /// Clicking a box marks that issue. The smallest box wins when several overlap.
    private func click(at point: CGPoint, frame: CGRect) {
        onClick()
        let hits = issues.compactMap { issue in issue.box?.rect(in: frame).map { (issue.id, $0) } }.filter { $0.1.contains(point) }
        model.highlightedIssue = hits.min { $0.1.width * $0.1.height < $1.1.width * $1.1.height }?.0
    }
}

private struct FocusOverlay: View {
    let focus: ImagePane.Focus
    let frame: CGRect

    var body: some View {
        Canvas { context, _ in
            if let area = focus.area?.rect(in: frame) {
                var shade = Path(frame)
                shade.addRect(area)
                context.fill(shade, with: .color(.black.opacity(0.6)), style: FillStyle(eoFill: true))
                context.stroke(Path(area), with: .color(.white), lineWidth: 2)
            } else {
                for mark in focus.marks.compactMap({ $0.rect(in: frame) }) {
                    let path = Path(roundedRect: mark, cornerRadius: 3)
                    context.stroke(path, with: .color(.black.opacity(0.5)), lineWidth: 3)
                    context.stroke(path, with: .color(.white), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct IssueBoxes: View {
    let issues: [Issue]
    let frame: CGRect
    let highlighted: Int64?

    var body: some View {
        ForEach(issues) { issue in
            if let rect = issue.box?.rect(in: frame) {
                let isHighlighted = issue.id == highlighted
                let isDimmed = highlighted != nil && !isHighlighted
                let color = SeverityStyle.color(issue.severity)
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(.black.opacity(0.5), lineWidth: isHighlighted ? 5 : 3.5)
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(color, lineWidth: isHighlighted ? 3 : 1.5)
                        .padding(1)
                    Text("\(issue.categoryLabel) \(issue.severity)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(color, in: .rect(cornerRadius: 3))
                        .fixedSize()
                        .offset(y: rect.minY > 18 ? -17 : 2)
                }
                .frame(width: rect.width, height: rect.height, alignment: .topLeading)
                .opacity(isDimmed ? 0.3 : 1)
                .offset(x: rect.minX, y: rect.minY)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

enum SeverityStyle {
    static func color(_ severity: Int) -> Color {
        switch severity {
        case ...2: Color(red: 0.98, green: 0.85, blue: 0.35)
        case 3: Color(red: 1.0, green: 0.65, blue: 0.25)
        default: Color(red: 1.0, green: 0.45, blue: 0.40)
        }
    }

    static func label(_ severity: Int) -> String {
        switch severity {
        case ...1: "Tiny"
        case 2: "Minor"
        case 3: "Noticeable"
        case 4: "Serious"
        default: "Severe"
        }
    }
}

/// Trackpad and mouse input SwiftUI doesn't offer on macOS: scroll to pan, pinch or Command-scroll to zoom, drag to pan.
private struct PointerCatcher: NSViewRepresentable {
    let onZoom: (CGFloat, CGPoint) -> Void
    let onPan: (CGSize) -> Void
    let onClick: (CGPoint) -> Void
    let onDoubleClick: (CGPoint) -> Void

    func makeNSView(context: Context) -> CatcherView { CatcherView() }
    func updateNSView(_ view: CatcherView, context: Context) { view.actions = self }

    final class CatcherView: NSView {
        var actions: PointerCatcher?
        private var dragged = false

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

        override func scrollWheel(with event: NSEvent) {
            if event.modifierFlags.contains(.command) || !event.hasPreciseScrollingDeltas {
                let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.01 : event.scrollingDeltaY * 0.1
                actions?.onZoom(exp(step), point(event))
            } else {
                actions?.onPan(CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
            }
        }

        override func magnify(with event: NSEvent) { actions?.onZoom(1 + event.magnification, point(event)) }
        override func smartMagnify(with event: NSEvent) { actions?.onDoubleClick(point(event)) }

        override func mouseDown(with event: NSEvent) {
            dragged = false
            window?.makeFirstResponder(nil)
        }

        override func mouseDragged(with event: NSEvent) {
            dragged = true
            actions?.onPan(CGSize(width: event.deltaX, height: event.deltaY))
        }

        override func mouseUp(with event: NSEvent) {
            if dragged { return }
            if event.clickCount == 2 {
                actions?.onDoubleClick(point(event))
            } else {
                actions?.onClick(point(event))
            }
        }
    }
}
