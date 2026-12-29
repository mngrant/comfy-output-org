import Foundation
import Testing
@testable import ComfyOutputOrg

/// The comparison of grades with what the person kept and rejected.
@MainActor
struct AccuracyTests {
    private func choices(_ count: Int, kept: Bool, grade: Double = 85, verdict: Verdict = .pass, from id: Int = 1, flaws: Set<Choice.Flaw> = []) -> [Choice] {
        (id..<id + count).map { Choice(id: Int64($0), isKept: kept, grade: grade, verdict: verdict, flaws: flaws) }
    }

    @Test func judgesACheckOnlyWithEnoughImages() {
        let hands: Set = [Choice.Flaw(kind: "Hands", detector: "vlm:hand")]
        func opinion(kept: Int, rejected: Int) -> Accuracy.Opinion? {
            Accuracy(choices(kept, kept: true, flaws: hands) + choices(rejected, kept: false, from: 500, flaws: hands)).kinds.first?.opinion
        }
        #expect(opinion(kept: 9, rejected: 0) == .tooFew)
        #expect(opinion(kept: 9, rejected: 1) == .tooStrict)
        #expect(opinion(kept: 7, rejected: 3) == .mixed)  // could well be chance
        #expect(opinion(kept: 70, rejected: 30) == .tooStrict)
        #expect(opinion(kept: 30, rejected: 70) == .useful)
        let range = Accuracy.likelyRange(7, of: 10)
        #expect(abs(range.lowerBound - 0.397) < 0.001 && abs(range.upperBound - 0.892) < 0.001)
    }

    @Test func suggestsLevelsFromTheDecisions() {
        let clear = choices(12, kept: true) + choices(12, kept: false, grade: 40, verdict: .fail, from: 100)
        #expect(Accuracy(clear).levels == Accuracy.Levels(failBelow: 41, passAt: 85))
        #expect(Accuracy(clear).agreeing == 24)
        #expect(Accuracy(Array(clear.prefix(16))).levels == nil)
        // The better the grade, the more often rejected: no level helps.
        let upsideDown = choices(12, kept: true, grade: 40, verdict: .fail) + choices(12, kept: false, from: 100)
        #expect(Accuracy(upsideDown).levels == Accuracy.Levels(failBelow: 0, passAt: nil))
        // One keep in twenty may be lost to catch the rejects above it.
        let one = choices(1, kept: true, grade: 20) + choices(19, kept: true, from: 2) + choices(8, kept: false, grade: 50, from: 100)
        #expect(Accuracy(one).levels?.failBelow == 51)
    }

    @Test func leavesOutOtherVersionsOfAKeptPicture() {
        var all = choices(1, kept: true) + choices(4, kept: false, from: 2)
        (all[0].versionSet, all[0].origin, all[0].analyzedAt) = (1, "7 a cat", 5)
        for index in 1...4 { all[index].analyzedAt = 100 }
        all[1].versionSet = 1
        all[2].origin = "7 a cat"
        all[3].versionSet = 2
        #expect(Accuracy(all).choices.map(\.id) == [1, 4, 5] && Accuracy(all).otherVersions == 2)
        // Also when the kept one was analyzed before the period.
        #expect(Accuracy(all, since: 50).choices.map(\.id) == [4, 5])
    }

    @Test func readsTheLibraryAndShowsTheImagesBehindANumber() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { db in
            for id in 1...8 {
                try db.addImage(Int64(id), status: id == 2 ? "trashed" : id == 3 ? "cloud_only" : "present", prompt: "secret words")
                if id != 8 { try db.addAnalysis(Int64(id), grade: 30, letter: "F", verdict: "fail") }
                try db.addIssue(Int64(id), severity: id == 4 ? 2 : 4)
            }
            try db.addIssue(1, severity: 3, category: "other", text: "Looks like plastic")
            try db.execute("""
                UPDATE issues SET detector = CASE category WHEN 'other' THEN 'vlm:scene' ELSE 'vlm:hand' END;
                INSERT INTO reviews (image_id, decision, reviewed_at) SELECT id, CASE WHEN id IN (2, 5) THEN 'reject' ELSE 'keep' END, 0 FROM images WHERE id != 7;
                INSERT INTO postponed (image_id, what) VALUES (6, 'hand');
                """)
        }
        let model = library.model()
        await model.start()
        await model.settle()
        // 6 still misses a check, 7 has no decision and 8 no grade.
        let accuracy = Accuracy(try await model.choices())
        #expect(accuracy.choices.map(\.id) == [1, 2, 3, 4, 5] && accuracy.choices.map(\.isHere) == [true, false, true, true, true])
        #expect(accuracy.kinds.map(\.name) == ["Hands", "Artificial look"])
        #expect(accuracy.kinds.first?.kept == [1, 3] && accuracy.kinds.first?.rejected == [2, 5])  // 4 has only a small remark
        #expect(accuracy.ids(.fail, kept: true) == [1, 3, 4] && accuracy.agreeing == 2)

        let text = accuracy.summary(period: "any time", passAt: "80", failBelow: "55")
        #expect(text.contains("Failed: kept 3, rejected 2") && text.contains("Hands, hand close-up: kept 2 of 4"))
        #expect(!text.contains("secret") && !text.contains("nowhere") && !text.contains(".png"))

        model.show(.accuracy)
        model.query.search = "nothing"
        await model.settle()
        #expect(model.arrangement.count == 0)
        model.show([1, 3], titled: "Failed, but you kept them")
        await model.settle()
        #expect(Set(model.arrangement.order) == [1, 3] && model.query.filter.summary() == "Failed, but you kept them")
        model.query.filter = ImageFilter()
        await model.settle()
        #expect(model.arrangement.count == 7)
    }
}
