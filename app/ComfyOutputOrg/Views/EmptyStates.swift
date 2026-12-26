import SwiftUI

/// First run: choose both kinds of folder, then continue to the library.
struct WelcomeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Set up your library").font(.largeTitle.weight(.semibold))
                    Text("Everything stays on this Mac, and no file moves unless you ask.")
                        .foregroundStyle(.secondary)
                }
                step(1, "Choose your image folder", "The ComfyUI output folder you want to review. Subfolders are included.") {
                    folders(model.setupFolders) { path in model.setupFolders.removeAll { $0 == path } }
                    Button(model.setupFolders.isEmpty ? "Choose Image Folder…" : "Add Another…") { model.chooseSetupFolders() }
                        .disabled(model.job != nil)
                }
                step(2, "Choose your source photos (optional)",
                     "The face and reference photos your workflows used, usually ComfyUI’s input folder. Face swaps are graded for likeness against these.") {
                    folders(model.sourceDirs) { path in Task { await model.removeSourceDir(path) } }
                    Button(model.sourceDirs.isEmpty ? "Choose Source Photos…" : "Add Another…") { model.chooseSourceFolders() }
                        .disabled(model.job != nil)
                }
                HStack(spacing: 12) {
                    Button("Continue") { Task { await model.finishSetup() } }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.setupFolders.isEmpty || model.job != nil)
                    Text(model.setupFolders.isEmpty ? "Choose an image folder to continue." : "Next, you’ll see your images and can start the analysis.")
                        .foregroundStyle(.secondary)
                }
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Check this Mac").font(.headline)
                    Text("Makes sure the vision model and face models are ready to analyze.").foregroundStyle(.secondary)
                    if let health = model.health { HealthList(checks: health) }
                    HealthActions()
                }
            }
            .padding(36)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func folders(_ paths: [String], remove: @escaping (String) -> Void) -> some View {
        ForEach(paths, id: \.self) { path in
            HStack(spacing: 8) {
                Label(path, systemImage: ICloud.contains(path + "/") ? "icloud" : "folder")
                    .lineLimit(1).truncationMode(.middle).help(path)
                Button("Remove \((path as NSString).lastPathComponent)", systemImage: "xmark.circle.fill") { remove(path) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Don’t use this folder")
                    .disabled(model.job != nil)
            }
        }
    }

    private func step(_ number: Int, _ title: String, _ text: String, @ViewBuilder _ content: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text("\(number)").font(.title2.weight(.semibold)).foregroundStyle(.secondary).monospacedDigit().accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.title3.weight(.semibold))
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                content()
            }
        }
    }
}

/// The next step for this list, so it is never hidden in a menu.
struct LibraryBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.query.scope == .queue {
            EmptyView()
        } else if model.query.scope == .smart(.versions), model.viewer == .closed {
            VersionsBanner()
        } else if model.job == nil, model.viewer == .closed {
            if model.query.scope == .smart(.cloudOnly) || model.notAnalyzedCount == 0 { CloudBanner() } else { AnalyzeBanner() }
        }
    }
}

struct BannerBar<Words: View, Actions: View>: View {
    let words: Words
    let actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { words.fixedSize(); Spacer(minLength: 12); actions.fixedSize() }
                VStack(alignment: .leading, spacing: 10) { words; HStack(spacing: 12) { actions } }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
        }
        .background(.bar)
    }
}

/// Offers the originals of images that are only in iCloud.
private struct CloudBanner: View {
    @Environment(AppModel.self) private var model
    private static let trial = 10

    var body: some View {
        let ids = model.items.filter { $0.status == .cloudOnly }.map(\.id)
        let ungraded = model.cloudToAnalyze(ids)
        if !ids.isEmpty {
            BannerBar(words: VStack(alignment: .leading, spacing: 2) {
                Text("\(AppModel.count(ids.count, "image")) only in iCloud (\(model.downloadSize(ids).formatted(.byteCount(style: .file))))").font(.headline)
                Text(ungraded.isEmpty ? "All of these are graded. The originals are in iCloud."
                                      : "Analyze downloads a few at a time, grades them, then removes those copies.")
                    .foregroundStyle(.secondary)
            }, actions: Group {
                let selected = model.selection.count > 1 ? model.cloudOnly(model.orderedSelection) : []
                Menu("Download") {
                    Button("Download Selected and Keep…") { model.requestDownload(selected) }.disabled(selected.isEmpty)
                    Button("Download All and Keep…") { model.requestDownload(ids) }
                }
                let chosen = model.cloudToAnalyze(selected)
                let next = Array(model.cloudToAnalyze(model.arrangement.order).prefix(Self.trial))
                if !chosen.isEmpty {
                    Button("Analyze \(chosen.count.formatted()) Selected…") { model.requestCloudAnalysis(chosen) }
                } else if ungraded.count > Self.trial * 2, !next.isEmpty {
                    Button("Try \(next.count) First…") { model.requestCloudAnalysis(next) }
                }
                if !ungraded.isEmpty {
                    Button("Analyze All \(ungraded.count.formatted())…") { model.requestCloudAnalysis(ungraded) }
                        .buttonStyle(.borderedProminent)
                }
            })
        }
    }
}

private struct AnalyzeBanner: View {
    @Environment(AppModel.self) private var model
    @State private var isHidden = false

    private static let trial = 50

    var body: some View {
        let count = model.notAnalyzedCount
        if count > 0, !isHidden { BannerBar(words: text(count), actions: Group { buttons(count) }) }
    }

    private func text(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(AppModel.count(count, "image")) not analyzed yet").font(.headline)
            Text(model.quickAnalysis ? "Quick analysis is on. You can stop and continue later."
                                     : "All of them take \(AppModel.analysisTime(count, checksScene: model.checksScene)). You can stop and continue later.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func buttons(_ count: Int) -> some View {
        let selected = model.selection.count > 1
            ? model.orderedSelection.filter { model.item($0).map(SmartList.notAnalyzed.contains) ?? false } : []
        if !selected.isEmpty {
            Button("Analyze \(selected.count.formatted()) Selected") { model.analyze(selected) }.fixedSize()
        } else if count > Self.trial * 2 {
            let next = model.nextToAnalyze(Self.trial)
            if !next.isEmpty {
                Button("Try \(next.count) First") { model.analyze(next) }
                    .help("Analyze the first images in this list, to check the grades before running everything")
                    .fixedSize()
            }
        }
        Button(count == 1 ? "Analyze" : "Analyze All \(count.formatted())") { model.analyzeNew() }
            .buttonStyle(.borderedProminent)
            .fixedSize()
        Button("Hide", systemImage: "xmark") { isHidden = true }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Hide until the next launch. Analyze stays in the toolbar.")
    }
}

struct EngineMissingView: View {
    @Environment(AppModel.self) private var model
    let message: String

    var body: some View {
        ContentUnavailableView {
            Label("The analysis engine isn’t ready", systemImage: "wrench.and.screwdriver")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") { Task { await model.start() } }.buttonStyle(.borderedProminent)
            Button("Choose Engine Folder…") {
                if let url = model.chooseFolders(prompt: "Choose", message: "Choose the project’s “engine” folder.", multiple: false).first {
                    model.engineDirectory = url
                    Task { await model.start() }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Nothing in this list, with what that means.
struct EmptyListView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if !model.query.search.isEmpty {
                ContentUnavailableView.search(text: model.query.search)
            } else if model.query.filter.isActive {
                ContentUnavailableView {
                    Label("Nothing Matches the Filter", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("Showing only: \(model.query.filter.summary())")
                } actions: {
                    Button("Clear Filter") { model.query.filter = ImageFilter() }
                }
            } else if model.query.scope == .queue {
                ContentUnavailableView("The Queue Is Empty", systemImage: "list.bullet", description: Text("Choose Analyze to grade images. They are listed here in the order they are done, and you can open, rate, keep or reject them meanwhile."))
            } else {
                ContentUnavailableView(title, systemImage: symbol, description: Text(text))
            }
        }
        // It doesn't fill the space by itself, and the bars above and below would close in on it.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var list: SmartList? { if case .smart(let list) = model.query.scope { list } else { nil } }
    private var symbol: String { list?.symbol ?? "folder" }
    private var title: String { list == nil || list == .all ? "No Images Here" : "Nothing in \(list!.label)" }

    private var text: String {
        switch list {
        case nil, .all: "Choose Refresh to look for new images."
        case .versions: "Copies in other sizes, upscaled or refined results, and the same run made on another computer appear here, until you decide which to keep."
        case .notReviewed: "Every image has been marked Keep or Reject."
        case .keep, .reject: "Select an image and press D to keep it or X to reject it."
        case .recentlyAnalyzed, .passed, .needsLook, .failed, .likenessFailed, .likenessNotGraded: "Images appear here after they are analyzed."
        case .notAnalyzed:
            switch model.cloudToAnalyze(model.items.map(\.id)).count {
            case 0: "Every image has been analyzed."
            case let count: "Every image on this Mac has been analyzed. \(count.formatted()) more \(count == 1 ? "is" : "are") only in iCloud."
            }
        case .cloudOnly: "Images that haven’t been downloaded from iCloud appear here."
        case .missing: "Images whose files were moved or deleted outside Comfy Output Org appear here."
        }
    }
}


// TODO: Add prview for swiftui views
