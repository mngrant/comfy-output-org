import AppKit
import Observation
import SwiftUI

/// A change to apply to one or more reviews. `nil` leaves a value alone.
struct ReviewChange: Sendable {
    var decision: Decision?
    var rating: Int?
    var subjectOverride: String??
    var notes: String??

    func apply(to review: Review) -> Review {
        func clean(_ text: String?) -> String? {
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return text
        }
        var r = review
        if let decision { r.decision = decision }
        if let rating { r.rating = min(max(rating, 0), 5) }
        if let subjectOverride { r.subjectOverride = clean(subjectOverride)?.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let notes { r.notes = clean(notes) }
        return r
    }
}

struct Notice: Identifiable, Sendable {
    let id = UUID()
    var text: String
    var details: [String] = []
    var undoBatch: Int64?
    var isProblem = false
}

struct AlertMessage: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let text: String
    /// Adds a button that opens the health check, for problems with the setup of this Mac.
    var offersHealthCheck = false
}

struct Job: Sendable {
    let title: String
    /// Can be followed in the live view.
    var isAnalysis = false
    /// Downloads images from iCloud as it goes, so they can be queued too.
    var usesCloud = false
    /// What a longer job is doing right now.
    var step: String?
    var done = 0
    var total: Int?
    var isStopping = false
}

enum JobOutcome: Sendable {
    case finished(JSONValue, warnings: [String])
    case cancelled(done: Int?)
    case failed(String)
}

struct HealthCheck: Identifiable, Sendable, Equatable {
    let name: String
    let ok: Bool
    let detail: String
    let fix: String?
    var id: String { name }
}

@MainActor @Observable
final class AppModel {
    enum Phase: Equatable {
        case starting, ready
        case needsEngine(String)
        case failed(String)
        /// The library's folder can't be reached.
        case away(LibraryProblem)
        /// The library is being moved, so nothing can be changed.
        case moving
    }

    // MARK: Library

    var phase = Phase.starting
    private(set) var items: [ImageItem] = []
    private(set) var roots: [LibraryRoot] = []
    private(set) var settings: [String: String] = [:]
    private(set) var latestBatch: FileBatch?
    /// Goes up whenever stored details may have changed, so open panels reload.
    private(set) var revision = 0
    @ObservationIgnored private var indexOf: [Int64: Int] = [:]
    /// The files that show each image beside its inputs.
    @ObservationIgnored private var sheetsOf: [Int64: [Int64]] = [:]

    // MARK: What is on screen

    var query = ViewQuery() {
        didSet {
            guard query != oldValue else { return }
            let keys = query.scope.arrangementKeys
            defaults.set(query.groups.map(\.rawValue), forKey: keys.groups)
            defaults.set(query.sort.rawValue, forKey: keys.sort)
            rearrange()
        }
    }

    private static func savedArrangement(_ scope: Scope, _ defaults: UserDefaults) -> (groups: [GroupKey], sort: SortOrder) {
        let keys = scope.arrangementKeys
        return ((defaults.stringArray(forKey: keys.groups) ?? []).compactMap(GroupKey.init),
                SortOrder(rawValue: defaults.string(forKey: keys.sort) ?? "") ?? .newest)
    }

    /// Shows another list, with the grouping and sorting last used there.
    func show(_ scope: Scope) {
        log.count("list.\(scope.logName)")
        var next = query
        next.scope = scope
        if scope.arrangementKeys != query.scope.arrangementKeys { (next.groups, next.sort) = Self.savedArrangement(scope, defaults) }
        query = next
    }
    private(set) var arrangement = Arrangement()
    private(set) var layout = GridLayout()
    var columns = 4 { didSet { if columns != oldValue { rebuildLayout() } } }
    private(set) var collapsed: Set<String> = []
    var thumbnailSize: Double { didSet { defaults.set(thumbnailSize, forKey: "thumbnailSize") } }
    var selection: Set<Int64> = []
    /// The image the arrow keys move from, and the one the inspector shows.
    var cursor: Int64?
    @ObservationIgnored private var anchor: Int64?
    @ObservationIgnored private var arrangedQuery: ViewQuery?

    // MARK: Viewer

    enum ViewerMode: Equatable {
        case closed, single, compare([Int64]), live

        /// One or a few large images, which the arrow keys go through.
        var showsPicked: Bool { self != .closed && self != .live }
        var logName: String { switch self { case .closed: "grid"; case .single: "viewer"; case .compare: "compare"; case .live: "live" } }
    }
    private(set) var viewer = ViewerMode.closed
    /// Fixed when the viewer opens, so an image leaving a list (such as Not Reviewed) doesn't upset the order.
    private(set) var viewerOrder: [Int64] = []
    /// What the viewer was opened with when that isn't the list behind it, such as the queue of the live view.
    @ObservationIgnored private var viewerSource: [Int64]?
    /// The viewer was opened from the live view, so closing it leads back there.
    private(set) var returnsToLive = false
    var showIssueBoxes: Bool { didSet { defaults.set(showIssueBoxes, forKey: "showIssueBoxes") } }
    var showSource: Bool { didSet { defaults.set(showSource, forKey: "showSource") } }
    var autoAdvance: Bool { didSet { defaults.set(autoAdvance, forKey: "autoAdvance") } }
    var showInspector = true
    var highlightedIssue: Int64?

    // MARK: Engine

    var job: Job? {
        didSet {
            guard (job == nil) != (awake == nil) else { return }
            if let awake { ProcessInfo.processInfo.endActivity(awake) }
            awake = job.map { ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: $0.title.isEmpty ? "Working" : $0.title) }
        }
    }
    /// The analysis running now, or the last one.
    private(set) var live: LiveAnalysis?
    var notice: Notice?
    var alert: AlertMessage?
    private(set) var health: [HealthCheck]?
    var quickAnalysis: Bool { didSet { defaults.set(quickAnalysis, forKey: "quickAnalysis") } }
    var engineDirectory: URL {
        didSet { defaults.set(engineDirectory.path, forKey: EngineLocation.defaultsKey) }
    }

    // MARK: Sheets

    enum Sheet: Identifiable {
        case organize([Int64]), subject([Int64]), prompt(Int64), health, shortcuts
        var id: String {
            switch self {
            case .organize: "organize"
            case .subject: "subject"
            case .prompt: "prompt"
            case .health: "health"
            case .shortcuts: "shortcuts"
            }
        }
    }
    var sheet: Sheet?
    var isConfirmingTrash = false
    var isConfirmingFileUndo = false
    var rootToRemove: LibraryRoot?

    /// Changes when the library is moved or another is opened.
    var location: LibraryLocation
    let store: LibraryStore
    @ObservationIgnored let previews = PreviewStore()
    /// Opens the library when the app encrypted it. Nil for a plain one.
    var seal: LibrarySeal?
    /// The key of the encrypted copy that is being made.
    @ObservationIgnored var newKey: LibraryKey?
    let libraryKeys: @Sendable (_ id: String) -> any KeyStore
    /// Asks for Touch ID or the Mac's password before the recovery key is shown.
    @ObservationIgnored var confirmOwner: () async -> Bool = AppModel.askOwner
    /// Only the drive or disk image is encrypted, so anything can read the library while that is open.
    var isOnEncryptedDrive = false
    /// Then no sidecars are saved, because they are plain text.
    var isLibraryEncrypted: Bool { seal != nil || isOnEncryptedDrive }
    /// Keeps everything else from saving to the library while it is copied and replaced.
    @ObservationIgnored var libraryHold: SQLiteConnection?
    /// What the last move of the library did.
    var librarySummary: LibrarySummary?
    @ObservationIgnored var libraryWatch: Task<Void, Never>?
    @ObservationIgnored let undoManager = UndoManager()
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let engine = EngineClient()
    @ObservationIgnored let log: ActivityLog
    /// Keeps macOS from slowing the app down or going to sleep while it works out of sight.
    @ObservationIgnored private var awake: (any NSObjectProtocol)?
    let rented: RentedGPU
    let recipes = RecipeBook()
    let versions = VersionFinder()
    let prompts = PromptMaker()
    @ObservationIgnored var database: LibraryDatabase?
    @ObservationIgnored private var arrangeTask: Task<Void, Never>?
    @ObservationIgnored private var writeTask: Task<Void, Never>?
    /// Reviews changed while a reload was running. They win over what the reload read.
    @ObservationIgnored private var freshReviews: [Int64: Review] = [:]
    @ObservationIgnored private var freshSettings: [String: String] = [:]

    init(location: LibraryLocation = LibraryLocation(), defaults: UserDefaults = .standard, keys: any KeyStore = KeychainKeyStore(),
         podKeys: any KeyStore = KeychainKeyStore(service: "pod", account: "Rented pod key", label: "Rented pod key"),
         libraryKeys: @escaping @Sendable (String) -> any KeyStore = { KeychainKeyStore.library($0) }) {
        rented = RentedGPU(keys: keys, podKeys: podKeys)
        self.libraryKeys = libraryKeys
        self.location = location
        log = ActivityLog(home: location.home, isOn: defaults.object(forKey: "keepsActivityLog") as? Bool ?? true)
        store = LibraryStore(home: location.home)
        self.defaults = defaults
        defaults.register(defaults: ["thumbnailSize": 180.0, "showIssueBoxes": true, "autoAdvance": true,
                                     "groups": [GroupKey.subject.rawValue], "sort": SortOrder.newest.rawValue,
                                     "analyzedGroups": [GroupKey.batch.rawValue], "analyzedSort": SortOrder.analyzed.rawValue,
                                     "versionGroups": [GroupKey.versions.rawValue], "versionSort": SortOrder.newest.rawValue])
        thumbnailSize = defaults.double(forKey: "thumbnailSize")
        showIssueBoxes = defaults.bool(forKey: "showIssueBoxes")
        showSource = defaults.bool(forKey: "showSource")
        autoAdvance = defaults.bool(forKey: "autoAdvance")
        needsRegrade = defaults.bool(forKey: "needsRegrade")
        quickAnalysis = defaults.bool(forKey: "quickAnalysis")
        engineDirectory = EngineLocation.directory(defaults)
        let saved = Self.savedArrangement(.smart(.all), defaults)
        query = ViewQuery(groups: saved.groups, sort: saved.sort)
        rented.model = self
        recipes.app = self
        prompts.app = self
    }

    // MARK: Starting and loading

    func start() async {
        phase = .starting
        Task { await rented.pickUp() }  // doesn't need the library, and costs money
        guard findLibraryFile() else { return }
        if !FileManager.default.fileExists(atPath: location.database.path) {
            guard await createLibrary() else { return }
        }
        do {
            do {
                database = try LibraryDatabase(path: location.database.path, key: seal?.database)
            } catch LibraryDatabase.OpenFailure.notInitialized {
                guard await createLibrary() else { return }
                database = try LibraryDatabase(path: location.database.path, key: seal?.database)
            }
            await CloudPreviews.shared.whenPaused { [weak self] in
                self?.notice = Notice(text: "iCloud previews are paused until you reopen the app, because macOS was downloading full images to make them.",
                                      isProblem: true)
            }
            // `IMAGEORG_DB` can name one of several libraries in a folder, and those would mix up their previews.
            if !location.isFixed { await previews.open(location.library, seal: seal) }
            await reload()
            readQueue()
            log.note("launch", ["images": .count(items.count), "waiting": .count(stillWaiting.count), "encrypted": .flag(isLibraryEncrypted), "rented_gpu": .flag(rented.isOn)])
            rented.forgetIdle()
            recipes.removeDraggedFiles()
            if isLibraryEncrypted {
                setSetting("sidecar_location", "off")  // in the library, so the engine follows it in Terminal too
                await finishWrites()
            }
            phase = .ready  // only now: until the settings are read, the defaults would apply, and those save sidecars
            if needsRegrade { scheduleBackgroundWork() }  // levels changed just before the last quit
            if !borrowed.isEmpty { Task { await returnLeftovers() } }  // the app quit during an iCloud analysis
        } catch {
            phase = .failed(Self.plain(error))
        }
    }

    private func createLibrary() async -> Bool {
        guard !store.isMoved else {
            phase = .failed("The library file at \(location.library.path) can’t be used. Restore it from a backup, or open another library in Settings > Library.")
            return false
        }
        switch await run("Setting up the library", ["init"]) {
        case .finished: return true
        case .cancelled: phase = .needsEngine("Setup was stopped. Try again when you’re ready.")
        case .failed(let message): phase = .needsEngine(message)
        }
        return false
    }

    func reload() async {
        guard let database else { return }
        await finishWrites()
        freshReviews = [:]
        freshSettings = [:]
        do {
            let snapshot = try await database.snapshot()
            // First, so that images on screen right after this can be saved.
            await previews.update(Dictionary(uniqueKeysWithValues: snapshot.items.map { ($0.id, $0.modifiedAt) }),
                                  isOn: (snapshot.settings["app_keep_previews"] ?? Self.settingDefaults["app_keep_previews"]) == "1")
            await recipes.load()
            items = snapshot.items
            indexOf = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
            sheetsOf = Dictionary(grouping: items.filter { $0.shows != nil }, by: { $0.shows! }).mapValues { $0.map(\.id) }
            for (id, review) in freshReviews { indexOf[id].map { items[$0].review = review } }
            roots = snapshot.roots
            settings = snapshot.settings.merging(freshSettings) { $1 }
            latestBatch = snapshot.latestBatch
            storedSourceDirs = snapshot.sourceDirs
            versions.notCompared = snapshot.notCompared
            revision += 1
            if case .root(let id) = query.scope, !roots.contains(where: { $0.id == id }) { show(.smart(.all)) }
            rearrange()
            await arrangeTask?.value
            await previews.sweep()
        } catch {
            show("The library couldn’t be read", error)
        }
    }

    /// Updates just these rows while an analysis is running.
    private func refresh(_ ids: [Int64]) async {
        guard let database else { return }
        let sheets = await database.sheets(of: ids)  // these have the grade of their picture
        guard let updated = try? await database.items(ids: ids + sheets.filter { !ids.contains($0) }) else { return }
        for var item in updated {
            guard let index = indexOf[item.id] else { continue }
            item.review = items[index].review
            if let shows = item.shows, sheetsOf[shows]?.contains(item.id) != true { sheetsOf[shows, default: []].append(item.id) }
            items[index] = item
        }
        revision += 1
        rearrange()
    }

    @ObservationIgnored private var justGraded: [Int64] = []
    @ObservationIgnored private var gradedTask: Task<Void, Never>?
    @ObservationIgnored private var lastGraded = ContinuousClock.now

    /// Loads new grades at most every two seconds, and the last ones also when nothing follows them for hours.
    private func showGraded(_ id: Int64) {
        justGraded.append(id)
        guard gradedTask == nil else { return }
        gradedTask = Task {
            try? await Task.sleep(until: lastGraded + .seconds(2), clock: .continuous)
            guard !Task.isCancelled else { return }
            let ids = justGraded
            (justGraded, gradedTask, lastGraded) = ([], nil, .now)
            await refresh(ids)
        }
    }

    func item(_ id: Int64) -> ImageItem? { indexOf[id].map { items[$0] } }

    /// A file that shows this image beside its inputs.
    func sheet(of id: Int64) -> ImageItem? { sheetsOf[id]?.lazy.compactMap(item).first { $0.shows == id && SmartList.all.contains($0) } }

    func detail(_ id: Int64) async -> ImageDetail? { try? await database?.detail(id: id) }

    func savedPreview(_ id: Int64) -> SavedPreview { SavedPreview(store: previews, id: id) }

    private func makePreview(_ id: Int64) async {
        guard let item = item(id), item.status == .present else { return }
        await previews.make(id, path: item.path, status: item.status, version: item.modifiedAt)
    }

    // MARK: Arranging

    func rearrange() {
        arrangeTask?.cancel()
        let items = items, query = query, line = query.scope == .queue ? queueLine : QueueLine()
        arrangeTask = Task { [weak self] in
            let result = await Self.arrange(items, query, line)
            guard !Task.isCancelled else { return }
            self?.show(result, for: query)
        }
    }

    /// Waits until the grid shows the latest filters and data.
    func settle() async { await arrangeTask?.value }

    @concurrent
    private static func arrange(_ items: [ImageItem], _ query: ViewQuery, _ line: QueueLine) async -> Arrangement {
        Arrangement.make(items: items, query: query, line: line)
    }

    private func show(_ result: Arrangement, for query: ViewQuery) {
        let oldOrder = layout.order
        let sameQuery = arrangedQuery == query, arrangedBefore = arrangedQuery
        arrangement = result
        arrangedQuery = query
        rebuildLayout()
        if viewer == .single, let old = arrangedBefore, old.scope == query.scope, old.filter != query.filter || old.search != query.search { reorderViewer() }

        let visible = Set(result.order)
        let hadSelection = !selection.isEmpty
        selection.formIntersection(visible)
        if let current = cursor, !visible.contains(current), viewer == .closed {
            // The image just left this list (for example K in Not Reviewed): move on to the next one.
            cursor = nil
            if sameQuery, let position = oldOrder.firstIndex(of: current) {
                cursor = oldOrder[position...].first(where: visible.contains) ?? oldOrder[..<position].last(where: visible.contains)
            }
            if hadSelection, selection.isEmpty, let cursor { selection = [cursor] }
            anchor = cursor
        }
    }

    private func rebuildLayout() {
        layout = GridLayout(arrangement, columns: columns, collapsed: collapsed)
    }

    func toggleCollapsed(_ group: String) {
        if collapsed.remove(group) == nil { collapsed.insert(group) }
        rebuildLayout()
    }

    func setAllCollapsed(_ value: Bool) {
        collapsed = value ? Set(arrangement.groups.map(\.id)) : []
        rebuildLayout()
    }

    // MARK: Selecting

    func click(_ id: Int64, command: Bool, shift: Bool) {
        if shift, let anchor {
            let range = layout.range(from: anchor, to: id)
            selection = command ? selection.union(range) : Set(range)
        } else if command {
            if selection.remove(id) == nil { selection.insert(id) }
            anchor = id
        } else {
            selection = [id]
            anchor = id
        }
        cursor = id
    }

    func selectAll() {
        selection = Set(arrangement.order)
        if cursor == nil { cursor = layout.order.first }
    }

    func toggleGroupSelection(_ group: GroupNode) {
        let ids = group.allItems
        if selection.isSuperset(of: ids) {
            selection.subtract(ids)
        } else {
            selection.formUnion(ids)
            cursor = ids.first
            anchor = cursor
        }
    }

    /// Right-clicking outside the selection acts on that one image, as in Finder.
    func targets(for id: Int64) -> [Int64] { selection.contains(id) ? orderedSelection : [id] }

    var orderedSelection: [Int64] { arrangement.order.filter(selection.contains) }

    /// What a review key applies to right now.
    var reviewTargets: [Int64] {
        switch viewer {
        case .closed: orderedSelection
        case .live: []  // the image on screen changes by itself, so review keys must not act on it
        case .single, .compare: cursor.map { [$0] } ?? []
        }
    }

    // MARK: Viewer

    /// `order` is what the arrow keys go through, when that isn't the list on screen. The image is always part of it, or
    /// they would do nothing.
    func openViewer(_ id: Int64? = nil, among order: [Int64]? = nil) {
        guard let id = id ?? cursor ?? layout.order.first else { return }
        let lists = [order, layout.order, arrangement.order, queueLine.parts.flatMap(\.items)].compactMap(\.self)
        viewerOrder = lists.first { $0.contains(id) } ?? [id]
        viewerSource = order == nil ? nil : viewerOrder
        returnsToLive = viewer == .live
        cursor = id
        if !selection.contains(id) { selection = [id] }
        highlightedIssue = nil
        viewer = .single
        log.count("open.\(returnsToLive ? "live" : query.scope.logName)")
        NSApp?.keyWindow?.makeFirstResponder(nil)  // take the keyboard back from a list, a button or the search field
    }

    /// The filter or the search changed while an image is open.
    private func reorderViewer() {
        let search = SearchText(query.search)
        let order = viewerSource.map { $0.filter { item($0).map { query.filter.matches($0) && search.matches($0) } ?? false } } ?? layout.order
        guard let first = order.first else { return closeViewer() }
        let old = viewerOrder
        viewerOrder = order
        guard let cursor, !order.contains(cursor) else { return }
        let known = Set(order), place = old.firstIndex(of: cursor) ?? 0
        self.cursor = old[place...].first(where: known.contains) ?? first
        highlightedIssue = nil
    }

    var canCompare: Bool { (2...4).contains(selection.count) }

    func openCompare() {
        guard canCompare else { return }
        let ids = orderedSelection
        cursor = ids.first
        viewer = .compare(ids)
    }

    func openLive() {
        guard live != nil else { return }
        highlightedIssue = nil
        viewer = .live
    }

    /// Back to where the viewer was opened from.
    func goBack() {
        let toLive = viewer == .single && returnsToLive && live != nil
        closeViewer()
        if toLive { openLive() }
    }

    func closeViewer() {
        guard viewer != .closed else { return }
        if viewer == .single, let cursor {
            selection = [cursor]
            anchor = cursor
        }
        viewer = .closed
        highlightedIssue = nil
        rearrange()
    }

    var viewerPosition: Int? { cursor.flatMap { viewerOrder.firstIndex(of: $0) } }

    func step(_ offset: Int) {
        let order: [Int64] = if case .compare(let ids) = viewer { ids } else { viewerOrder }
        guard !order.isEmpty else { return }
        guard let cursor, let position = order.firstIndex(of: cursor) else {
            self.cursor = order[0]
            return
        }
        let next = min(max(position + offset, 0), order.count - 1)
        guard next != position else { return }
        self.cursor = order[next]
        highlightedIssue = nil
    }

    // MARK: Keyboard

    /// Returns false when the key should go on to whatever has focus.
    func handle(_ command: KeyCommand) -> Bool {
        let isUsed = perform(command)
        log.count("key.\(command.name).\(viewer.logName)\(isUsed ? "" : ".ignored")")
        return isUsed
    }

    private func perform(_ command: KeyCommand) -> Bool {
        // With no images, Return belongs to the Continue button on the first-run screen.
        guard phase == .ready, !items.isEmpty else { return false }
        let isViewing = viewer != .closed
        if viewer == .live, command != .closeViewer { return false }
        switch command {
        case .move(let direction, let extend):
            if isViewing {
                step(direction == .left || direction == .up ? -1 : 1)
            } else {
                guard let next = layout.move(from: cursor, direction) else { return false }
                if extend, let anchor {
                    selection = Set(layout.range(from: anchor, to: next))
                } else {
                    selection = [next]
                    anchor = next
                }
                cursor = next
            }
        case .toggleViewer:
            if isViewing { goBack() } else { openViewer() }
        case .closeViewer:
            guard isViewing else { return false }
            goBack()
        case .decide(let decision):
            guard !reviewTargets.isEmpty else { return false }
            decide(decision)
        case .rate(let rating):
            guard !reviewTargets.isEmpty else { return false }
            review(ReviewChange(rating: rating), for: reviewTargets, named: "Rating")
        case .selectAll:
            guard !isViewing else { return false }
            selectAll()
        case .compare:
            guard canCompare, !isViewing else { return false }
            openCompare()
        case .saveRecipe(let rejects):
            guard !reviewTargets.isEmpty else { return false }
            recipes.save(reviewTargets)
            if rejects { decide(.reject) }
        case .writePrompt:
            guard reviewTargets.count == 1 else { return false }
            prompts.open(reviewTargets[0])
        }
        return true
    }

    // MARK: Reviewing

    func decide(_ decision: Decision) {
        let name = switch decision {
        case .keep: "Keep"
        case .reject: "Reject"
        case .none: "Clear Decision"
        }
        review(ReviewChange(decision: decision), for: reviewTargets, named: name)
        if viewer == .single, autoAdvance, decision != .none { step(1) }
    }

    func review(_ change: ReviewChange, for ids: [Int64], named name: String) {
        var updated: [Int64: Review] = [:]
        for id in ids {
            guard let old = item(id)?.review else { continue }
            let new = change.apply(to: old)
            if new != old { updated[id] = new }
        }
        if let decision = change.decision, decision != .none {
            // Whether the grades agree with the person is worth knowing.
            for id in updated.keys { log.count("\(decision.rawValue).\(item(id)?.verdict?.rawValue ?? "ungraded")") }
        }
        setReviews(updated, named: name)
    }

    func setReviews(_ updated: [Int64: Review], named name: String) {
        // Undo can name images whose folder has since been removed.
        let updated = updated.filter { indexOf[$0.key] != nil }
        guard !updated.isEmpty, let database else { return }
        let previous = put(updated)
        requeue(updated.keys.filter { (previous[$0]?.decision == .reject) != (updated[$0]?.decision == .reject) })
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.setReviews(previous, named: name) }
        }
        undoManager.setActionName(name)
        updateUndoTitles()

        // One write after another, so the last change always wins.
        let earlier = writeTask
        writeTask = Task {
            await earlier?.value
            do {
                try await database.write(updated)
                staleSidecars.formUnion(updated.keys)
                scheduleBackgroundWork()
            } catch {
                put(previous)
                show("That change wasn’t saved", error)
            }
        }
    }

    private(set) var undoTitle: String?
    private(set) var redoTitle: String?

    func undoReview() {
        guard undoManager.canUndo else { return }
        undoManager.undo()
        updateUndoTitles()
    }

    func redoReview() {
        guard undoManager.canRedo else { return }
        undoManager.redo()
        updateUndoTitles()
    }

    private func updateUndoTitles() {
        undoTitle = undoManager.canUndo ? undoManager.undoMenuItemTitle : nil
        redoTitle = undoManager.canRedo ? undoManager.redoMenuItemTitle : nil
    }

    @discardableResult
    private func put(_ reviews: [Int64: Review]) -> [Int64: Review] {
        var previous: [Int64: Review] = [:]
        for (id, review) in reviews {
            guard let index = indexOf[id] else { continue }
            previous[id] = items[index].review
            items[index].review = review
            freshReviews[id] = review
        }
        rearrange()
        return previous
    }

    /// Waits for every queued write, including ones added while waiting.
    func finishWrites() async {
        while let task = writeTask {
            await task.value
            if writeTask == task { writeTask = nil }
        }
    }

    // MARK: Engine jobs

    /// `offset` is set for one part of a longer job: that job's progress continues from there and it stays open afterwards.
    func run(_ title: String, _ arguments: [String], partFrom offset: Int? = nil) async -> JobOutcome {
        let isPart = offset != nil
        guard isPart == (job != nil) else { return .failed(Self.plain(EngineFailure.busy)) }
        if !isPart {
            let isAnalysis = arguments.first == "analyze"
            job = Job(title: title, isAnalysis: isAnalysis)
            if isAnalysis { live = LiveAnalysis() }
        }
        jobReachedAnImage = false
        doneBeforeSwitch = 0
        var isFinished = false
        let showsParts = phase == .moving || arguments.first == "trash-sidecars"
        defer {
            gradedTask?.cancel()  // everything is loaded again after a run
            (gradedTask, justGraded) = (nil, [])
            if !isPart {
                job = nil
                if queueIsOpen {  // together with the job, so a new analysis can start right away
                    unfinishedQueue = queue
                    closeQueue(isFinished: isFinished)
                }
                scheduleBackgroundWork()
            }
        }
        await finishWrites()
        while let task = backgroundTask { await task.value }
        if job?.isStopping == true, arguments.first != "index" || !isPart { return .cancelled(done: 0) }

        var arguments = arguments
        var warnings: [String] = []
        var earlier = 0, hasSwitched = false  // `earlier`: done before the analysis moved to a rented GPU
        while true {  // more than once only when it moves
            var result: JSONValue?
            var cancelled: Int??
            do {
                if isSwitching {
                    isSwitching = false
                    hasSwitched = true
                    arguments = Self.withoutGPU(arguments) + rented.analyzeArguments
                    if let cut = opened {  // the engine was stuck. Whether this image may go to a rented GPU stays as it was
                        opened = nil
                        queue = [cut] + queue.filter { $0 != cut }
                        keepQueue()
                    }
                    if let queueFile { try Self.write(queue, to: queueFile) }  // without the finished ones, or some would be graded again
                    await finishWrites()
                }
                let events = try await startEngine(arguments)
                lastSign = .now
                for try await event in events {
                    lastSign = .now
                    switch event {
                    case .start(_, let total):
                        if !isPart || showsParts { job?.total = total.map { earlier + $0 } }
                    case .progress(let done, let total, _, let id):
                        jobReachedAnImage = true
                        if let offset {
                            if arguments.first == "analyze" { job?.done = offset + earlier + done } else if showsParts { job?.done = done }
                        } else {
                            job?.done = earlier + done
                            if let total { job?.total = earlier + total }
                        }
                        if let id, arguments.first == "analyze" {
                            restarts = 0
                            opened = nil
                            showGraded(id)
                            runDone = [id] + runDone.filter { $0 != id }
                            if query.scope == .queue { rearrange() }
                            if job?.usesCloud == true { cloudRun.graded.append(id) } else { Task(priority: .utility) { await makePreview(id) } }
                        }
                    case .warning(let message, let path):
                        if warnings.count < 200 {
                            warnings.append(path.map { "\(($0 as NSString).lastPathComponent): \(message)" } ?? message)
                        }
                    case .live(let moment):
                        live?.apply(moment)
                        rented.note(moment)
                        if moment["kind"]?.string == "open", let id = moment["image_id"]?.int { open(Int64(id)) }
                        if moment["kind"]?.string == "putback", let id = moment["image_id"]?.int { putBack(Int64(id)) }
                    case .trouble(let what, let place):
                        log.note("engine_trouble", ["what": .reason(what), "where": .reason(place)])
                    case .result(let value):
                        result = value
                    case .cancelled(let done):
                        cancelled = .some(done)
                    case .remote, .error, .unrecognized:
                        break
                    }
                }
            } catch {
                return .failed(Self.plain(error))
            }
            if let done = cancelled {
                earlier += done ?? 0
                if job?.isStopping == false, isSwitching || hasSwitched {  // a late request to stop can reach the new engine
                    isSwitching = true
                    continue
                }
                return .cancelled(done: done == nil && earlier == 0 ? nil : earlier)
            }
            guard let result else { return .failed(Self.plain(EngineFailure.stoppedUnexpectedly())) }
            doneBeforeSwitch = earlier
            isFinished = true
            return .finished(result, warnings: warnings)
        }
    }

    /// The engine learns only at its start that there is a rented GPU, so the analysis starts again after the current image.
    @ObservationIgnored private var isSwitching = false
    /// What the last engine run doesn't count, because it was done before the switch.
    @ObservationIgnored private var doneBeforeSwitch = 0

    /// Goes on with the rest of the queue on the GPU that was just rented.
    func switchToRentedGPU() {
        guard queueIsOpen, job?.isStopping == false, !isSwitching else { return }
        isSwitching = true
        Task {
            while isSwitching, queueIsOpen, job?.isStopping == false {  // more than once, because the engine may not have started yet
                await engine.cancel()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    /// When the engine last said anything, and how often it was started again since it last finished an image.
    @ObservationIgnored private var lastSign = ContinuousClock.now
    @ObservationIgnored private var restarts = 0
    /// How long the engine may be silent while it has work. A model on this Mac may take 5 minutes for one answer. With a rented GPU
    /// it must go sooner, because that deletes itself after 5 minutes without work. Shorter in tests.
    @ObservationIgnored var patience = (withGPU: Duration.seconds(180), alone: Duration.seconds(420))

    /// For a stuck engine to stop when it is asked to.
    @ObservationIgnored var stopLimit = Duration.seconds(10)

    /// Called every few seconds during a run. An engine that has images and says nothing is stuck, so a new one takes over the queue.
    func reviveIfStuck() {
        guard queueIsOpen, let job, job.isAnalysis, !job.isStopping, !isSwitching, !rented.isHolding,
              opened != nil || (job.usesCloud ? readyAhead > 0 : !queue.isEmpty) else { return lastSign = .now }
        let silent = lastSign.duration(to: .now)
        guard silent > (rented.readyCount > 0 ? patience.withGPU : patience.alone) else { return }
        lastSign = .now
        restarts += 1
        let givesUp = restarts > 3, times = restarts
        if givesUp { stopJob() } else { isSwitching = true }
        Task {
            let doing = await engine.cancelWithReport()
            log.note("engine_stuck", ["silent": .seconds(Double(silent.components.seconds)), "time": .count(times), "gave_up": .flag(givesUp), "here_ahead": .count(readyAhead),
                                      "image_open": .flag(opened != nil), "doing": .reason(doing)])
            let limit = ContinuousClock.now + stopLimit
            while givesUp ? self.job != nil && queueIsOpen : isSwitching, ContinuousClock.now < limit { try? await Task.sleep(for: .milliseconds(100)) }
            if givesUp ? queueIsOpen : isSwitching { await engine.kill() }
        }
        if givesUp {
            restarts = 0
            alert = AlertMessage(title: "The analysis is stuck", text: "The engine stopped answering several times, so the analysis was stopped. Finished grades are saved, and the other images stay in the queue. Quit and open the app again, then continue the queue.")
        } else {
            notice = Notice(text: "The analysis stood still, so the app started it again at \(Date.now.formatted(date: .omitted, time: .shortened)). It goes on with the rest of the queue.")
        }
    }

    private static func withoutGPU(_ arguments: [String]) -> [String] {
        guard let index = arguments.firstIndex(of: "--remote") else { return arguments }
        return Array(arguments[..<index] + arguments[(index + 2)...])
    }

    @ObservationIgnored private var jobReachedAnImage = false

    private func startEngine(_ arguments: [String]) async throws -> AsyncThrowingStream<EngineEvent, any Error> {
        try await launch(arguments, on: engine, keys: arguments.contains("--remote") ? rented.analyzeKeys : [:])
    }

    /// Keys go to the engine as one line on its standard input, never as arguments or variables, which other programs can see.
    func launch(_ arguments: [String], on engine: EngineClient, keys: [String: String] = [:]) async throws -> AsyncThrowingStream<EngineEvent, any Error> {
        // The engine keeps models and source copies in its home folder, so it must use the same one as the app.
        var environment = ProcessInfo.processInfo.environment
        environment["IMAGEORG_HOME"] = location.home.path
        var keys = keys
        keys["library_key"] = seal?.key.hex
        keys["new_library_key"] = newKey?.hex
        let input = keys.isEmpty ? nil : try JSONEncoder().encode(keys) + Data("\n".utf8)
        return try await engine.run(["--db", location.database.path] + arguments,
                                    executable: EngineLocation.executable(in: engineDirectory), environment: environment, input: input)
    }

    // MARK: Quiet work after edits

    /// How long to wait after the last edit.
    @ObservationIgnored var backgroundDelay = Duration.seconds(2)
    /// Images whose sidecar no longer matches their review or grade.
    @ObservationIgnored private var staleSidecars: Set<Int64> = []
    /// Remembered across launches, so grades always end up matching the levels in Settings.
    @ObservationIgnored private var needsRegrade: Bool { didSet { defaults.set(needsRegrade, forKey: "needsRegrade") } }
    @ObservationIgnored private var backgroundTimer: Task<Void, Never>?
    @ObservationIgnored var backgroundTask: Task<Void, Never>?

    static let levelKeys: Set<String> = ["pass_at", "fail_below", "likeness_pass_cosine", "likeness_fail_cosine"]

    /// Each "fail below" has to be lower than its "pass at".
    var levelsAreValid: Bool {
        func value(_ key: String) -> Double { Double(setting(key)) ?? 0 }
        return value("fail_below") < value("pass_at") && value("likeness_fail_cosine") < value("likeness_pass_cosine")
    }

    private var hasBackgroundWork: Bool { (needsRegrade && levelsAreValid) || !staleSidecars.isEmpty }

    private func scheduleBackgroundWork() {
        backgroundTimer?.cancel()
        guard phase == .ready, hasBackgroundWork else { return }
        backgroundTimer = Task { [weak self, backgroundDelay] in
            try? await Task.sleep(for: backgroundDelay)
            if !Task.isCancelled { self?.startBackgroundWork() }
        }
    }

    /// Runs without a progress bar. Waits its turn: a running job schedules this again when it ends.
    private func startBackgroundWork() {
        guard job == nil, backgroundTask == nil, hasBackgroundWork else { return }
        backgroundTask = Task {
            await finishWrites()
            let regraded = needsRegrade && levelsAreValid ? await regrade() : true
            let succeeded = await refreshStaleSidecars() && regraded
            backgroundTask = nil
            if succeeded { scheduleBackgroundWork() }  // edits made meanwhile
        }
    }

    /// Returns false when it failed. It stays queued and is tried again after the next job, edit or launch.
    private func regrade() async -> Bool {
        needsRegrade = false
        let before = items
        do {
            try await runQuietly(["regrade"])
            await reload()
            for old in before {
                guard let new = item(old.id) else { continue }
                if (old.grade, old.letter, old.verdict) != (new.grade, new.letter, new.verdict) || old.likeness != new.likeness {
                    staleSidecars.insert(old.id)
                }
            }
            return true
        } catch {
            needsRegrade = true
            show("The new levels weren’t applied to earlier grades", error)
            return false
        }
    }

    /// Returns false when the engine couldn't do it. The images stay on the list for the next edit, and nothing is shown:
    /// the review itself is already saved.
    private func refreshStaleSidecars() async -> Bool {
        let ids = staleSidecars.filter { item($0)?.status == .present }.sorted()
        staleSidecars = []
        guard !ids.isEmpty, setting("sidecar_location") != "off" else { return true }
        do {
            let file = try writeIDs(ids)
            defer { try? FileManager.default.removeItem(at: file) }
            try await runQuietly(["sidecars", "--ids-file", file.path])
            return true
        } catch {
            staleSidecars.formUnion(ids)
            return false
        }
    }

    private func runQuietly(_ arguments: [String]) async throws {
        for try await _ in try await startEngine(arguments) {}
    }

    /// Waiting for the person to say what happens to the rented GPU when the analysis stops.
    var isAskingAboutPod = false

    /// For the Stop button. Asks first when a rented GPU is in use.
    func requestStop() {
        guard let job, !job.isStopping else { return }
        if job.isAnalysis, rented.isUsedByRun { isAskingAboutPod = true } else { stopJob() }
    }

    func stopJob(keepingPod: Bool? = nil) {
        guard job != nil else {
            if keepingPod == false { rented.stop() }  // the run ended by itself while the question was open
            return
        }
        job?.isStopping = true
        rented.runWasStopped(keepingPod: keepingPod)
        Task { await engine.cancel() }
    }

    struct QuitWarning {
        var title: String
        var text: String
        /// Quitting leaves a rented GPU on, so deleting it is offered too.
        var leavesPodOn = false
    }

    /// What to ask before quitting while something runs or a rented GPU would stay on. Nil when there is nothing to ask.
    var quitWarning: QuitWarning? {
        var warning = jobWarning
        if rented.wouldOutliveApp {
            let text = "The rented GPU is still on and costs \(RentedGPU.money(rented.status?.price ?? 0)) an hour. If you leave it on, it waits up to \(Self.count(rented.waitMinutes, "minute")) for the next run, then deletes itself."
            if warning == nil { warning = QuitWarning(title: "Leave the rented GPU on?", text: text) } else { warning?.text += "\n\n\(text)" }
            warning?.leavesPodOn = true
        }
        return warning
    }

    private var jobWarning: QuitWarning? {
        guard let job, !job.isStopping else { return nil }
        if phase == .moving { return QuitWarning(title: "Quit before this finishes?", text: "“\(job.title)” is still running. If you quit now, your library stays as it was.") }
        let progress = job.total.map { $0 > 0 ? " \(job.done.formatted()) of \($0.formatted()) are done." : "" } ?? ""
        guard job.isAnalysis else {
            return QuitWarning(title: "Quit before this finishes?", text: "“\(job.title)” is still running.\(progress) Finished work is kept.")
        }
        var text = "Images are still being analyzed.\(progress) Finished grades are saved, and the rest stays in the queue for next time."
        if !borrowed.isEmpty { text += " Copies downloaded from iCloud for this are removed the next time you open the app." }
        return QuitWarning(title: "Quit and stop analyzing?", text: text)
    }

    /// How long quitting waits for sidecars that are still being written.
    @ObservationIgnored var quitPatience = Duration.seconds(3)

    /// Saves pending reviews and asks a running job to stop cleanly before the app quits.
    func prepareToQuit(deletingPod: Bool = false) async {
        if job != nil {
            job?.isStopping = true
            await engine.cancel()
        }
        await rented.endBeforeQuitting(deleting: deletingPod)
        await recipes.stop()
        await prompts.stop()
        await finishWrites()
        log.flush()
        log.note("quit")
        // Usually instant. The engine finishes on its own if it needs longer.
        let deadline = ContinuousClock.now + quitPatience
        for _ in 1...2 {  // twice, because the first may be work that began before the last edit
            startBackgroundWork()
            while backgroundTask != nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        }
        await closeLibraryFile()
    }

    /// Runs a job that changes the library, then reloads and says what happened.
    private func perform(_ title: String, _ arguments: [String], ids: [Int64]? = nil, failure: String,
                         summary: (JSONValue) -> Notice) async {
        var arguments = arguments
        var idsFile: URL?
        if let ids {
            do {
                let file = try writeIDs(ids)
                idsFile = file
                arguments += ["--ids-file", file.path]
            } catch {
                alert = AlertMessage(title: failure, text: "A temporary file couldn’t be written. Check that the disk isn’t full, then try again.")
                return
            }
        }
        let previousBatch = latestBatch
        let outcome = await run(title, arguments)
        if let idsFile { try? FileManager.default.removeItem(at: idsFile) }
        if job == nil { await reload() }
        switch outcome {
        case .finished(let result, let warnings):
            var message = summary(result)
            message.details = warnings
            notice = message
        case .cancelled(let done):
            let left = arguments.first == "analyze" ? stillWaiting.count : 0
            notice = Notice(text: "Stopped. \(done.map { "\(Self.count($0, "item")) finished" } ?? "Finished work") before stopping, and nothing was lost.\(left > 0 ? " \(Self.count(left, "image")) stayed in the queue." : "")",
                            undoBatch: latestBatch?.id == previousBatch?.id ? nil : latestBatch?.id)
        case .failed(let message):
            // Failing before the first image means something on this Mac isn't ready, such as a missing model.
            alert = AlertMessage(title: failure, text: message,
                                 offersHealthCheck: arguments.first == "analyze" && !jobReachedAnImage && job == nil)
        }
    }

    func writeIDs(_ ids: [Int64]) throws -> URL {
        let url = workFolder.appending(path: "imageorg-ids-\(UUID().uuidString).txt")
        try Self.write(ids, to: url)
        return url
    }

    /// Replaces the file in one step, so the engine never reads half a list.
    static func write(_ ids: [Int64], to url: URL) throws {
        try Data((ids.map(String.init).joined(separator: "\n") + "\n").utf8).write(to: url, options: .atomic)
    }

    // MARK: Adding and refreshing folders

    private(set) var storedSourceDirs: [String] = []

    /// Folders to search for face and reference photos: those the engine already has, then new ones waiting for a refresh.
    /// New ones are kept in `settings`, because only the engine writes `source_dirs`.
    var sourceDirs: [String] { storedSourceDirs + pendingSourceDirs }

    var pendingSourceDirs: [String] {
        let list = settings["app_source_dirs"].flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
        return list.filter { !storedSourceDirs.contains($0) }
    }

    func setPendingSourceDirs(_ paths: [String]) {
        guard let data = try? JSONEncoder().encode(paths) else { return }
        setSetting("app_source_dirs", String(decoding: data, as: UTF8.self))
    }

    /// Forgets a source photo folder. No file is touched.
    func removeSourceDir(_ path: String) async {
        setPendingSourceDirs(pendingSourceDirs.filter { $0 != path })
        guard storedSourceDirs.contains(path) else { return }
        await perform("Removing the folder", ["remove-folder", path, "--source"], failure: "The folder couldn’t be removed") { _ in
            Notice(text: "Comfy Output Org no longer looks for source photos in “\((path as NSString).lastPathComponent)”.")
        }
    }

    /// Forgets a library folder with its grades and reviews. No file is touched.
    func removeRoot(_ root: LibraryRoot) async {
        await perform("Removing the folder", ["remove-folder", root.path], failure: "The folder couldn’t be removed") { result in
            Notice(text: "Removed “\(root.name)” and \(Self.count(result["images"]?.int ?? 0, "image")) from the library. The files are still on disk.")
        }
    }

    /// `near` opens the panel beside that folder. ComfyUI keeps “input” and “output” side by side.
    func chooseFolders(prompt: String, message: String, multiple: Bool = true, near: String? = nil) -> [URL] {
        let panel = NSOpenPanel()
        if let near { panel.directoryURL = URL(fileURLWithPath: near).deletingLastPathComponent() }
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = multiple
        panel.prompt = prompt
        panel.message = message
        return panel.runModal() == .OK ? panel.urls : []
    }

    func addFolder() {
        let urls = chooseFolders(prompt: "Add Folder", message: "Choose a ComfyUI output folder. Subfolders are included. Nothing is moved.")
        guard !urls.isEmpty else { return }
        Task { await index(urls.map(\.path)) }
    }

    /// Image folders picked on the first-run screen. Nothing is read until Continue.
    var setupFolders: [String] = []

    func chooseSetupFolders() {
        let paths = chooseFolders(prompt: "Choose", message: "Choose a ComfyUI output folder. Subfolders are included. Nothing is moved.").map(\.path)
        setupFolders += paths.filter { !setupFolders.contains($0) }
    }

    /// Reads the chosen folders. The picks stay if that fails, so it can be tried again.
    func finishSetup() async {
        guard !setupFolders.isEmpty, job == nil else { return }
        await index(setupFolders)
        if !roots.isEmpty { setupFolders = [] }
    }

    func chooseSourceFolders() {
        let urls = chooseFolders(prompt: "Choose", message: "Choose the folder with your face and reference photos, usually ComfyUI’s “input” folder.",
                                 near: setupFolders.first ?? roots.first?.path)
        Task { await addSourceFolders(urls.map(\.path)) }
    }

    /// With a library open, images are matched to the new photos right away. On the first-run screen that waits for Continue.
    func addSourceFolders(_ paths: [String]) async {
        let added = paths.filter { !sourceDirs.contains($0) }
        guard !added.isEmpty else { return }
        setPendingSourceDirs(pendingSourceDirs + added)
        if !roots.isEmpty, job == nil { await index(roots.map(\.path)) }
    }

    func refreshIndex() {
        guard !roots.isEmpty else { return addFolder() }
        Task { await index(roots.map(\.path)) }
    }

    func index(_ paths: [String]) async {
        await perform("Reading image folders", ["index"] + paths + sourceDirs.flatMap { ["--source-dir", $0] },
                      failure: "The folder couldn’t be read") { result in
            let parts: [(String, String)] = [("added", "added"), ("updated", "updated"), ("moved", "moved"), ("missing", "missing"),
                                             ("cloud_only", "in iCloud only")]
            let text = parts.compactMap { key, label in
                result[key]?.int.flatMap { $0 > 0 ? "\($0.formatted()) \(label)" : nil }
            }
            return Notice(text: text.isEmpty ? "Everything is up to date." : "Folders read: \(text.joined(separator: ", ")).")
        }
        // The engine has these now, sometimes under their real path instead of a link.
        let waiting = pendingSourceDirs.filter { !storedSourceDirs.contains(URL(fileURLWithPath: $0).resolvingSymlinksInPath().path) }
        if settings["app_source_dirs"] != nil { setPendingSourceDirs(waiting) }
    }

    // MARK: iCloud

    var cloudDownload = CloudDownload()
    /// Waiting for the user to confirm.
    var downloadRequest: [Int64]?

    func cloudOnly(_ ids: [Int64]) -> [Int64] { ids.filter { item($0)?.status == .cloudOnly } }

    func downloadSize(_ ids: [Int64]) -> Int64 { ids.reduce(0) { $0 + (item($1)?.sizeBytes ?? 0) } }

    /// One image starts at once. More ask first, because they can fill the disk.
    func requestDownload(_ ids: [Int64]) {
        let ids = cloudOnly(ids)
        guard !ids.isEmpty, job == nil else { return }
        if ids.count == 1 { Task { await download(ids) } } else { downloadRequest = ids }
    }

    /// Says why these files don't fit, keeping 5 GB spare.
    func spaceProblem(for files: [ImageItem], in destination: String? = nil) -> String? {
        guard let first = files.first, case let folder = destination ?? first.folder,
              let free = try? URL(fileURLWithPath: folder).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                  .volumeAvailableCapacityForImportantUsage else { return nil }
        let needed = files.reduce(0) { $0 + ($1.sizeBytes ?? 0) }
        guard free > 0, free < needed + 5_000_000_000 else { return nil }
        return "These images need \(needed.formatted(.byteCount(style: .file))), and this disk has \(free.formatted(.byteCount(style: .file))) free. Comfy Output Org keeps 5 GB spare. Free some space or choose fewer images."
    }

    /// Downloads the originals, then reads their workflows so they can be grouped and analyzed.
    func download(_ ids: [Int64]) async {
        let files = cloudOnly(ids).compactMap(item)
        guard !files.isEmpty, job == nil else { return }
        if let problem = spaceProblem(for: files) {
            alert = AlertMessage(title: "Not enough space", text: problem)
            return
        }
        job = Job(title: "Downloading from iCloud", total: files.count)
        borrowed = borrowed.filter { path, _ in !files.contains { $0.path == path } }  // these are to stay
        await CloudPreviews.shared.willDownload(files.map(\.path))
        let outcome = await cloudDownload.run(files.map(\.path), isStopped: { job?.isStopping ?? true }, progress: { job?.done = $0 })
        let wasStopped = job?.isStopping == true
        job = nil
        if outcome.finished > 0 {
            let touched = Set(files.map(\.rootID))
            await index(roots.filter { touched.contains($0.id) }.map(\.path))
        }
        scheduleBackgroundWork()
        var text = "Downloaded \(Self.count(outcome.finished, "image"))."
        if wasStopped { text += " Stopped. A few that had already started may still arrive." }
        if outcome.stalled { text += " iCloud stopped responding. Check your connection, then try again." }
        if !outcome.problems.isEmpty { text += " \(Self.count(outcome.problems.count, "image")) couldn’t be downloaded." }
        notice = Notice(text: text, details: outcome.problems, isProblem: outcome.stalled || !outcome.problems.isEmpty)
    }

    // MARK: Analyzing from iCloud

    /// Images that are kept downloaded ahead of the one being graded. Enough to never wait for iCloud, and little disk space.
    static let cloudAhead = 16
    /// Waiting for the user to confirm.
    var cloudAnalysisRequest: [Int64]?

    /// Local copies the app downloaded only to grade, with each file's stamp from before. Remembered across launches, so
    /// they are removed even if the app quits partway. Nothing outside this list is ever removed.
    @ObservationIgnored var borrowed: [String: String] = [:] { didSet { if borrowed != oldValue { saveBorrowed() } } }

    func cloudToAnalyze(_ ids: [Int64]) -> [Int64] { cloudOnly(ids).filter { item($0)?.isGraded == false } }

    func requestCloudAnalysis(_ ids: [Int64]) {
        let ids = cloudToAnalyze(ids)
        guard !ids.isEmpty, job == nil else { return }
        if ids.count == 1 { startCloudAnalysis(ids) } else { cloudAnalysisRequest = ids }
    }

    func startCloudAnalysis(_ ids: [Int64]) { rented.offer(for: ids) { [weak self] in await self?.analyzeFromCloud(ids) } }

    /// One analysis of the whole list. Meanwhile the next images are downloaded, and the copies of graded ones removed.
    /// `again` is set when a saved queue continues. That can hold images on this Mac too, and ones to grade again.
    func analyzeFromCloud(_ ids: [Int64], continuing again: Bool? = nil) async {
        let files = rejectsLast(again == nil ? cloudToAnalyze(ids) : ids).compactMap(item)
        guard !files.isEmpty, job == nil else { return }
        job = Job(title: "Analyzing from iCloud", isAnalysis: true, usesCloud: true, total: files.count)
        live = LiveAnalysis()
        openQueue(files.map(\.id), again: again ?? false)
        cloudRun = CloudRun()
        var analyzed = 0, handled = 0, notes: [String] = [], failure: String?, reachedAnImage = false

        var tried: Set<Int64> = []  // what the engine left in the list, because it can't be graded
        while job?.isStopping == false, failure == nil, !Set(queue).isSubset(of: tried) {
            guard let file = try? writeIDs(queue) else {
                failure = "A temporary file couldn’t be written. Check that the disk isn’t full."
                break
            }
            queueFile = file
            let feeder = Task { await feedFromCloud() }
            let arguments = ["analyze", "--ids-file", file.path, "--follow", "--wait"] + (again == true ? ["--force"] : []) + (quickAnalysis ? ["--quick"] : []) + rented.analyzeArguments
            switch await run("", arguments, partFrom: handled) {
            case .finished(let result, let warnings):
                analyzed += (result["analyzed"]?.int ?? 0) + doneBeforeSwitch
                notes += warnings
            case .cancelled(let done): analyzed += done ?? 0
            case .failed(let text): failure = text
            }
            queueFile = nil
            try? FileManager.default.removeItem(at: file)
            feeder.cancel()
            await feeder.value
            handled = job?.done ?? handled
            reachedAnImage = reachedAnImage || jobReachedAnImage
            tried = Set(queue)  // anything that was added at the very end gets another turn
        }
        let wasStopped = job?.isStopping == true
        closeQueue(isFinished: !wasStopped && failure == nil)

        job?.step = "finishing"
        await refresh(Array(cloudRun.touched))
        await savePreviews(cloudRun.touched.filter { item($0).map { borrowed[$0.path] != nil } ?? false })  // now, while the originals are here
        returnBorrowed()
        let rootIDs = Set(cloudRun.touched.compactMap { item($0)?.rootID }).union(files.map(\.rootID))
        // Groups the new images, and records which files are only in iCloud again.
        _ = await run("", ["index"] + roots.filter { rootIDs.contains($0.id) }.map(\.path) + sourceDirs.flatMap { ["--source-dir", $0] }, partFrom: handled)
        job = nil
        await reload()
        scheduleBackgroundWork()
        let kept = borrowed.keys.filter { cloudDownload.isLocal($0) }.count
        if !borrowed.isEmpty { Task { await returnLeftovers(quietly: true) } }

        notes = cloudRun.problems + notes
        failure = failure ?? cloudRun.failure
        cloudRun = CloudRun()
        var text = "Analyzed \(Self.count(analyzed, "image"))\(again == nil ? " from iCloud" : "")."
        if wasStopped { text += " Stopped." }
        if wasStopped || failure != nil, !stillWaiting.isEmpty { text += " \(Self.count(stillWaiting.count, "image")) stayed in the queue." }
        if !notes.isEmpty { text += " \(Self.count(notes.count, "problem"))." }
        if kept > 0 { text += " \(Self.count(kept, "local copy", plural: "local copies")) couldn’t be removed yet. The app will try again." }
        notice = Notice(text: text, details: notes, isProblem: failure != nil || !notes.isEmpty || kept > 0)
        if let failure { alert = AlertMessage(title: "The analysis couldn’t finish", text: failure, offersHealthCheck: !reachedAnImage) }
    }

    /// What the downloads beside an analysis have to remember.
    private struct CloudRun {
        /// Asked for and not here yet.
        var arriving: [Int64: String] = [:]
        /// Everything that was downloaded for this run.
        var touched: Set<Int64> = []
        /// Done with, so their copies can go.
        var graded: [Int64] = []
        var problems: [String] = []
        var failure: String?
        var lastArrival = ContinuousClock.now
    }

    @ObservationIgnored private var cloudRun = CloudRun()
    /// Not here yet, for the activity log.
    var arrivingCount: Int { cloudRun.arriving.count }
    /// Of the next images in the queue, how many are on this Mac.
    var readyAhead: Int { canBeNext.prefix(Self.cloudAhead).count { id in item(id).map { $0.status == .present || cloudDownload.isLocal($0.path) } ?? false } }

    /// Runs beside the analysis until that ends.
    private func feedFromCloud() async {
        // Side by side, so that saving previews never holds up the next downloads.
        async let returning: Void = { while !Task.isCancelled { await giveBackGraded(); try? await Task.sleep(for: cloudDownload.pause) } }()
        while !Task.isCancelled {
            if job?.isStopping == false, cloudRun.failure == nil { await downloadAhead() }
            try? await Task.sleep(for: cloudDownload.pause)
        }
        await returning
    }

    /// The queue without what has to wait until this Mac may be used, or that would take the place of the others.
    var canBeNext: [Int64] {
        guard rented.keepsMacFree, rented.runIsOpen else { return queue }
        let asksAgain = rented.status == nil  // the next question is about all of them
        return queue.filter { (asksAgain || rented.agreed.contains($0)) && item($0)?.isProvisional != true }
    }

    private func downloadAhead() async {
        var lost: Set<Int64> = []
        func fail(_ id: Int64, _ path: String, _ text: String) {
            cloudRun.problems.append("\((path as NSString).lastPathComponent): \(text)")
            lost.insert(id)
        }
        for (id, path) in cloudRun.arriving {
            if cloudDownload.isLocal(path) {
                cloudRun.lastArrival = .now
            } else if let text = cloudDownload.problem(path) {
                fail(id, path, text)
            } else {
                continue
            }
            cloudRun.arriving[id] = nil
        }
        func forget() {  // or the engine would wait for them
            if !lost.isEmpty { removeFromQueue(Array(lost)) }
            lost = []
        }
        forget()
        let wanted = canBeNext.prefix(max(Self.cloudAhead, 8 + 8 * rented.pods.count)).compactMap(item).filter {
            cloudRun.arriving[$0.id] == nil && !cloudDownload.isLocal($0.path)
        }
        let next = Array(wanted.prefix(cloudDownload.window - cloudRun.arriving.count))
        if !next.isEmpty {
            if let problem = spaceProblem(for: next) { return giveUpDownloading(problem) }
            if cloudRun.arriving.isEmpty { cloudRun.lastArrival = .now }
            await CloudPreviews.shared.willDownload(next.map(\.path))
            for file in next where job?.isStopping == false && queue.contains(file.id) {
                cloudRun.touched.insert(file.id)
                borrowed[file.path] = cloudDownload.stamp(file.path)
                do {
                    try cloudDownload.start(file.path)
                    cloudRun.arriving[file.id] = file.path
                } catch {
                    fail(file.id, file.path, error.localizedDescription)
                }
            }
        }
        forget()
        let count = cloudRun.arriving.count
        let step = count == 0 ? "grading" : live?.imageID == nil ? "downloading \(count)" : "grading, downloading \(count)"
        if job != nil, job?.step != step { job?.step = step }  // setting it draws the whole window again
        if count > 0, cloudRun.lastArrival.duration(to: .now) > cloudDownload.patience {
            giveUpDownloading("iCloud stopped responding. Check your connection, then try again.")
        }
    }

    /// The images that are here are still graded.
    private func giveUpDownloading(_ why: String) {
        cloudRun.failure = why
        cloudRun.arriving = [:]
        let gone = queue.filter { id in item(id).map { !cloudDownload.isLocal($0.path) } ?? true }
        removeFromQueue(gone)
        waiting = gone + waiting
        keepQueue()
    }

    /// Removes the copies of images that were graded or taken out of the queue. Their previews are saved first.
    private func giveBackGraded() async {
        let graded = cloudRun.graded
        cloudRun.graded = []
        let waiting = Set(queue), done = Set(graded)
        let ids = cloudRun.touched.filter { id in
            guard let path = item(id)?.path, borrowed[path] != nil, cloudDownload.isLocal(path) else { return false }
            return done.contains(id) || !waiting.contains(id) && id != live?.imageID && cloudRun.arriving[id] == nil && takenOut.contains(id)
        }
        guard !ids.isEmpty else { return }
        await refresh(Array(ids))
        await savePreviews(ids)
        returnBorrowed(ids.compactMap { item($0)?.path })
    }

    private func savePreviews(_ ids: Set<Int64>) async {
        await withTaskGroup { group in for id in ids { group.addTask { await self.makePreview(id) } } }
    }

    /// Removes the borrowed copies that have arrived. Edited files are kept, and ones still downloading wait for the next try.
    func returnBorrowed(_ paths: [String]? = nil) {
        var left = borrowed
        for (path, stamp) in left where paths?.contains(path) ?? true {
            guard let now = cloudDownload.stamp(path), now == stamp else { left[path] = nil; continue }  // gone, moved or edited
            guard cloudDownload.isLocal(path) else { continue }
            if (try? cloudDownload.removeLocalCopy(path)) != nil { left[path] = nil }
        }
        borrowed = left
    }

    @ObservationIgnored var leftoverPause = Duration.seconds(3)

    /// Tidies up copies that arrived late or were left when the app quit. Never runs beside another job.
    private func returnLeftovers(quietly: Bool = false) async {
        let before = borrowed.count
        for _ in 0..<20 where !borrowed.isEmpty {
            if job == nil { returnBorrowed() }
            if borrowed.isEmpty { break }
            try? await Task.sleep(for: leftoverPause)
        }
        if job == nil {
            // Whatever never arrived was never on this Mac.
            borrowed = borrowed.filter { path, _ in cloudDownload.isLocal(path) }
            if !quietly, before > borrowed.count, !roots.isEmpty { await index(roots.map(\.path)) }
        }
    }

    // MARK: The queue

    /// Images waiting to be analyzed, next one first. The one being looked at now isn't in it.
    private(set) var queue: [Int64] = []
    /// True while images can be added, moved and taken out.
    private(set) var queueIsOpen = false
    /// The list the engine reads again before each image.
    @ObservationIgnored private var queueFile: URL?
    @ObservationIgnored private var queueAgain = false
    @ObservationIgnored private var unfinishedQueue: [Int64] = []
    @ObservationIgnored private var takenOut: Set<Int64> = []

    /// Graded in this run or the last one, latest first.
    private(set) var runDone: [Int64] = []

    /// For the list of the queue.
    var queueLine: QueueLine {
        QueueLine(now: opened.map { [$0] } ?? [], next: queueIsOpen ? queue : [], earlier: stillWaiting, done: runDone)
    }

    private func openQueue(_ ids: [Int64], again: Bool) {
        queue = ids
        runDone = []
        hadOthers = ids.contains { !isReject($0) }
        queueAgain = again
        takenOut = []
        opened = nil
        queueIsOpen = true
        if rented.isOn { rented.lookForKey() }
        let known = Set(ids)
        waiting.removeAll { known.contains($0) || !waitingAgain && item($0)?.isGraded != false }  // some may have been graded since
        keepQueue()
    }

    // MARK: Rejects come last

    /// The running analysis has or had something to do besides rejects. Whoever picks only rejects wants those graded.
    private var hadOthers = false

    private func isReject(_ id: Int64) -> Bool { item(id)?.review.decision == .reject }

    /// Nobody waits for the grade of an image that is already rejected.
    private func rejectsLast(_ ids: [Int64]) -> [Int64] { ids.filter { !isReject($0) } + ids.filter(isReject) }

    /// Puts images in line: before the rejects at the end, or behind them. Whatever the person moved by hand stays there.
    private func line(up ids: [Int64], in list: inout [Int64]) {
        let end = (list.lastIndex { !isReject($0) } ?? -1) + 1
        list.insert(contentsOf: ids.filter { !isReject($0) }, at: end)
        list += ids.filter(isReject)
    }

    /// Images that were rejected, or are no longer, while they waited.
    private func requeue(_ ids: some Collection<Int64>) {
        let changed = Set(ids), moving = queue.filter(changed.contains)
        guard !moving.isEmpty else { return }
        if moving.contains(where: { !isReject($0) }) { hadOthers = true }
        editQueue { list in
            list.removeAll(where: changed.contains)
            line(up: moving, in: &list)
        }
    }

    /// How many images are left when all of them are rejects. Nil while anything else waits.
    var onlyRejectsLeft: Int? {
        guard queueIsOpen, hadOthers, job?.isStopping == false, !queue.isEmpty, queue.allSatisfy(isReject) else { return nil }
        return queue.count
    }

    /// Ends the analysis after the current image. The rejects stay in the library without a grade.
    func skipRejects() {
        guard onlyRejectsLeft != nil else { return }
        removeFromQueue(queue)
    }

    /// What a run that was stopped or failed didn't get to stays for later.
    private func closeQueue(isFinished: Bool) {
        isSwitching = false
        if !isFinished {
            let left = (opened.map { [$0] } ?? []) + queue, known = Set(left)
            if !left.isEmpty { waitingAgain = queueAgain || waitingAgain && !waiting.isEmpty }
            waiting = left + waiting.filter { !known.contains($0) }
        }
        opened = nil
        queueIsOpen = false
        queue = []
        keepQueue()
    }

    // MARK: The queue that is kept

    /// Images from an analysis that was stopped, failed or was cut off by quitting. Next one first.
    private(set) var waiting: [Int64] = []
    /// Some of those were to be graded again.
    @ObservationIgnored private var waitingAgain = false
    /// The image that is being looked at.
    @ObservationIgnored private(set) var opened: Int64?

    /// Those that can still be graded.
    var stillWaiting: [Int64] {
        waiting.filter { id in item(id).map { [.present, .cloudOnly].contains($0.status) && (waitingAgain || !$0.isGraded) } ?? false }
    }

    private func open(_ id: Int64) {
        queue.removeAll { $0 == id }
        waiting.removeAll { $0 == id }
        opened = id
        keepQueue()
    }

    /// It was stopped while it waited for a rented GPU, so it is next again.
    private func putBack(_ id: Int64) {
        opened = nil
        queue = [id] + queue.filter { $0 != id }
        keepQueue()
        rented.putBack(id)
    }

    // MARK: Checks that waited for this Mac

    /// Images whose grade still misses a check, because this Mac was kept free. Those that can be opened.
    var provisional: [Int64] { items.filter { $0.isProvisional && [.present, .cloudOnly].contains($0.status) }.map(\.id) }

    /// This Mac may be used again, so the running analysis also does what was left out so far.
    func queueProvisional() {
        guard queueIsOpen, let job, !job.isStopping else { return }
        let known = Set(queue), new = provisional.filter { !known.contains($0) && (job.usesCloud || item($0)?.status == .present) }
        editQueue { $0 += new }
    }

    /// Does only the checks that are missing, all of them on this Mac.
    func finishProvisional(_ ids: [Int64]) {
        let possible = Set(provisional), ids = ids.filter(possible.contains)
        guard !ids.isEmpty, job == nil else { return }
        Task { if cloudOnly(ids).isEmpty { await analyzeHere(ids, again: false) } else { await analyzeFromCloud(ids, continuing: false) } }
    }

    /// Saved in the library with every change, so that nothing is lost however the app ends.
    private func keepQueue() {
        if query.scope == .queue { rearrange() }
        var ids = queueIsOpen ? (opened.map { [$0] } ?? []) + queue : []
        let known = Set(ids), again = queueIsOpen && queueAgain || !waiting.isEmpty && waitingAgain
        ids += waiting.filter { !known.contains($0) }
        if ids.isEmpty, (settings["app_queue"] ?? "").isEmpty { return }
        setSetting("app_queue", ids.isEmpty ? "" : ((again ? ["again"] : []) + ids.map(String.init)).joined(separator: " "))
    }

    private func readQueue() {
        let words = setting("app_queue").split(separator: " ")
        waitingAgain = words.first == "again"
        waiting = words.compactMap { Int64($0) }
    }

    /// Goes on where the last analysis stopped. While another one runs, the images join its queue instead.
    func continueQueue() {
        let ids = stillWaiting, again = waitingAgain
        guard !ids.isEmpty else { return }
        if queueIsOpen { return addToQueue(ids) }
        guard job == nil else { return }
        let usesCloud = !cloudOnly(ids).isEmpty
        rented.offer(for: ids) { [weak self] in
            if usesCloud { await self?.analyzeFromCloud(ids, continuing: again) } else { await self?.analyzeHere(ids, again: again) }
        }
    }

    func forgetQueue() {
        waiting = []
        keepQueue()
    }

    /// Those that can join the running analysis.
    func queueable(_ ids: [Int64]) -> [Int64] {
        guard queueIsOpen, let job, !job.isStopping else { return [] }
        var known = Set(queue)
        if let live, let id = live.imageID, live.graded == nil || !queueAgain { known.insert(id) }
        if !queueAgain { known.formUnion(live?.recent.map(\.id) ?? []) }
        return ids.filter { id in
            guard !known.contains(id), let item = item(id) else { return false }
            return (item.status == .present || job.usesCloud && item.status == .cloudOnly) && (queueAgain || !item.isGraded)
        }
    }

    func addToQueue(_ ids: [Int64]) {
        let new = queueable(ids)
        if new.contains(where: { !isReject($0) }) { hadOthers = true }
        editQueue { line(up: new, in: &$0) }
        if !new.isEmpty, rented.isUsedByRun { rented.offerToRunning() }  // nothing goes there without a yes
    }

    func analyzeNext(_ id: Int64) { analyzeNext([id]) }

    func analyzeNext(_ ids: [Int64]) {
        let ids = Set(ids)
        editQueue { list in list = list.filter(ids.contains) + list.filter { !ids.contains($0) } }
    }

    /// Takes the place of another one, as after a drag.
    func moveInQueue(_ id: Int64, to other: Int64) {
        editQueue { queue in
            guard id != other, let from = queue.firstIndex(of: id), let to = queue.firstIndex(of: other) else { return }
            queue.insert(queue.remove(at: from), at: to)
        }
    }

    /// Those that wait, in the running analysis or from an earlier one.
    func inQueue(_ ids: [Int64]) -> [Int64] {
        let known = Set(queueIsOpen ? queue : []).union(waiting)
        return ids.filter(known.contains)
    }

    func removeFromQueue(_ ids: [Int64]) {
        let ids = Set(ids)
        if waiting.contains(where: ids.contains) {
            waiting.removeAll(where: ids.contains)
            keepQueue()
        }
        editQueue { $0.removeAll(where: ids.contains) }
    }

    private func editQueue(_ change: (inout [Int64]) -> Void) {
        guard queueIsOpen, job?.isStopping == false else { return }
        var new = queue
        change(&new)
        guard new != queue else { return }
        takenOut.formUnion(Set(queue).subtracting(new))
        takenOut.subtract(new)
        if let total = job?.total { job?.total = total + new.count - queue.count }
        queue = new
        let known = Set(new)
        waiting.removeAll(where: known.contains)
        keepQueue()
        guard let queueFile else { return }
        do {
            try Self.write(new, to: queueFile)
        } catch {
            alert = AlertMessage(title: "The queue couldn’t be changed", text: "The list couldn’t be saved, so the analysis continues in the earlier order. Check that the disk isn’t full.")
        }
    }

    // MARK: Analyzing

    func analyze(_ ids: [Int64], again: Bool = false) {
        if queueIsOpen { return addToQueue(ids) }
        let all = ids
        let ids = ids.filter { item($0)?.status == .present }
        guard !ids.isEmpty else {
            if !cloudToAnalyze(all).isEmpty { return requestCloudAnalysis(all) }
            alert = AlertMessage(title: "Nothing to analyze", text: "These images aren’t on this Mac, or were already graded. To grade an iCloud image again, download it first.")
            return
        }
        rented.offer(for: ids) { [weak self] in await self?.analyzeHere(ids, again: again) }
    }

    /// Images on this Mac that have no grade yet, in the whole library.
    var notAnalyzedCount: Int { arrangement.smartCounts[.notAnalyzed] ?? 0 }

    /// The first images without a grade, in the order shown.
    func nextToAnalyze(_ limit: Int) -> [Int64] {
        Array(arrangement.order.lazy.filter { self.item($0).map(SmartList.notAnalyzed.contains) ?? false }.prefix(limit))
    }

    /// Whether each image is also asked about as a whole: does everything in it look real?
    var checksScene: Bool { setting("scene_check") != "0" && !quickAnalysis }

    /// A rough time, from about 14 seconds per image measured on an M2 Ultra, and 10 more to check the scene.
    static func analysisTime(_ count: Int, checksScene: Bool = false) -> String {
        let minutes = Double(count) * (checksScene ? 24 : 14) / 60
        if minutes < 1.5 { return "about a minute" }
        if minutes < 90 { return "about \(Int(minutes.rounded())) minutes" }
        return "about \(Int((minutes / 60).rounded())) hours"
    }

    func analyzeNew() {
        analyze(items.filter(SmartList.notAnalyzed.contains).sorted { $0.createdAt > $1.createdAt }.map(\.id))
    }

    /// Images that are on this Mac.
    private func analyzeHere(_ ids: [Int64], again: Bool) async {
        guard job == nil else { return }
        let failure = "The analysis couldn’t finish", ids = rejectsLast(ids)
        guard let file = try? writeIDs(ids) else {
            alert = AlertMessage(title: failure, text: "A temporary file couldn’t be written. Check that the disk isn’t full, then try again.")
            return
        }
        openQueue(ids, again: again)
        queueFile = file
        var finished = false
        await perform("Analyzing images", ["analyze", "--ids-file", file.path, "--follow"] + (again ? ["--force"] : []) + (quickAnalysis ? ["--quick"] : []) + rented.analyzeArguments,
                      failure: failure) { result in
            finished = true
            let analyzed = (result["analyzed"]?.int ?? 0) + doneBeforeSwitch, failed = result["failed"]?.int ?? 0, skipped = result["skipped"]?.int ?? 0
            var text = "Analyzed \(Self.count(analyzed, "image"))."
            if failed > 0 { text += " \(Self.count(failed, "image")) couldn’t be analyzed." }
            if skipped > 0 { text += " \(skipped.formatted()) already done or not available." }
            return Notice(text: text, isProblem: failed > 0)
        }
        // Added in the moment the engine was finishing.
        let original = Set(ids), late = finished && job == nil ? unfinishedQueue.filter { !original.contains($0) } : []
        if queueFile == file { queueFile = nil }
        try? FileManager.default.removeItem(at: file)
        if !late.isEmpty { await analyzeHere(late, again: again) }
    }

    // MARK: Organizing, Trash and undo

    /// Everything but missing files. The engine downloads iCloud-only files as it moves them out of iCloud.
    func movable(_ ids: [Int64]) -> [Int64] { ids.filter { [.present, .cloudOnly].contains(item($0)?.status) } }

    /// Images whose contents have to come from iCloud, because they are moving out of it.
    func arriving(_ ids: [Int64], in destination: String) -> [ImageItem] {
        ICloud.contains(destination + "/") ? [] : cloudOnly(ids).compactMap(item)
    }

    func makePlan(template: String, destination: String, ids: [Int64], removingCopies: Bool = false) async -> Result<OrganizePlan, PlanFailure> {
        let planFile = planFile
        do {
            try? FileManager.default.removeItem(at: planFile)
            let idsFile = try writeIDs(movable(ids))
            defer { try? FileManager.default.removeItem(at: idsFile) }
            switch await run("Planning folders", ["plan", "--template", template, "--dest", destination,
                                                  "--ids-file", idsFile.path, "--out", planFile.path]
                                                 + (removingCopies ? ["--dedupe"] : [])) {
            case .finished: return .success(try OrganizePlan.load(planFile))
            case .cancelled: return .failure(PlanFailure(text: "Planning was stopped. Nothing was moved."))
            case .failed(let message): return .failure(PlanFailure(text: message))
            }
        } catch {
            return .failure(PlanFailure(text: "The plan couldn’t be read. Nothing was moved. Try the preview again."))
        }
    }

    struct PlanFailure: Error { let text: String }

    @ObservationIgnored private let planName = "imageorg-plan-\(UUID().uuidString).json"
    private var planFile: URL { workFolder.appending(path: planName) }

    func applyPlan() async {
        if let plan = try? OrganizePlan.load(planFile) {
            let files = arriving(plan.moves.map(\.imageID), in: plan.dest)
            if let problem = spaceProblem(for: files, in: plan.dest) {
                alert = AlertMessage(title: "Not enough space", text: problem)
                return
            }
            await CloudPreviews.shared.willDownload(files.map(\.path))
        }
        await perform("Moving images", ["apply", "--plan", planFile.path], failure: "The images couldn’t be moved") { result in
            Self.fileNotice(result, moved: "moved", verb: "Moved")
        }
        try? FileManager.default.removeItem(at: planFile)
    }

    /// Rejected images in the current list, on this Mac or only in iCloud. macOS moves those without a download.
    var trashable: [Int64] { arrangement.order.filter(canTrash) }

    private func canTrash(_ id: Int64) -> Bool {
        guard let item = item(id) else { return false }
        return item.review.decision == .reject && [.present, .cloudOnly].contains(item.status)
    }

    func trash(_ ids: [Int64]) async {
        // Check again: only images still marked Reject ever go to the Trash.
        let ids = ids.filter(canTrash)
        guard !ids.isEmpty else { return }
        await perform("Moving rejects to the Trash", ["trash"], ids: ids, failure: "The images couldn’t be moved to the Trash") { result in
            Self.fileNotice(result, moved: "trashed", verb: "Moved to the Trash:")
        }
    }

    func undoFiles(batch: Int64) async {
        await perform("Putting files back", ["undo", "--batch", String(batch)], failure: "The files couldn’t be put back") { result in
            var notice = Self.fileNotice(result, moved: "restored", verb: "Put back")
            notice.undoBatch = nil
            return notice
        }
    }

    private static func fileNotice(_ result: JSONValue, moved key: String, verb: String) -> Notice {
        let moved = result[key]?.int ?? 0, failed = result["failed"]?.int ?? 0, copies = result["duplicates"]?.int ?? 0
        var text = "\(verb) \(count(moved, "image"))."
        if copies > 0 { text += " Moved \(count(copies, "extra copy", plural: "extra copies")) to the Trash." }
        if failed > 0 { text += " \(count(failed, "image")) couldn’t be moved and stayed where they were." }
        return Notice(text: text, undoBatch: moved + copies > 0 ? result["batch_id"]?.int.map(Int64.init) : nil, isProblem: failed > 0)
    }

    func writeSidecars(_ ids: [Int64]?) {
        guard setting("sidecar_location") != "off" else {
            alert = AlertMessage(title: "Sidecar files are turned off", text: isLibraryEncrypted
                ? "The library is encrypted, and sidecars are plain text that anyone who can open the folder can read. Everything in them is saved in the library."
                : "To write them, first choose where to save them in Settings > Library. Anyone who can open that folder can read them.")
            return
        }
        Task {
            await perform("Writing sidecar files", ["sidecars"] + (ids == nil ? ["--all"] : []), ids: ids,
                          failure: "The sidecar files couldn’t be written") { result in
                Notice(text: "Wrote \(Self.count(result["written"]?.int ?? 0, "sidecar file")).")
            }
        }
    }

    // MARK: Settings and health

    func setting(_ key: String) -> String { settings[key] ?? Self.settingDefaults[key] ?? "" }

    /// Gives a second opinion on hands when it is installed in Ollama.
    static let handChecker = "clef-2:35b-a3b-nvfp4"

    static let settingDefaults = [
        "vision_model": "qwen3.8:27b-mxfp8", "hand_model": handChecker, "scene_check": "1", "pass_at": "80", "fail_below": "55",
        "likeness_pass_cosine": "0.50", "likeness_fail_cosine": "0.32", "sidecar_location": "beside", "keep_source_copies": "1",
        "app_keep_previews": "1", PromptMaker.addressKey: "", PromptMaker.trustedKey: "", PromptMaker.trustedImagesKey: "",
        "remote_enabled": "0", "remote_faces": "0", "remote_whole": "0", "remote_only": "0", "app_mac_when_idle": "1", "remote_keep_minutes": "15", "remote_max_price": "1.20", "remote_spend_limit": "1.00", "remote_idle_minutes": "5",
        "remote_max_minutes": "60", "remote_min_images": "20",
        "remote_model": "Qwen/Qwen3.8-27B-FP8", "remote_model_revision": "c3a462cc3d38cf351f3b26cbd763469eeb74ef81",
        "remote_gpus": "NVIDIA L40,NVIDIA L40S,NVIDIA RTX 6000 Ada Generation,NVIDIA RTX A6000,NVIDIA A40",
        "remote_image": "", "remote_volume": "", "remote_data_center": "",
    ]

    func setSetting(_ key: String, _ value: String) {
        guard let database, settings[key] != value else { return }
        let previous = settings[key]
        settings[key] = value
        freshSettings[key] = value
        if Self.levelKeys.contains(key) { needsRegrade = true }
        let earlier = writeTask
        writeTask = Task {
            await earlier?.value
            do {
                try await database.writeSetting(key, value)
                if Self.levelKeys.contains(key) { scheduleBackgroundWork() }
                if key == "app_keep_previews" { await previews.turn(on: setting(key) == "1") }
            } catch {
                settings[key] = previous
                freshSettings[key] = nil
                show("That setting wasn’t saved", error)
            }
        }
    }

    func openHealthCheck() {
        sheet = .health
        Task { await checkHealth() }
    }

    func checkHealth() async {
        switch await run("Checking this Mac", ["doctor"]) {
        case .finished(let result, _):
            health = (result["checks"]?.array ?? []).map {
                HealthCheck(name: $0["name"]?.string ?? "Check", ok: $0["ok"]?.bool ?? false,
                            detail: $0["detail"]?.string ?? "", fix: $0["fix"]?.string.flatMap { $0.isEmpty ? nil : $0 })
            }
        case .cancelled: break
        case .failed(let message):
            health = [HealthCheck(name: "Analysis engine", ok: false, detail: message, fix: nil)]
        }
    }

    func downloadFaceModels() async {
        switch await run("Downloading face models", ["setup"]) {
        case .finished:
            notice = Notice(text: "Face models are ready.")
            await checkHealth()
        case .cancelled: notice = Notice(text: "The download was stopped.")
        case .failed(let message): alert = AlertMessage(title: "The face models couldn’t be downloaded", text: message)
        }
    }

    struct VisionModel: Identifiable, Sendable, Hashable {
        let name: String
        let bytes: Int64?
        var id: String { name }
    }

    func visionModels() async -> Result<[VisionModel], PlanFailure> {
        switch await run("Finding vision models", ["models"]) {
        case .finished(let result, _):
            .success((result["models"]?.array ?? []).compactMap { model in
                guard let name = model["name"]?.string, model["vision"]?.bool != false else { return nil }
                return VisionModel(name: name, bytes: model["size_bytes"]?.int.map(Int64.init))
            })
        case .cancelled: .failure(PlanFailure(text: "Stopped."))
        case .failed(let message): .failure(PlanFailure(text: message))
        }
    }

    // MARK: Accuracy

    func choices() async throws -> [Choice] { try await database?.choices() ?? [] }

    /// Exactly these images, whatever list or search was open.
    func show(_ ids: Set<Int64>, titled title: String) {
        show(.smart(.all))
        query.search = ""
        query.filter = ImageFilter(picked: ImageFilter.Picked(title: title, ids: ids))
    }

    // MARK: Finder and clipboard

    func revealInFinder(_ ids: [Int64]) {
        NSWorkspace.shared.activateFileViewerSelecting(ids.compactMap { item($0).map { URL(fileURLWithPath: $0.path) } })
    }

    func openInDefaultApp(_ ids: [Int64]) {
        // Opening an iCloud-only file would download it.
        for item in ids.prefix(20).compactMap(item) where LocalFile.check(path: item.path, status: item.status) == nil {
            NSWorkspace.shared.open(URL(fileURLWithPath: item.path))
        }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Messages

    private func show(_ title: String, _ error: any Error) {
        alert = AlertMessage(title: title, text: Self.plain(error))
    }

    nonisolated static func plain(_ error: any Error) -> String {
        (error as? any LocalizedError)?.errorDescription
            ?? "Something unexpected went wrong. Try again, and run the health check in Settings if it keeps happening."
    }

    nonisolated static func count(_ n: Int, _ noun: String, plural: String? = nil) -> String {
        "\(n.formatted()) \(n == 1 ? noun : plural ?? noun + "s")"
    }
}
