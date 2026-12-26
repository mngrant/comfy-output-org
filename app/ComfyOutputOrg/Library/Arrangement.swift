import Foundation
import Synchronization

enum GroupKey: String, CaseIterable, Sendable, Identifiable {
    case subject, model, family, date, month, source, prompt, lora, workflow, folder, verdict, batch, versions
    /// Only for the queue, which is always in these parts.
    case queue

    /// What the person can group by.
    static let choices = allCases.filter { $0 != .queue }

    var id: String { rawValue }

    var label: String {
        switch self {
        case .subject: "Subject"
        case .model: "Model"
        case .family: "Model Family"
        case .date: "Date"
        case .month: "Month"
        case .source: "Source Image"
        case .prompt: "Similar Prompt"
        case .lora: "LoRA"
        case .workflow: "Workflow"
        case .folder: "Folder"
        case .verdict: "Verdict"
        case .batch: "Analysis Batch"
        case .versions: "Versions"
        case .queue: "Queue"
        }
    }

    var symbol: String {
        switch self {
        case .subject: "person"
        case .model, .family: "cube"
        case .date, .month: "calendar"
        case .source: "photo.badge.arrow.down"
        case .prompt: "text.quote"
        case .lora: "slider.horizontal.3"
        case .workflow: "point.3.connected.trianglepath.dotted"
        case .folder: "folder"
        case .verdict: "checkmark.seal"
        case .batch: "clock.arrow.circlepath"
        case .versions: "square.on.square"
        case .queue: "list.bullet"
        }
    }

    var missingLabel: String {
        switch self {
        case .subject: "Unknown subject"
        case .model: "Unknown model"
        case .family: "Unknown model family"
        case .date, .month: "Unknown date"
        case .source: "No source image"
        case .prompt: "No prompt found"
        case .lora: "No LoRA"
        case .workflow: "No workflow"
        case .folder: "Unknown folder"
        case .verdict, .batch: "Not analyzed"
        case .versions: "No other versions"
        case .queue: "Not in the queue"
        }
    }

    /// What makes two images belong together. `nil` means the value is missing.
    func value(for item: ImageItem) -> String? {
        let raw: String? = switch self {
        case .subject: item.effectiveSubject
        case .model: item.model
        case .family: item.family
        case .date: item.day
        case .month: item.month
        case .source: item.sourceKey
        case .prompt: item.promptGroup.map(String.init)
        case .lora: item.loras.isEmpty ? nil : item.loras.joined(separator: " + ")
        case .workflow: item.workflowSignature
        case .folder: item.folder
        case .verdict: item.verdict?.rawValue
        case .batch: item.batchStart.map { String($0) }
        case .versions: item.versionSet.map(String.init)
        case .queue: nil
        }
        return raw?.isEmpty == true ? nil : raw
    }

    func title(for item: ImageItem, value: String) -> String {
        switch self {
        case .source: item.sourceLabel ?? "Source \(value.prefix(8))"
        case .prompt: item.promptLabel ?? "Prompt group \(value)"
        case .workflow: "Workflow \(value.prefix(8))"
        case .folder: (value as NSString).pathComponents.suffix(2).filter { $0 != "/" }.joined(separator: "/")
        case .verdict: item.verdict?.label ?? missingLabel
        case .batch: Date(timeIntervalSince1970: item.batchStart ?? 0)
            .formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year().hour().minute())
        case .versions: item.filename  // of the largest
        case .date: Self.format(value, dateStyle: "EEE, MMM d, yyyy", parse: "yyyy-MM-dd")
        case .month: Self.format(value, dateStyle: "LLLL yyyy", parse: "yyyy-MM")
        default: value
        }
    }

    /// Making a DateFormatter is slow, and nested groups repeat the same days thousands of times.
    private static let dateTitles = Mutex<[String: String]>([:])

    private static func format(_ value: String, dateStyle: String, parse: String) -> String {
        dateTitles.withLock { titles in
            if let known = titles[value] { return known }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = parse
            guard let date = formatter.date(from: value) else { return value }
            formatter.locale = .current
            formatter.dateFormat = dateStyle
            let title = formatter.string(from: date)
            titles[value] = title
            return title
        }
    }
}

enum SortOrder: String, CaseIterable, Sendable, Identifiable {
    case worst, best, newest, oldest, likeness, name, rating, analyzed, analyzedOldest

    var id: String { rawValue }

    var label: String {
        switch self {
        case .worst: "Worst Grade First"
        case .best: "Best Grade First"
        case .newest: "Newest First"
        case .oldest: "Oldest First"
        case .likeness: "Weakest Likeness First"
        case .name: "Name"
        case .rating: "Highest Rating First"
        case .analyzed: "Last Analyzed First"
        case .analyzedOldest: "Longest Since Analyzed First"
        }
    }

    /// Images without the value always go last, whichever direction is chosen. Ties go newest first, then by id.
    func areInOrder(_ a: ImageItem, _ b: ImageItem) -> Bool {
        func compare(_ x: Double?, _ y: Double?, ascending: Bool) -> Bool? {
            switch (x, y) {
            case (nil, nil): return nil
            case (nil, _): return false
            case (_, nil): return true
            case (let x?, let y?): return x == y ? nil : (x < y) == ascending
            }
        }
        let decided: Bool? = switch self {
        case .worst: compare(a.grade, b.grade, ascending: true)
        case .best: compare(a.grade, b.grade, ascending: false)
        case .newest: nil
        case .oldest: compare(a.createdAt, b.createdAt, ascending: true)
        case .analyzed: compare(a.analyzedAt, b.analyzedAt, ascending: false)
        case .analyzedOldest: compare(a.analyzedAt, b.analyzedAt, ascending: true)
        case .likeness: compare(a.likenessScore, b.likenessScore, ascending: true)
        case .rating: compare(a.review.rating == 0 ? nil : Double(a.review.rating),
                              b.review.rating == 0 ? nil : Double(b.review.rating), ascending: false)
        case .name:
            switch a.filename.localizedStandardCompare(b.filename) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: nil
            }
        }
        if let decided { return decided }
        return a.createdAt == b.createdAt ? a.id < b.id : a.createdAt > b.createdAt
    }
}

struct GroupNode: Identifiable, Sendable, Equatable {
    /// Path of values from the top group down, so it stays the same across reloads.
    let id: String
    let key: GroupKey
    let title: String
    let depth: Int
    let count: Int
    let children: [GroupNode]
    /// Only the deepest level holds images.
    let items: [Int64]

    var allItems: [Int64] { children.isEmpty ? items : children.flatMap(\.allItems) }
}

/// Which images were analyzed together. The library has no record of runs, only when each image was done, so a new batch
/// begins after a long enough pause. An image analyzed again belongs to its latest run only.
enum AnalysisBatches {
    static let pause = 10.0 * 60

    static func assign(_ items: inout [ImageItem]) {
        let done = items.indices.filter { items[$0].analyzedAt != nil }.sorted { items[$0].analyzedAt! < items[$1].analyzedAt! }
        var start = 0.0, end = -Double.infinity
        for index in done {
            let ended = items[index].analyzedAt!, began = ended - (items[index].analysisSeconds ?? 0)
            if began - end > pause { start = began }
            items[index].batchStart = start
            end = ended
        }
    }
}

struct ViewQuery: Sendable, Equatable {
    var scope: Scope = .smart(.all)
    var search = ""
    var groups: [GroupKey] = []
    var sort: SortOrder = .newest
    /// Only for the list of versions, which holds undecided sets otherwise.
    var showsDecidedVersions = false
    var filter = ImageFilter()
}

/// The result of filtering, sorting and grouping the library.
struct Arrangement: Sendable, Equatable {
    var groups: [GroupNode] = []
    /// Used when there is no grouping.
    var flat: [Int64] = []
    var count = 0
    var smartCounts: [SmartList: Int] = [:]
    var rootCounts: [Int64: Int] = [:]
    /// The images of each set of versions, best first, whatever this list shows.
    var versionSets: [Int64: [Int64]] = [:]
    /// What the filter offers, from the whole library.
    var families: [String] = []
    var issueKinds: [String] = []

    var order: [Int64] { groups.isEmpty ? flat : groups.flatMap(\.allItems) }

    static func make(items: [ImageItem], query: ViewQuery, line: QueueLine = QueueLine()) -> Arrangement {
        var items = items
        if query.groups.contains(.batch) { AnalysisBatches.assign(&items) }  // from all images, so filtering never splits one
        var result = Arrangement()
        result.versionSets = VersionSets.assign(&items)
        let isVersions = query.scope == .smart(.versions)
        var found: Set<Int64> = []  // a search for one version shows its whole set
        let search = SearchText(query.search)
        var matching: [Int] = []
        var families: Set<String> = [], kinds: Set<String> = []
        for (index, item) in items.enumerated() {
            if SmartList.all.contains(item) { families.insert(item.family ?? "") }
            kinds.formUnion(item.issueKinds)
            for list in SmartList.allCases where list.contains(item) { result.smartCounts[list, default: 0] += 1 }
            if SmartList.all.contains(item) { result.rootCounts[item.rootID, default: 0] += 1 }
            let isInScope = query.scope.contains(item) || isVersions && query.showsDecidedVersions && item.versionSet != nil
            if isInScope && search.matches(item) && query.filter.matches(item) { if isVersions { found.insert(item.versionSet!) } else { matching.append(index) } }
        }
        result.families = families.sorted { $0.isEmpty ? false : $1.isEmpty ? true : $0.localizedStandardCompare($1) == .orderedAscending }
        result.issueKinds = kinds.sorted()
        if query.scope == .queue {
            let place = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            var seen: Set<Int64> = []  // graded again counts once, where it comes first
            result.groups = line.parts.compactMap { part in
                let ids = part.items.filter { id in place[id].map { search.matches(items[$0]) && query.filter.matches(items[$0]) } == true && seen.insert(id).inserted }
                return ids.isEmpty ? nil : GroupNode(id: "\u{1F}queue=\(part.id)", key: .queue, title: part.title, depth: 0, count: ids.count, children: [], items: ids)
            }
            result.count = seen.count
            return result
        }
        if isVersions { matching = items.indices.filter { items[$0].versionSet.map(found.contains) ?? false } }
        matching.sort { query.sort.areInOrder(items[$0], items[$1]) }
        result.count = matching.count
        if query.groups.isEmpty {
            result.flat = matching.map { items[$0].id }
        } else {
            result.groups = group(matching, items, by: query.groups[...], oldestBatchFirst: query.sort == .analyzedOldest, parent: "", depth: 0)
        }
        return result
    }

    private static func group(_ indices: [Int], _ items: [ImageItem], by keys: ArraySlice<GroupKey>, oldestBatchFirst: Bool,
                              parent: String, depth: Int) -> [GroupNode] {
        guard let key = keys.first else { return [] }
        var buckets: [String?: [Int]] = [:]
        for index in indices { buckets[key.value(for: items[index]), default: []].append(index) }

        var first: [String: Int] = [:]
        if key == .versions {
            for (place, index) in indices.enumerated() { if let set = key.value(for: items[index]), first[set] == nil { first[set] = place } }
            for set in first.keys { buckets[set]?.sort { VersionSets.isBetter(items[$0], items[$1]) } }
        }

        struct Bucket { let value: String?; let title: String; let members: [Int] }
        let named = buckets.map { value, members in
            Bucket(value: value, title: value.map { key.title(for: items[members[0]], value: $0) } ?? key.missingLabel,
                   members: members)
        }
        let ordered = named.sorted { a, b in
            guard let x = a.value, let y = b.value else { return a.value != nil && b.value == nil }
            switch key {
            case .versions:  // as the list is sorted, by the image that comes first in each set, with decided sets at the end
                let (one, two) = (items[a.members[0]].versionSetIsOpen, items[b.members[0]].versionSetIsOpen)
                return one == two ? first[x]! < first[y]! : one
            case .date, .month:
                return x > y
            case .batch:
                return (Double(x)! > Double(y)!) != oldestBatchFirst
            case .verdict:
                let order = Verdict.allCases.map(\.rawValue)
                return order.firstIndex(of: x)! < order.firstIndex(of: y)!
            default:
                let c = a.title.localizedStandardCompare(b.title)
                return c == .orderedSame ? x < y : c == .orderedAscending
            }
        }
        return ordered.map { bucket in
            let id = "\(parent)\u{1F}\(key.rawValue)=\(bucket.value ?? "\u{0}")"
            let children = group(bucket.members, items, by: keys.dropFirst(), oldestBatchFirst: oldestBatchFirst, parent: id, depth: depth + 1)
            return GroupNode(id: id, key: key, title: bucket.title, depth: depth, count: bucket.members.count,
                             children: children,
                             items: children.isEmpty ? bucket.members.map { items[$0].id } : [])
        }
    }
}

/// The grid as a list of rows, so only rows on screen are built and every row has a known place.
enum LayoutRow: Identifiable, Sendable, Equatable {
    case header(GroupNode, isCollapsed: Bool)
    case cells(id: String, items: [Int64])

    var id: String {
        switch self {
        case .header(let node, _): "h\(node.id)"
        case .cells(let id, _): id
        }
    }
}

struct GridLayout: Sendable, Equatable {
    enum Direction: Sendable { case left, right, up, down }

    private(set) var rows: [LayoutRow] = []
    /// Images in reading order, without those in collapsed groups.
    private(set) var order: [Int64] = []
    private var cellRows: [[Int64]] = []
    private var rowOf: [Int64: Int] = [:]
    private var rowIDs: [String] = []

    init() {}

    init(_ arrangement: Arrangement, columns: Int, collapsed: Set<String>) {
        let columns = max(1, columns)
        func add(_ ids: [Int64], prefix: String) {
            for start in stride(from: 0, to: ids.count, by: columns) {
                let slice = Array(ids[start..<min(start + columns, ids.count)])
                let rowID = "c\(prefix)#\(start / columns)"
                rows.append(.cells(id: rowID, items: slice))
                slice.forEach { rowOf[$0] = cellRows.count }
                cellRows.append(slice)
                rowIDs.append(rowID)
                order.append(contentsOf: slice)
            }
        }
        func add(_ node: GroupNode) {
            let isCollapsed = collapsed.contains(node.id)
            rows.append(.header(node, isCollapsed: isCollapsed))
            if isCollapsed { return }
            node.children.forEach(add)
            if node.children.isEmpty { add(node.items, prefix: node.id) }
        }
        if arrangement.groups.isEmpty {
            add(arrangement.flat, prefix: "")
        } else {
            arrangement.groups.forEach(add)
        }
    }

    func rowID(of item: Int64) -> String? { rowOf[item].map { rowIDs[$0] } }

    func move(from item: Int64?, _ direction: Direction) -> Int64? {
        guard let item, let row = rowOf[item], let column = cellRows[row].firstIndex(of: item) else { return order.first }
        switch direction {
        case .left:
            if column > 0 { return cellRows[row][column - 1] }
            return row > 0 ? cellRows[row - 1].last : item
        case .right:
            if column + 1 < cellRows[row].count { return cellRows[row][column + 1] }
            return row + 1 < cellRows.count ? cellRows[row + 1].first : item
        case .up:
            guard row > 0 else { return item }
            return cellRows[row - 1][min(column, cellRows[row - 1].count - 1)]
        case .down:
            guard row + 1 < cellRows.count else { return item }
            return cellRows[row + 1][min(column, cellRows[row + 1].count - 1)]
        }
    }

    /// Everything between two images, for Shift-click.
    func range(from a: Int64, to b: Int64) -> [Int64] {
        guard let i = order.firstIndex(of: a), let j = order.firstIndex(of: b) else { return [b] }
        return Array(order[min(i, j)...max(i, j)])
    }
}
