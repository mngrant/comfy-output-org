import SwiftUI

/// What can be done with a set of versions, shown at its heading.
struct VersionActions: View {
    @Environment(AppModel.self) private var model
    let node: GroupNode

    var body: some View {
        if let set = node.items.first.flatMap(model.item)?.versionSet, let members = Optional(model.versionSet(set)), members.count > 1 {
            if members.count > node.count {
                // Deciding about images that aren't on screen would be a surprise.
                Text("\((members.count - node.count).formatted()) more not in this list").font(.callout).foregroundStyle(.secondary)
            } else {
                let choice = VersionSets.keepLargest(members)
                Button("Compare") { model.compareVersions(set) }
                    .help(members.count > 4 ? "Compare the four largest" : "Compare these images")
                Button { model.keepLargest([set]) } label: {
                    ViewThatFits(in: .horizontal) { Text("Keep Largest, Reject the Others").fixedSize(); Text("Keep Largest").fixedSize() }
                }
                .accessibilityLabel("Keep Largest, Reject the Others")
                .disabled(choice?.isEmpty != false)
                .help(choice == nil ? "The size of an image that is only in iCloud isn’t known yet. Analyze or download it first."
                                    : "Images you already marked stay as they are")
                Menu("More", systemImage: "ellipsis.circle") {
                    Button("Reject All") { model.rejectAllVersions([set]) }.disabled(!members.contains { $0.review.decision == .none })
                    Button("Keep Largest and Replace Earlier Decisions") { model.keepLargest([set], replacing: true) }
                        .disabled(VersionSets.keepLargest(members, replacing: true) == nil)
                }
                .labelStyle(.iconOnly)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
    }
}

/// The size of an image under its thumbnail, where versions are compared.
struct VersionSize: View {
    @Environment(AppModel.self) private var model
    let item: ImageItem

    var body: some View {
        let others = item.versionSet.map(model.versionSet) ?? []
        let sizes = others.map(\.pixels)
        let isLargest = sizes.count > 1 && !sizes.contains(nil) && sizes.count { $0! >= item.pixels ?? 0 } == 1
        HStack(spacing: 4) {
            Text(item.sizeText).monospacedDigit()
            if isLargest { Text("Largest").fontWeight(.semibold) }
        }
        .font(.caption)
        .foregroundStyle(isLargest ? .primary : .secondary)
        .lineLimit(1)
    }
}

/// Above the list of versions: what was found, what couldn't be compared, and one action for all sets.
struct VersionsBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        BannerBar(words: words, actions: actions)
            .task {
                // Images may have been analyzed or added since. The first time is up to the person, because it reads every image.
                if model.versions.notCompared != nil { model.versions.find(for: model, quietly: true) }
            }
    }

    /// Sets in this list, in the order shown, that still wait for a decision.
    private var open: [Int64] { model.versionSets(of: model.arrangement.order).filter { set in model.versionSet(set).contains { $0.review.decision == .none } } }

    private var words: some View {
        let sets = open.count, away = model.versions.notCompared.map { model.cloudOnly($0).count } ?? 0
        return VStack(alignment: .leading, spacing: 2) {
            if let progress = model.versions.progress {
                Text("Looking for versions…").font(.headline)
                Text(progress.total > 0 ? "\(progress.done.formatted()) of \(progress.total.formatted()) images compared. Nothing is downloaded." : "Nothing is downloaded.")
                    .foregroundStyle(.secondary).monospacedDigit()
            } else if model.versions.notCompared == nil {
                Text("Find versions of the same picture").font(.headline)
                Text("Compares what images show, on this Mac. No image is decided, moved or downloaded.").foregroundStyle(.secondary)
            } else {
                Text(sets == 0 ? "No versions to decide" : "\(AppModel.count(sets, "picture")) in several versions").font(.headline)
                Text(away == 0 ? "Suggestions only. Look before you decide." : "\(AppModel.count(away, "image")) in iCloud couldn’t be compared, because there is no saved preview yet.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if model.versions.isRunning {
            ProgressView().controlSize(.small)
            Button("Stop") { Task { await model.versions.stop() } }
        } else if model.versions.notCompared == nil {
            Button("Find Versions") { model.versions.find(for: model) }.buttonStyle(.borderedProminent)
        } else {
            let away = model.cloudOnly(model.versions.notCompared ?? [])
            Menu("Options") {
                Toggle("Show Decided Sets", isOn: Binding(get: { model.query.showsDecidedVersions }, set: { model.query.showsDecidedVersions = $0 }))
                Button("Look Again") { model.versions.find(for: model) }
                if !away.isEmpty {
                    Divider()
                    Button("Analyze Images That Couldn’t Be Compared…") { model.requestCloudAnalysis(away) }
                        .disabled(model.job != nil || model.cloudToAnalyze(away).isEmpty)
                    Button("Download Images That Couldn’t Be Compared…") { model.requestDownload(away) }.disabled(model.job != nil)
                }
            }
            let all = open, chosen = model.selection.count > 1 ? model.versionSets(of: model.orderedSelection).filter(all.contains) : []
            if chosen.count > 1 {
                Button("Keep Largest in \(chosen.count.formatted()) Selected Sets…") { model.requestKeepLargest(chosen) }.buttonStyle(.borderedProminent)
            } else if all.count > 1 {
                Button("Keep Largest in All \(all.count.formatted()) Sets…") { model.requestKeepLargest(all) }
            }
        }
    }
}

/// Asks before many sets are decided at once.
struct VersionsQuestion: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.confirmationDialog("Keep only the largest image in \(AppModel.count(model.versions.request?.count ?? 0, "set"))?",
                                   isPresented: Binding(get: { model.versions.request != nil }, set: { if !$0 { model.versions.request = nil } }),
                                   titleVisibility: .visible, presenting: model.versions.request) { sets in
            Button("Keep Largest, Reject the Others") { model.keepLargest(sets) }
            if sets.contains(where: { model.versionSet($0).contains { $0.review.decision != .none } }) {
                Button("Also Replace Earlier Decisions") { model.keepLargest(sets, replacing: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { sets in
            Text(Self.message(sets.map(model.versionSet)))
        }
    }

    nonisolated static func message(_ sets: [[ImageItem]]) -> String {
        let choices = sets.map { VersionSets.keepLargest($0) }
        let decisions = choices.compactMap(\.self).flatMap(\.values), unknown = choices.count { $0 == nil }
        var parts = ["This marks \(AppModel.count(decisions.count { $0 == .keep }, "image")) Keep and \(decisions.count { $0 == .reject }.formatted()) Reject.",
                     "Images you already marked stay as they are."]
        if unknown > 0 { parts.append("\(AppModel.count(unknown, "set")) \(unknown == 1 ? "is" : "are") left out, because the size of an image in iCloud isn’t known.") }
        return (parts + ["No file is moved or deleted, and one Undo takes everything back."]).joined(separator: " ")
    }
}
