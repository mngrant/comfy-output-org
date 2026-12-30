import SwiftUI

struct GridView: View {
    @Environment(AppModel.self) private var model
    private static let gap: CGFloat = 12
    private static let margin: CGFloat = 16

    var body: some View {
        VStack(spacing: 0) {
            if model.query.scope == .queue { QueueHeader() }
            ArrangeBar()
            Divider()
            if model.arrangement.count == 0 {
                EmptyListView()
            } else {
                grid
            }
        }
    }

    private var grid: some View {
        GeometryReader { geometry in
            let size = model.thumbnailSize
            let columns = max(1, Int((geometry.size.width - 2 * Self.margin + Self.gap) / (size + Self.gap)))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.layout.rows) { row in
                            switch row {
                            case .header(let node, let isCollapsed):
                                GroupHeader(node: node, isCollapsed: isCollapsed)
                            case .cells(_, let ids):
                                HStack(alignment: .top, spacing: Self.gap) {
                                    ForEach(ids, id: \.self) { id in
                                        if let item = model.item(id) {
                                            ImageCell(item: item, size: size, isSelected: model.selection.contains(id),
                                                      isCursor: model.cursor == id)
                                        }
                                    }
                                }
                                .padding(.bottom, Self.gap)
                            }
                        }
                    }
                    .padding(Self.margin)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        // Clicking the space between images clears the selection.
                        Color.clear.contentShape(.rect).onTapGesture {
                            NSApp.keyWindow?.makeFirstResponder(nil)
                            model.selection = []
                        }
                    }
                }
                .onChange(of: columns, initial: true) { model.columns = columns }
                .onChange(of: model.cursor) { _, id in
                    if let id, let row = model.layout.rowID(of: id) { proxy.scrollTo(row) }
                }
            }
        }
    }
}

/// Group, sort and thumbnail size.
private struct ArrangeBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // One line when there is room, two when the window is narrow.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                grouping
                Spacer(minLength: 16)
                sorting
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) { grouping }
                HStack(spacing: 10) { sorting }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
    }

    @ViewBuilder private var grouping: some View {
        FilterButton()
        if model.query.scope == .queue { Text("In the order they are analyzed").foregroundStyle(.secondary).fixedSize() } else { levels }
    }

    @ViewBuilder private var levels: some View {
        Text("Group by").foregroundStyle(.secondary).fixedSize()
        ForEach(0..<min(model.query.groups.count + 1, 3), id: \.self) { level in
            if level > 0 { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true) }
            levelPicker(level)
        }
    }

    @ViewBuilder private var sorting: some View {
        @Bindable var model = model
        if model.query.scope != .queue {
            Picker("Sort", selection: $model.query.sort) {
                ForEach(SortOrder.allCases) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Sort order")
        }
        Slider(value: $model.thumbnailSize, in: 100...420) {
            Text("Thumbnail size")
        } minimumValueLabel: {
            Image(systemName: "photo").imageScale(.small).accessibilityHidden(true)
        } maximumValueLabel: {
            Image(systemName: "photo").imageScale(.large).accessibilityHidden(true)
        }
        .labelsHidden()
        .frame(width: 130)
        .help("Thumbnail size")
    }

    private func levelPicker(_ level: Int) -> some View {
        let groups = model.query.groups
        let current = level < groups.count ? groups[level] : nil
        return Picker("Group level \(level + 1)", selection: Binding(
            get: { current },
            set: { choice in
                var groups = Array(model.query.groups.prefix(level))
                if let choice {
                    groups.append(choice)
                    groups += model.query.groups.dropFirst(level + 1).filter { $0 != choice }
                }
                model.query.groups = groups
            })) {
            Text(level == 0 ? "Nothing" : "Then by…").tag(GroupKey?.none)
            Divider()
            ForEach(GroupKey.choices.filter { key in !groups.prefix(level).contains(key) }) { key in
                Label(key.label, systemImage: key.symbol).tag(GroupKey?.some(key))
            }
        }
        .labelsHidden()
        .frame(minWidth: 76, idealWidth: 128, maxWidth: 128)
        .accessibilityLabel("Group level \(level + 1)")
    }
}

private struct GroupHeader: View {
    @Environment(AppModel.self) private var model
    let node: GroupNode
    let isCollapsed: Bool

    var body: some View {
        HStack(spacing: 8) {
            Button {
                model.toggleCollapsed(node.id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(node.title)
                        .font(node.depth == 0 ? .title3.weight(.semibold) : node.depth == 1 ? .headline : .subheadline.weight(.medium))
                        .lineLimit(1)
                    Text(node.count.formatted())
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(node.key.label): \(node.title), \(AppModel.count(node.count, "image"))")
            .accessibilityValue(isCollapsed ? "Collapsed" : "Expanded")
            .help(node.key == .folder ? node.id.components(separatedBy: "folder=").last ?? node.title : node.title)
            if node.key == .source, let first = node.allItems.first { GroupSources(imageID: first) }
            Spacer()
            if node.key == .versions, node.children.isEmpty { VersionActions(node: node).controlSize(.small) }
            Button("Select Group") { model.toggleGroupSelection(node) }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .accessibilityLabel("Select all in \(node.title)")
        }
        .padding(.leading, CGFloat(node.depth) * 16)
        .padding(.top, node.depth == 0 ? 10 : 4)
        .padding(.bottom, 8)
    }
}

/// The source photos a group was made from. Every image in the group has the same ones, so any of them will do.
private struct GroupSources: View {
    @Environment(AppModel.self) private var model
    let imageID: Int64
    @State private var sources: [ImageSource] = []

    var body: some View {
        HStack(spacing: 4) {
            ForEach(sources.prefix(4)) { source in
                if let path = source.resolvedPath {
                    Button { source.showInFinder() } label: { SourceThumbnail(path: path, size: 40) }
                        .buttonStyle(.plain)
                        .help(source.finderPath == nil ? source.problem : "Show “\(source.name)” in Finder")
                        .accessibilityLabel(source.finderPath == nil ? "Source image \(source.name)" : "Show source image \(source.name) in Finder")
                }
            }
        }
        .frame(height: 40)
        .task(id: DetailKey(id: imageID, revision: model.revision)) {
            var seen: Set<String> = []
            sources = (await model.detail(imageID)?.sources ?? []).filter { $0.resolvedPath != nil && seen.insert($0.filename).inserted }
        }
    }
}

extension ImageSource {
    @MainActor func showInFinder() {
        if let finderPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: finderPath)]) }
    }
}

/// A source photo on this Mac.
struct SourceThumbnail: View {
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    let path: String
    let size: Double
    @State private var image: DecodedImage?

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary.opacity(0.5))
            if let image {
                Image(decorative: image.cgImage, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: "photo").foregroundStyle(.tertiary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: 5))
        .task(id: path) {
            image = nil
            image = try? await ImageStore.shared.thumbnail(path: path, status: .present, version: 0, pixels: ImageStore.bucket(size * displayScale), seal: model.seal)
        }
    }
}

struct ImageCell: View {
    @Environment(AppModel.self) private var model
    let item: ImageItem
    let size: Double
    let isSelected: Bool
    let isCursor: Bool

    var body: some View {
        VStack(spacing: 4) {
            ThumbnailView(item: item, size: size)
                .overlay(alignment: .topLeading) { GradeBadge(item: item, showsNumber: size >= 130).padding(6) }
                .overlay(alignment: .topTrailing) { DecisionMark(decision: item.review.decision).padding(5) }
                .overlay(alignment: .bottomLeading) { marks.padding(6) }
                .overlay(alignment: .bottomTrailing) { HStack(spacing: 4) { RecipeMark(imageID: item.id); rating }.padding(6) }
                .clipShape(.rect(cornerRadius: 6))
                .padding(3)
                .overlay {
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: isCursor ? 3 : 2)
                }
            Text(item.filename)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(isSelected ? .primary : .secondary)
            if model.showsVersions { VersionSize(item: item) }
        }
        .frame(width: size)
        .contentShape(.rect)
        .onTapGesture {
            let event = NSApp.currentEvent
            // Take the keyboard back from the sidebar or a text field.
            NSApp.keyWindow?.makeFirstResponder(nil)
            if event?.clickCount == 2 {
                model.openViewer(item.id)
            } else {
                let flags = event?.modifierFlags ?? []
                model.click(item.id, command: flags.contains(.command), shift: flags.contains(.shift))
            }
        }
        .contextMenu { ImageMenu(ids: model.targets(for: item.id)) }
        .help(item.filename)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.showsVersions ? "\(item.spokenDescription), \(item.sizeText)" : item.spokenDescription)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.click(item.id, command: false, shift: false) }
        .accessibilityAction(named: "Open") { model.openViewer(item.id) }
        .accessibilityAction(named: "Keep") { model.review(ReviewChange(decision: .keep), for: [item.id], named: "Keep") }
        .accessibilityAction(named: "Reject") { model.review(ReviewChange(decision: .reject), for: [item.id], named: "Reject") }
    }

    @ViewBuilder private var marks: some View {
        let hasLikeness = item.isGraded && item.likeness != nil && (item.likeness != .notGraded || item.hasLikenessTransfer)
        if hasLikeness || item.issueCount > 0 || item.isProvisional {
            HStack(spacing: 5) {
                if item.isProvisional { Image(systemName: "hourglass").help("Provisional grade. A check on this Mac is still missing.") }
                LikenessMark(item: item)
                if item.issueCount > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "exclamationmark.triangle")
                        Text(item.issueCount.formatted()).monospacedDigit()
                    }
                }
            }
            .font(.caption)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.regularMaterial, in: .rect(cornerRadius: 5))
        }
    }

    @ViewBuilder private var rating: some View {
        if item.review.rating > 0 {
            HStack(spacing: 2) {
                Image(systemName: "star.fill").foregroundStyle(.yellow)
                Text(item.review.rating.formatted()).monospacedDigit()
            }
            .font(.caption)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.regularMaterial, in: .rect(cornerRadius: 5))
        }
    }
}

struct ThumbnailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    let item: ImageItem
    let size: Double
    @State private var image: DecodedImage?
    @State private var failure: LocalFile.Failure?

    private struct Request: Equatable { let path: String; let version: Double; let status: FileStatus; let pixels: Int }

    var body: some View {
        let request = Request(path: item.path, version: item.modifiedAt, status: item.status,
                              pixels: ImageStore.bucket(size * displayScale))
        ZStack {
            Rectangle().fill(.quaternary.opacity(0.5))
            if let image {
                Image(decorative: image.cgImage, scale: 1).resizable().scaledToFit()
                if image.isPreview {
                    Image(systemName: "icloud")
                        .font(.caption)
                        .padding(4)
                        .background(.regularMaterial, in: .rect(cornerRadius: 5))
                        .padding(5)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .accessibilityHidden(true)
                }
            } else if let failure {
                FileProblemView(failure: failure, isCompact: size < 150)
            }
        }
        .frame(width: size - 6, height: size - 6)
        .task(id: request) {
            // SwiftUI cancels this when the cell scrolls away.
            if let hit = ImageStore.shared.cachedThumbnail(path: request.path, version: request.version, pixels: request.pixels) {
                image = hit
                return
            }
            do {
                let loaded = try await ImageStore.shared.thumbnail(path: request.path, status: request.status,
                                                                  version: request.version, pixels: request.pixels,
                                                                  saved: model.savedPreview(item.id))
                image = loaded
                failure = nil
            } catch let problem as LocalFile.Failure {
                image = nil
                failure = problem
            } catch {}
        }
    }
}

struct FileProblemView: View {
    let failure: LocalFile.Failure
    var isCompact = false

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(isCompact ? .title2 : .largeTitle).foregroundStyle(.secondary)
            if !isCompact { Text(text).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center) }
        }
        .padding(8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    private var symbol: String {
        switch failure {
        case .cloudOnly: "icloud"
        case .missing: "questionmark.folder"
        case .unreadable: "photo.badge.exclamationmark"
        }
    }

    private var text: String {
        switch failure {
        case .cloudOnly: "In iCloud only"
        case .missing: "File not found"
        case .unreadable: "Can’t be opened"
        }
    }
}

struct ImageMenu: View {
    @Environment(AppModel.self) private var model
    let ids: [Int64]

    var body: some View {
        Button("Open in Viewer") { ids.first.map { model.openViewer($0) } }
        Button("Open in Default App") { model.openInDefaultApp(ids) }
        Button("Reveal in Finder") { model.revealInFinder(ids) }
        Button(ids.count == 1 ? "Copy Path" : "Copy Paths") {
            model.copy(ids.compactMap { model.item($0)?.path }.joined(separator: "\n"))
        }
        Divider()
        Button("Keep") { model.review(ReviewChange(decision: .keep), for: ids, named: "Keep") }
        Button("Reject") { model.review(ReviewChange(decision: .reject), for: ids, named: "Reject") }
        Button("Clear Decision") { model.review(ReviewChange(decision: Decision.none), for: ids, named: "Clear Decision") }
        Button("Set Subject…") { model.sheet = .subject(ids) }
        Divider()
        RecipeCommands(model: model, ids: ids)
        PromptCommand(model: model, ids: ids)
        Divider()
        if !model.cloudOnly(ids).isEmpty {
            Button("Analyze from iCloud, Then Remove Copy") { model.requestCloudAnalysis(ids) }
                .disabled(model.job != nil || model.cloudToAnalyze(ids).isEmpty)
            Button("Download from iCloud and Keep") { model.requestDownload(ids) }.disabled(model.job != nil)
        }
        let waiting = model.inQueue(ids)
        if !waiting.isEmpty {
            if model.queueIsOpen { Button("Analyze Next") { model.analyzeNext(waiting) } }
            Button("Remove from Queue") { model.removeFromQueue(waiting) }
        }
        if model.queueIsOpen {
            Button("Add to Analysis Queue") { model.addToQueue(ids) }.disabled(model.queueable(ids).isEmpty)
        } else {
            Button("Analyze") { model.analyze(ids) }.disabled(model.job != nil)
        }
        Button("Analyze Again") { model.analyze(ids, again: true) }.disabled(model.job != nil)
        Button("Organize…") { model.sheet = .organize(ids) }.disabled(model.job != nil)
    }
}
