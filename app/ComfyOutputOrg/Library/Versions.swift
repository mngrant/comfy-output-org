import Foundation
import Observation

/// Images that show one picture in several versions, such as a small and a large one. The engine finds them (versions.py).
enum VersionSets {
    /// The largest comes first, then the better grade, then the newer image.
    static func isBetter(_ a: ImageItem, _ b: ImageItem) -> Bool {
        let x = (a.pixels ?? 0, a.grade ?? -1, a.createdAt), y = (b.pixels ?? 0, b.grade ?? -1, b.createdAt)
        return x == y ? a.id > b.id : x > y
    }

    /// Notes which images still wait for a decision about their set, and returns the sets, best image first.
    /// A set needs two images that still exist.
    static func assign(_ items: inout [ImageItem]) -> [Int64: [Int64]] {
        var members: [Int64: [Int]] = [:]
        for index in items.indices {
            guard let set = items[index].versionSet else { continue }
            if SmartList.all.contains(items[index]) { members[set, default: []].append(index) } else { items[index].versionSet = nil }
        }
        var sets: [Int64: [Int64]] = [:]
        for (set, indices) in members {
            guard indices.count > 1 else { items[indices[0]].versionSet = nil; continue }
            let isOpen = indices.contains { items[$0].review.decision == .none }
            for index in indices { items[index].versionSetIsOpen = isOpen }
            sets[set] = indices.sorted { isBetter(items[$0], items[$1]) }.map { items[$0].id }
        }
        return sets
    }

    /// Keep for the largest image and Reject for the others. Nil when a size isn't known, so the largest can't be named.
    /// Without `replacing`, images that were decided before stay as they are, and a rejected one is never the one to keep.
    static func keepLargest(_ set: [ImageItem], replacing: Bool = false) -> [Int64: Decision]? {
        let candidates = set.filter { replacing || $0.review.decision != .reject }
        guard candidates.allSatisfy({ $0.pixels != nil }) else { return nil }
        guard let best = candidates.min(by: isBetter) else { return [:] }
        var decisions: [Int64: Decision] = [:]
        for item in set where replacing || item.review.decision == .none { decisions[item.id] = item.id == best.id ? .keep : .reject }
        return decisions
    }
}

extension ImageItem {
    var pixels: Int? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        let (count, isTooMuch) = width.multipliedReportingOverflow(by: height)  // the file itself says how large it is
        return isTooMuch ? nil : count
    }
    var sizeText: String {
        guard pixels != nil, let width, let height else { return "Size not known" }
        return "\(width) × \(height)"
    }
}

/// Looks for versions with an engine of its own, so it can work beside an analysis. It reads images on this Mac and saved
/// previews only, and never downloads anything.
@MainActor @Observable
final class VersionFinder {
    struct Progress: Equatable { var done = 0; var total = 0 }
    private(set) var progress: Progress?
    /// Images that nothing could be compared with yet. Nil when versions were never looked for in this library.
    var notCompared: [Int64]?
    /// The sets that wait for an answer to the question whether all of them should be decided.
    var request: [Int64]?
    @ObservationIgnored private let engine = EngineClient()
    @ObservationIgnored private var task: Task<Void, Never>?

    var isRunning: Bool { progress != nil }

    /// `quietly` is for the look that happens when the list is opened: a problem there is no reason to interrupt anyone.
    func find(for model: AppModel, quietly: Bool = false) {
        guard task == nil, model.phase == .ready else { return }
        progress = Progress()
        task = Task {
            var isDone = false
            do {
                await model.finishWrites()
                for try await event in try await model.launch(["versions"], on: engine) {
                    switch event {
                    case .progress(let done, let total, _, _): progress = Progress(done: done, total: total ?? 0)
                    case .result: isDone = true
                    default: break
                    }
                }
            } catch {
                if !quietly { model.alert = AlertMessage(title: "Versions couldn’t be looked for", text: AppModel.plain(error)) }
            }
            if isDone, model.phase == .ready { await model.reload() }
            progress = nil
            task = nil
        }
    }

    /// What was compared so far is kept.
    func stop() async {
        let deadline = ContinuousClock.now + .seconds(5)
        while let task {
            if ContinuousClock.now > deadline { await engine.kill() } else { await engine.cancel() }  // more than once, because it may not have started yet
            if await Self.ends(task, within: .milliseconds(100)) { return }
        }
    }

    private static func ends(_ task: Task<Void, Never>, within time: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await task.value; return true }
            group.addTask { try? await Task.sleep(for: time); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

extension AppModel {
    var showsVersions: Bool { query.scope == .smart(.versions) || query.groups.contains(.versions) }

    /// The images of one set, the best first, whether or not they are in the list on screen.
    func versionSet(_ set: Int64) -> [ImageItem] { (arrangement.versionSets[set] ?? []).compactMap(item) }

    /// The sets that these images belong to, in their order.
    func versionSets(of ids: [Int64]) -> [Int64] {
        var seen: Set<Int64> = []
        return ids.compactMap { item($0)?.versionSet }.filter { arrangement.versionSets[$0] != nil && seen.insert($0).inserted }
    }

    /// Several sets are asked about first.
    func requestKeepLargest(_ sets: [Int64]) {
        guard !sets.isEmpty else { return }
        if sets.count == 1 { keepLargest(sets) } else { versions.request = sets }
    }

    /// One change for all sets, so one Undo takes it back. Sets with an unknown size are left out.
    func keepLargest(_ sets: [Int64], replacing: Bool = false) {
        decide(sets.compactMap { VersionSets.keepLargest(versionSet($0), replacing: replacing) }, named: "Keep Largest Version")
    }

    func rejectAllVersions(_ sets: [Int64]) {
        decide(sets.map { set in Dictionary(uniqueKeysWithValues: versionSet(set).filter { $0.review.decision == .none }.map { ($0.id, .reject) }) },
               named: "Reject All Versions")
    }

    private func decide(_ sets: [[Int64: Decision]], named name: String) {
        var updated: [Int64: Review] = [:]
        for (id, decision) in sets.joined() {
            guard var review = item(id)?.review, review.decision != decision else { continue }
            review.decision = decision
            updated[id] = review
        }
        setReviews(updated, named: name)
    }

    /// The largest four, because the compare view shows no more.
    func compareVersions(_ set: Int64) {
        selection = Set(versionSet(set).prefix(4).map(\.id))
        openCompare()
    }
}
