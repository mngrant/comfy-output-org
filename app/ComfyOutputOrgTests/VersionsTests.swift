import Foundation
import Testing
@testable import ComfyOutputOrg

struct VersionSetTests {
    private func item(_ id: Int64, _ side: Int?, set: Int64? = 1, grade: Double? = nil, _ decision: Decision = .none, status: FileStatus = .present) -> ImageItem {
        .make(id) {
            $0.width = side; $0.height = side; $0.versionSet = set; $0.grade = grade; $0.review.decision = decision; $0.status = status
            $0.createdAt = Double(id)
        }
    }

    @Test func theLargestIsKept() {
        #expect(VersionSets.keepLargest([item(1, 512), item(2, 2048), item(3, 1024)]) == [1: .reject, 2: .keep, 3: .reject])
        // The same size: the better grade, then the newer one.
        #expect(VersionSets.keepLargest([item(1, 512, grade: 90), item(2, 512, grade: 70), item(3, 512)]) == [1: .keep, 2: .reject, 3: .reject])
        #expect(VersionSets.keepLargest([item(1, 512), item(2, 512)]) == [1: .reject, 2: .keep])
    }

    @Test func earlierDecisionsStay() {
        // A rejected image is never kept, so the next largest is.
        let set = [item(1, 512), item(2, 2048, .reject), item(3, 1024)]
        #expect(VersionSets.keepLargest(set) == [1: .reject, 3: .keep])
        #expect(VersionSets.keepLargest(set, replacing: true) == [1: .reject, 2: .keep, 3: .reject])
        #expect(VersionSets.keepLargest([item(1, 512), item(2, 2048, .keep)]) == [1: .reject])
        #expect(VersionSets.keepLargest([item(1, 512, .reject), item(2, 2048, .reject)]) == [:])
    }

    @Test func anUnknownSizeIsNeverGuessed() {
        #expect(VersionSets.keepLargest([item(1, 512), item(2, nil)]) == nil)
        #expect(VersionSets.keepLargest([item(1, 512), item(2, nil, .reject)]) == [1: .keep])  // it can't be the one to keep
        #expect(VersionSets.keepLargest([item(1, 512), item(2, nil, .reject)], replacing: true) == nil)
    }

    @Test func setsAreArranged() {
        var items = [item(1, 512), item(2, 1024), item(3, 512, set: 3), item(4, 256, set: 3), item(5, 512, set: 5, .keep), item(6, 256, set: 5, .reject),
                     item(7, 512, set: 7), item(8, 512, set: 7, status: .missing), item(9, 512, set: nil)]
        items[3].prompt = "a red coat"
        items[3].finalize()
        var query = ViewQuery(scope: .smart(.versions), groups: [.versions], sort: .newest)
        var arranged = Arrangement.make(items: items, query: query)
        #expect(arranged.groups.map(\.items) == [[3, 4], [2, 1]])  // largest first inside a set, the set with the newest image first
        #expect(arranged.groups.map(\.title) == ["3.png", "2.png"])
        #expect(arranged.smartCounts[.versions] == 4 && arranged.versionSets == [1: [2, 1], 3: [3, 4], 5: [5, 6]])  // a missing file is no version
        query.showsDecidedVersions = true
        #expect(Arrangement.make(items: items, query: query).groups.map(\.items) == [[3, 4], [2, 1], [5, 6]])  // decided ones last
        query.search = "red coat"
        #expect(Arrangement.make(items: items, query: query).groups.map(\.items) == [[3, 4]])  // the whole set
        arranged = Arrangement.make(items: items, query: ViewQuery(groups: [.versions], sort: .newest))
        #expect(arranged.groups.map(\.items) == [[3, 4], [2, 1], [5, 6], [9, 7]] && arranged.groups.last?.title == "No other versions")
    }

    @Test func theQuestionSaysWhatWillHappen() {
        let text = VersionsQuestion.message([[item(1, 512), item(2, 1024)], [item(3, 512), item(4, nil)]])
        #expect(text.contains("1 image Keep and 1 Reject") && text.contains("1 set is left out"))
    }
}

@MainActor
struct VersionReviewTests {
    private func ready(_ library: TestLibrary) async throws -> AppModel {
        try library.create { db in
            for id in 1...6 { try db.addImage(Int64(id), status: id == 6 ? "cloud_only" : "present", created: 1_700_000_000 + Double(id)) }
            try db.execute("""
                UPDATE images SET width = 100 * id, height = 100 * id;
                INSERT INTO image_versions VALUES (1, 1), (2, 1), (3, 3), (4, 3);
                INSERT INTO image_looks SELECT id, 1, mtime, 'file', NULL, 1, x'' FROM images WHERE id < 5;
                """)
        }
        let model = library.model()
        await model.start()
        model.show(.smart(.versions))
        await model.settle()
        return model
    }

    @Test func oneUndoTakesAllSetsBack() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library)
        #expect(model.query.groups == [.versions] && model.arrangement.groups.map(\.items) == [[4, 3], [2, 1]])
        #expect(model.versions.notCompared == [5, 6])
        model.requestKeepLargest([3, 1])
        #expect(model.versions.request == [3, 1] && model.item(4)?.review.decision == Decision.none)  // it asks first
        model.keepLargest([3, 1])
        await model.settle()
        #expect((1...4).map { model.item($0)?.review.decision } == [.reject, .keep, .reject, .keep])
        #expect(model.arrangement.count == 0)
        model.undoReview()
        await model.finishWrites()
        await model.settle()
        #expect((1...4).allSatisfy { model.item($0)?.review.decision == Decision.none } && model.arrangement.count == 4)
        #expect(try await LibraryDatabase(path: library.database.path).items(ids: [1, 4]).allSatisfy { $0.review.isEmpty })
    }

    @Test func aSetIsDecidedAndTheNextOneFollows() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library)
        model.click(4, command: false, shift: false)
        model.requestKeepLargest(model.versionSets(of: model.reviewTargets))  // Command-K
        await model.settle()
        #expect(model.versions.request == nil && model.item(3)?.review.decision == .reject && model.cursor == 2)
        model.compareVersions(1)
        #expect(model.viewer == .compare([2, 1]))
        model.closeViewer()
        model.rejectAllVersions([1])
        await model.settle()
        #expect(model.item(1)?.review.decision == .reject && model.item(2)?.review.decision == .reject)
    }

    @Test(.timeLimit(.minutes(1))) func versionsAreFoundBesideAnotherJob() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library)
        let hold = library.folder.appending(path: "hold")
        try Data().write(to: hold)
        try library.writeEngine("""
            if [ "$CMD" = versions ]; then echo '{"event":"progress","done":1,"total":2}'; while [ -e "\(hold.path)" ]; do sleep 0.02; done
            sqlite3 "$DB" "INSERT INTO image_versions VALUES (5, 5), (6, 5)"; echo '{"event":"result","sets":3}'; exit; fi
            trap 'echo "{\\"event\\":\\"cancelled\\",\\"done\\":0}"; exit' TERM
            while true; do sleep 0.02; done
            """)
        model.analyze([1])
        model.versions.find(for: model)
        while model.versions.progress != VersionFinder.Progress(done: 1, total: 2) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.job != nil)
        try FileManager.default.removeItem(at: hold)
        while model.versions.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        await model.settle()
        #expect(model.arrangement.groups.map(\.items) == [[6, 5], [4, 3], [2, 1]] && model.job != nil && model.alert == nil)
        model.stopJob()
        while model.job != nil { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test(.timeLimit(.minutes(1))) func aSearchEndsBeforeTheAppDoes() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let model = try await ready(library)
        try library.writeEngine("""
            trap 'echo stopped >> "\(library.folder.path)/ended.txt"; echo "{\\"event\\":\\"cancelled\\"}"; exit' TERM
            while true; do sleep 0.02; done
            """)
        model.versions.find(for: model)
        while !library.text("calls.txt").contains("versions") { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        await model.prepareToQuit()
        #expect(!model.versions.isRunning && library.text("ended.txt").contains("stopped"))
    }

    @Test func aLibraryFromBeforeOpens() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { db in
            try db.addImage(1)
            try db.execute("DROP TABLE image_looks; DROP TABLE image_versions; DROP TABLE image_sheets")
        }
        let model = library.model()
        await model.start()
        #expect(model.phase == .ready && model.items.count == 1 && model.versions.notCompared == nil)
    }

    @Test func aSheetIsLinkedWithItsPicture() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { db in
            for id in 1...3 { try db.addImage(Int64(id)) }
            try db.execute("UPDATE images SET is_composite = 1 WHERE id = 2; INSERT INTO image_sheets VALUES (2, 1, 0.3, 0, 0.7, 1)")
        }
        let model = library.model()
        await model.start()
        #expect(model.item(2)?.shows == 1 && model.sheet(of: 1)?.id == 2 && model.sheet(of: 3) == nil)
        let database = try LibraryDatabase(path: library.database.path)
        #expect(await database.sheets(of: [1, 3]) == [2])
    }

    @Test func anImpossibleSizeCountsAsUnknown() {
        #expect(ImageItem.make(1) { $0.width = 4_294_967_295; $0.height = 4_294_967_295 }.pixels == nil)
        #expect(ImageItem.make(1) { $0.width = 4096; $0.height = 4096 }.pixels == 16_777_216)
    }
}
