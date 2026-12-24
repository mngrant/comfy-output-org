import Foundation
import Testing
@testable import ComfyOutputOrg

struct DatabaseTests {
    @Test func loadsRowsWithAnalysisReviewAndLoras() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { db in
            try db.addImage(1, model: "Flux 2", subject: "Ana", prompt: "a red coat", likenessTransfer: true)
            try db.addImage(2, status: "cloud_only")
            try db.addImage(3, status: "trashed")
            try db.addAnalysis(1, grade: 42, letter: "F", verdict: "fail", likeness: "fail", summary: "Bad hands")
            try db.addIssue(1, severity: 2)
            try db.addIssue(1, severity: 5, box: (0.1, 0.2, 0.3, 0.4))
            try db.execute("""
                INSERT INTO image_models VALUES (1, 'lora', 'b', 0.8), (1, 'lora', 'a', 1), (1, 'vae', 'v', NULL);
                INSERT INTO image_sources (id, image_id, role, filename, resolved_path, match_status)
                  VALUES (5, 1, 'body', 'body.png', '/b', 'found'), (6, 1, 'face', 'face.png', '/f', 'found');
                INSERT INTO reviews VALUES (1, 'reject', 2, 'Maria', 'note', 0);
                """)
        }
        let db = try LibraryDatabase(path: library.database.path)
        let snapshot = try await db.snapshot()
        #expect(snapshot.items.map(\.id).sorted() == [1, 2])  // trashed images are left out
        let item = try #require(snapshot.items.first { $0.id == 1 })
        #expect(item.loras == ["a", "b"])
        #expect(item.issueCount == 2)
        #expect(item.grade == 42 && item.letter == "F" && item.verdict == .fail && item.likeness == .fail)
        #expect(item.effectiveSubject == "Maria")
        #expect(item.review.decision == .reject && item.review.rating == 2)
        #expect(snapshot.roots.count == 1)
        #expect(try await db.items(ids: [1]) == [item])

        let detail = try #require(try await db.detail(id: 1))
        #expect(detail.issues.map(\.severity) == [5, 2])
        #expect(detail.issues[0].box == NormalizedBox(x: 0.1, y: 0.2, width: 0.3, height: 0.4))
        #expect(detail.issues[1].box == nil)
        #expect(detail.bestSource?.id == 6)  // the face before the body
        #expect(detail.summary == "Bad hands")
    }

    @Test func sourcePhotosLeadToTheOriginalFile() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let photo = library.folder.appending(path: "Jane Doe.jpg").path, code = String(repeating: "0a", count: 32)
        try Data().write(to: URL(fileURLWithPath: photo))
        let writer = try library.create { db in
            try db.addImage(1)
            try db.execute("""
                INSERT INTO source_files VALUES ('/gone/first.jpg', 1, 1, '\(code)'), ('\(photo)', 1, 1, '\(code)');
                INSERT INTO image_sources (id, image_id, role, filename, resolved_path, sha256, match_status)
                  VALUES (1, 1, 'unknown', '\(code).jpg', '/saved/copy.jpg', '\(code)', 'found'), (2, 1, 'unknown', '\(code).png', NULL, NULL, 'missing'),
                         (3, 1, 'unknown', 'plain.png', NULL, NULL, 'missing');
                """)
        }
        let db = try LibraryDatabase(path: library.database.path)
        var sources = try #require(try await db.detail(id: 1)).sources
        #expect(sources[0].finderPath == photo && sources[0].name == "Jane Doe.jpg" && sources[0].resolvedPath == "/saved/copy.jpg")
        #expect(sources[1].finderPath == nil && sources[1].problem.contains("Comfy Cloud") && sources[2].problem.contains("plain.png"))
        try writer.execute("DROP TABLE source_files")  // a library the engine hasn't updated yet
        sources = try #require(try await db.detail(id: 1)).sources
        #expect(sources.count == 3 && sources[0].finderPath == "/saved/copy.jpg")
    }

    @Test func writesReviewsAndSettings() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { try $0.addImage(1) }
        let db = try LibraryDatabase(path: library.database.path)
        let review = Review(decision: .keep, rating: 4, subjectOverride: "O'Hara; DROP TABLE images", notes: "“quoted”")
        try await db.write([1: review])
        #expect(try await db.items().first?.review == review)
        try await db.write([1: Review()])  // an empty review leaves no row
        #expect(try await db.items().first?.review == Review())
        await #expect(throws: DatabaseError.self) { try await db.write([999: review]) }  // foreign keys are on
        try await db.writeSetting("pass_at", "85")
        try await db.writeSetting("pass_at", "90")
        #expect(try await db.settings()["pass_at"] == "90")
    }

    @Test func refusesEmptyAndNewerLibraries() throws {
        let library = try TestLibrary()
        defer { library.remove() }
        _ = try SQLiteConnection(path: library.database.path, create: true)
        #expect(throws: LibraryDatabase.OpenFailure.notInitialized) { try LibraryDatabase(path: library.database.path) }
        try library.create().execute("PRAGMA user_version = 2")
        #expect(throws: LibraryDatabase.OpenFailure.newerVersion) { try LibraryDatabase(path: library.database.path) }
    }

    @Test func latestBatchCountsImagesNotSidecars() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { db in
            try db.addImage(1)
            try db.execute("""
                INSERT INTO file_batches (id, kind, created_at, undone_at) VALUES (1, 'organize', 5, NULL), (2, 'trash', 6, 7);
                INSERT INTO file_ops (batch_id, image_id, src, dst, state) VALUES (1, 1, '/a', '/b', 'done'), (1, NULL, '/a.json', '/b.json', 'done');
                """)
        }
        let batch = try await LibraryDatabase(path: library.database.path).latestBatch()
        #expect(batch == FileBatch(id: 1, isTrash: false, createdAt: 5, count: 1))
    }
}

struct ArrangementTests {
    private let day = 86_400.0

    @Test func nestedGroupsCountAndOrder() {
        let items = [
            ImageItem.make(1) { $0.subject = "Bo"; $0.model = "Flux 2" },
            .make(2) { $0.subject = "Ana"; $0.model = "Qwen"; $0.createdAt += 2 * 86_400 },
            .make(3) { $0.subject = "Ana"; $0.model = "Flux 10" },
            .make(4) { $0.subject = "Ana"; $0.model = "Flux 2" },
            .make(5) { $0.model = "Flux 2" },
            .make(6) { $0.subject = "Zed"; $0.review.subjectOverride = "Ana"; $0.model = "Qwen" },
        ]
        let result = Arrangement.make(items: items, query: ViewQuery(groups: [.subject, .model, .date], sort: .newest))
        #expect(result.groups.map(\.title) == ["Ana", "Bo", "Unknown subject"])  // missing goes last
        #expect(result.groups.map(\.count) == [4, 1, 1])
        #expect(result.groups[0].children.map(\.title) == ["Flux 2", "Flux 10", "Qwen"])  // 2 before 10
        #expect(result.groups[0].children[2].children.map(\.items) == [[2], [6]])  // newest day first
        #expect(result.groups[0].children[2].children[0].depth == 2)
        #expect(result.order == [4, 3, 2, 6, 1, 5])
        #expect(Set(result.order).count == items.count)
    }

    @Test func groupsKeepTheirIdentityAcrossReloads() {
        let items = [ImageItem.make(1) { $0.subject = "Ana" }]
        let query = ViewQuery(groups: [.subject])
        let before = Arrangement.make(items: items, query: query).groups[0].id
        let after = Arrangement.make(items: items + [.make(2) { $0.subject = "Ana" }], query: query).groups[0].id
        #expect(before == after)
    }

    @Test func samePromptLabelCanBeTwoGroups() {
        let items = [ImageItem.make(1) { $0.promptGroup = 1; $0.promptLabel = "portrait" },
                     .make(2) { $0.promptGroup = 2; $0.promptLabel = "portrait" }]
        #expect(Arrangement.make(items: items, query: ViewQuery(groups: [.prompt])).groups.count == 2)
    }

    @Test(arguments: [(ComfyOutputOrg.SortOrder.worst, [2, 1, 4, 3]), (.best, [1, 2, 4, 3])])
    func missingGradesGoLastBothWays(order: ComfyOutputOrg.SortOrder, expected: [Int64]) {
        let items = [
            ImageItem.make(1) { $0.grade = 90 }, .make(2) { $0.grade = 10 }, .make(3), .make(4) { $0.createdAt += 5 },
        ]
        #expect(Arrangement.make(items: items, query: ViewQuery(sort: order)).flat == expected)
    }

    @Test func otherSorts() {
        let items = [
            ImageItem.make(1) { $0.filename = "img10.png"; $0.review.rating = 2; $0.likenessScore = 80 },
            .make(2) { $0.filename = "img2.png"; $0.createdAt += 9; $0.likenessScore = 20 },
            .make(3) { $0.filename = "Img3.png"; $0.createdAt += 1; $0.review.rating = 5 },
        ]
        func order(_ sort: ComfyOutputOrg.SortOrder) -> [Int64] { Arrangement.make(items: items, query: ViewQuery(sort: sort)).flat }
        #expect(order(.newest) == [2, 3, 1])
        #expect(order(.oldest) == [1, 3, 2])
        #expect(order(.name) == [2, 3, 1])
        #expect(order(.rating) == [3, 1, 2])
        #expect(order(.likeness) == [2, 1, 3])
    }

    @Test func analysisBatches() {
        func done(_ id: Int64, _ minute: Double, took seconds: Double? = 14, _ edit: (inout ImageItem) -> Void = { _ in }) -> ImageItem {
            .make(id) { $0.hasAnalysis = true; $0.analyzedAt = 1_766_000_000 + minute * 60; $0.analysisSeconds = seconds; edit(&$0) }
        }
        let items = [
            done(1, 0), done(2, 9), done(3, 18, took: nil),          // never more than ten minutes apart
            done(4, 40) { $0.subject = "Ana" }, done(5, 65, took: 20 * 60),  // slow, not a pause
            done(6, 200) { $0.analysisFailed = true }, .make(7),
        ]
        func groups(_ query: ViewQuery) -> [[Int64]] { Arrangement.make(items: items, query: query).groups.map(\.items) }
        let recent = Scope.smart(.recentlyAnalyzed)
        #expect(groups(ViewQuery(scope: recent, groups: [.batch], sort: .analyzed)) == [[6], [5, 4], [3, 2, 1]])
        #expect(groups(ViewQuery(scope: recent, groups: [.batch], sort: .analyzedOldest)) == [[1, 2, 3], [4, 5], [6]])
        #expect(groups(ViewQuery(groups: [.batch], sort: .analyzed)).last == [7])  // not analyzed, so last
        #expect(Arrangement.make(items: items, query: ViewQuery(sort: .analyzed)).flat == [6, 5, 4, 3, 2, 1, 7])
        #expect(Arrangement.make(items: items, query: ViewQuery(sort: .analyzedOldest)).flat == [1, 2, 3, 4, 5, 6, 7])
        // Searching shows part of a batch, but it stays the same batch.
        let all = Arrangement.make(items: items, query: ViewQuery(groups: [.batch], sort: .analyzed)).groups[1]
        let found = Arrangement.make(items: items, query: ViewQuery(search: "ana", groups: [.batch], sort: .analyzed)).groups
        #expect(found.map(\.id) == [all.id] && found.map(\.title) == [all.title] && found[0].items == [4])
    }

    @Test func smartListsAndCounts() {
        let items = [
            ImageItem.make(1) { $0.hasAnalysis = true; $0.grade = 90; $0.verdict = .pass; $0.likeness = .notGraded; $0.hasLikenessTransfer = true },
            .make(2) { $0.hasAnalysis = true; $0.grade = 20; $0.verdict = .fail; $0.likeness = .fail; $0.review.decision = .reject },
            .make(3) { $0.hasAnalysis = true; $0.analysisFailed = true; $0.likeness = .notGraded; $0.versionSet = 3 },
            .make(4) { $0.status = .cloudOnly; $0.review.decision = .keep },
            .make(5) { $0.status = .missing },
            .make(6) { $0.hasAnalysis = true; $0.grade = 60; $0.verdict = .review; $0.likeness = .notGraded; $0.versionSet = 3 },
        ]
        func ids(_ list: SmartList) -> [Int64] {
            Arrangement.make(items: items, query: ViewQuery(scope: .smart(list), sort: .name)).flat
        }
        #expect(ids(.all) == [1, 2, 3, 4, 6])
        #expect(ids(.recentlyAnalyzed) == [1, 2, 3, 6])
        #expect(ids(.notReviewed) == [1, 3, 6])
        #expect(ids(.passed) == [1])
        #expect(ids(.needsLook) == [6])
        #expect(ids(.failed) == [2])
        #expect(ids(.likenessFailed) == [2])
        #expect(ids(.likenessNotGraded) == [1])  // only where a face was transferred
        #expect(ids(.keep) == [4])
        #expect(ids(.reject) == [2])
        #expect(ids(.notAnalyzed) == [3])
        #expect(ids(.cloudOnly) == [4])
        #expect(ids(.missing) == [5])
        #expect(ids(.versions) == [3, 6])
        let counts = Arrangement.make(items: items, query: ViewQuery()).smartCounts
        for list in SmartList.allCases { #expect(counts[list] == ids(list).count) }
    }

    @Test func searchNeedsEveryWordAndIgnoresCase() {
        let item = ImageItem.make(1) {
            $0.prompt = "A woman in a RED coat"; $0.model = "Flux 2"; $0.loras = ["film_grain"]; $0.subject = "Zoë"
        }
        for hit in ["", "red", "flux coat", "FILM woman", "zoë", "1.png", "  red   "] { #expect(SearchText(hit).matches(item), "\(hit)") }
        for miss in ["blue", "red blue"] { #expect(!SearchText(miss).matches(item), "\(miss)") }
        var renamed = item
        renamed.review.subjectOverride = "Maria"
        #expect(SearchText("maria red").matches(renamed))
    }

    @Test func gridNavigation() {
        let items = (1...7).map { n in ImageItem.make(Int64(n)) { $0.subject = n <= 5 ? "A" : "B" } }
        let arrangement = Arrangement.make(items: items, query: ViewQuery(groups: [.subject], sort: .name))
        // A: 1 2 3 / 4 5   B: 6 7
        let layout = GridLayout(arrangement, columns: 3, collapsed: [])
        #expect(layout.move(from: 3, .right) == 4)
        #expect(layout.move(from: 4, .left) == 3)
        #expect(layout.move(from: 3, .down) == 5)
        #expect(layout.move(from: 5, .down) == 7)
        #expect(layout.move(from: 7, .down) == 7)
        #expect(layout.move(from: 1, .up) == 1)
        #expect(layout.move(from: nil, .down) == 1)
        #expect(layout.range(from: 6, to: 3) == [3, 4, 5, 6])
        #expect(layout.rows.count == 5)
        let collapsed = GridLayout(arrangement, columns: 3, collapsed: [arrangement.groups[0].id])
        #expect(collapsed.order == [6, 7])
    }

    @Test func tenThousandImagesArrangeQuickly() {
        let prompt = String(repeating: "cinematic portrait, soft light, 85mm, detailed skin ", count: 12)
        let items = (0..<10_000).map { n in
            ImageItem.make(Int64(n)) {
                $0.subject = "Subject \(n % 60)"; $0.model = "Model \(n % 9)"; $0.createdAt += Double(n) * 900
                $0.analyzedAt = 1_766_000_000 + Double(n * 7919 % 10_000) * 200
                $0.grade = n % 7 == 0 ? nil : Double(n % 101); $0.prompt = "\(prompt)\(n)"
            }
        }
        var slowest = Duration.zero
        let clock = ContinuousClock()
        for query in [ViewQuery(groups: [.subject, .model, .date], sort: .worst), ViewQuery(groups: [.batch], sort: .analyzed), ViewQuery(sort: .name),
                      ViewQuery(search: "portrait 999", groups: [.date], sort: .best)] {
            var layout = GridLayout()
            let time = clock.measure {
                let arrangement = Arrangement.make(items: items, query: query)
                layout = GridLayout(arrangement, columns: 6, collapsed: [])
            }
            #expect(!layout.order.isEmpty)
            print("10,000 images, groups \(query.groups.map(\.rawValue)), sort \(query.sort.rawValue): \(time)")
            slowest = max(slowest, time)
        }
        #expect(slowest < .seconds(1))  // debug build, so a wide margin
    }
}

struct OrganizeTests {
    @Test func readsPlanAndBuildsTrees() throws {
        let json = """
        {"version":1,"template":"{subject}","dest":"/out","moves":[
          {"image_id":1,"src":"/in/a/1.png","dst":"/out/Ana/1.png","renamed":false},
          {"image_id":2,"src":"/in/b/1.png","dst":"/out/Ana/1 (2).png","renamed":true},
          {"image_id":3,"src":"/in/b/3.png","dst":"/out/Bo/2026/3.png","renamed":false}]}
        """
        let url = URL.temporaryDirectory.appending(path: "plan-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(json.utf8).write(to: url)
        let plan = try OrganizePlan.load(url)
        #expect(plan.renamed.map(\.imageID) == [2])
        let before = try #require(FolderNode.tree(files: plan.moves.map(\.src)).first)
        #expect(before.name == "in" && before.count == 3)
        #expect(before.children?.map(\.name) == ["a", "b"])
        #expect(before.children?.map(\.count) == [1, 2])
        let after = try #require(FolderNode.tree(files: plan.moves.map(\.dst), base: plan.dest).first)
        #expect(after.id == "/out" && after.count == 3)
        #expect(after.children?.map(\.name) == ["Ana", "Bo"])
        #expect(after.children?[1].children?.first?.id == "/out/Bo/2026")
    }

    @Test func layoutsAreChecked() {
        for preset in LayoutToken.presets { #expect(LayoutToken.problem(in: preset.template) == nil) }
        #expect(LayoutToken.problem(in: "Best/{subject} {date}") == nil)
        for bad in ["", "  ", "/x", "~/x", "a//b", "a/", "../x", "{nope}", "{subject", "subject}"] {
            #expect(LayoutToken.problem(in: bad) != nil, "\(bad)")
        }
    }
}
