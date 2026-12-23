import AppKit
import SwiftUI
import Testing
@testable import ComfyOutputOrg

struct LibraryPlaceTests {
    @Test func syncedAndNetworkFoldersAreRefused() {
        let home = URL(fileURLWithPath: "/Users/someone"), good = LibraryPlace.Facts()
        func problem(_ path: String, _ facts: LibraryPlace.Facts? = good, needing: Int64 = 0) -> String? {
            LibraryPlace.problem(with: URL(fileURLWithPath: path), needing: needing, home: home) { _ in facts }
        }
        func untouched(_ path: String) -> String? {
            LibraryPlace.problem(with: URL(fileURLWithPath: path), home: home) { _ in Issue.record("looked inside \(path)"); return nil }
        }
        #expect(untouched("/Users/someone/Library/Mobile Documents/com~apple~CloudDocs/x")?.contains("iCloud") == true)
        #expect(untouched("/Users/someone/Library/CloudStorage/Anything-x/y")?.contains("synced") == true)
        #expect(untouched("/Users/someone/Dropbox/private")?.contains("synced") == true)
        #expect(untouched("/Users/someone/OneDrive - Work")?.contains("synced") == true)
        #expect(untouched("/Users/someone/.Trash/x")?.contains("Trash") == true)
        #expect(untouched("/Volumes/A/Library.sparsebundle/bands")?.contains("disk image") == true)
        #expect(problem("/Users/someone/Documents", .init(isInCloud: true))?.contains("iCloud") == true)
        #expect(problem("/Volumes/Share", .init(isLocal: false))?.contains("network") == true)
        #expect(problem("/Volumes/Disc", .init(isWritable: false))?.contains("save") == true)
        #expect(problem("/Volumes/Drive/a", .init(markers: [".stfolder"]))?.contains("synced") == true)
        #expect(problem("/Volumes/Small", .init(free: 10), needing: 1000)?.contains("space") == true)
        #expect(problem("/Volumes/Gone", nil)?.contains("open that first") == true)
        #expect(problem("/Volumes/Drive/Private", .init(free: 2000), needing: 1000) == nil)
        #expect(problem("/Users/someone/Boxes") == nil)
    }

    @Test func readsFactsOfARealFolder() throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let facts = try #require(LibraryPlace.facts(library.folder))
        #expect(facts.isLocal && facts.isWritable && !facts.isInCloud && facts.markers.isEmpty && facts.free ?? 0 > 0)
        try Data().write(to: library.folder.appending(path: ".stfolder"))
        #expect(LibraryPlace.facts(library.engine)?.markers == [".stfolder"])
        #expect(LibraryPlace.facts(library.folder.appending(path: "none")) == nil)
    }

    @Test func missingDrivesAreNamed() {
        #expect(LibraryPlace.missingDrive(of: "/Volumes/Backup/a/b") { _ in false } == "Backup")
        #expect(LibraryPlace.missingDrive(of: "/Volumes/Backup/a/b") { _ in true } == nil)
        #expect(LibraryPlace.missingDrive(of: "/Users/someone/b") { _ in false } == nil)
    }

    /// Lays the screens out without drawing them.
    @MainActor @Test func screensCanBeShown() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { try $0.addImage(1) }
        let model = library.model()
        await model.start()
        model.librarySummary = LibrarySummary(title: "Done", lines: ["One"], kept: ["a.json: Kept"])
        func show(_ view: some View) -> CGSize {
            let host = NSHostingView(rootView: view.environment(model))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize
        }
        #expect(show(LibrarySettings()).width >= 0 && show(LibraryMovingView()).height > 0)
        #expect(show(EncryptLibrarySheet()) == CGSize(width: 560, height: 560))
        for isHome in [true, false] { #expect(show(LibraryMoveSheet(isHome: isHome)) == CGSize(width: 540, height: 440)) }
        for problem in [LibraryProblem.locked, .driveMissing("Backup"), .notFound("/x"), .notALibrary, .oldImage("/x.sparsebundle"), .damaged, .failed("x")] {
            #expect(show(LibraryAwayView(problem: problem)).height > 0 && !LibraryAwayView.explain(problem).text.isEmpty)
        }
    }
}

/// The app and the real engine, in temporary folders with made-up data. The Trash is a folder too.
@MainActor
final class Scene {
    let library: TestLibrary
    let base: URL
    let defaults = MemoryDefaults()
    let ring = MemoryKeyRing()
    var models: [AppModel] = []
    var home: URL { base.appending(path: "home") }
    /// Stands in for a drive: pulling it out renames it.
    var drive: URL { base.appending(path: "Drive") }
    var pictures: URL { base.appending(path: "pictures") }
    var bin: URL { base.appending(path: "bin") }

    init() throws {
        library = try TestLibrary()
        base = URL(fileURLWithPath: try #require(realpath(library.folder.path, nil).map { String(cString: $0) }))
        for folder in [bin, drive, pictures] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defaults.set(try #require(RealEngineTests.engine).path, forKey: EngineLocation.defaultsKey)
    }

    func pullDrive() throws { try FileManager.default.moveItem(at: drive, to: base.appending(path: "Pulled")) }
    func connectDrive() throws { try FileManager.default.moveItem(at: base.appending(path: "Pulled"), to: drive) }

    func model() -> AppModel {
        let model = AppModel(location: LibraryLocation(environment: ["IMAGEORG_HOME": home.path]), defaults: defaults, keys: MemoryKeyStore(), libraryKeys: ring.store)
        model.backgroundDelay = .seconds(600)  // so nothing rewrites a sidecar in the middle of a test
        model.store.moveToTrash = { [bin] in try FileManager.default.moveItem(at: $0, to: bin.appending(path: "\($0.lastPathComponent) \(UUID().uuidString)")) }
        models.append(model)
        return model
    }

    /// Three images, one with a source photo, a review and a note.
    func fill(_ model: AppModel, sidecars: Bool = false) async throws {
        for n in 1...3 { try Synthetic.write(pictures.appending(path: "synthetic-\(n).png"), width: 60 + n * 10) }
        await model.start()
        try #require(model.phase == .ready)
        if sidecars { model.setSetting("sidecar_location", "beside") }
        await model.index([pictures.path])
        try #require(model.items.count == 3, "\(model.alert?.text ?? "")")
        let first = try id(model, 1)
        let connection = try SQLiteConnection(path: model.location.database.path)
        let sources = model.location.library.appending(path: "sources")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try Synthetic.write(sources.appending(path: "abc.png"))
        try connection.run("INSERT INTO image_sources (image_id, role, filename, resolved_path, sha256, match_status) VALUES (?, 'face', 'face.png', ?, 'abc', 'found')",
                           [.int(first), .text(sources.appending(path: "abc.png").path)])
        connection.close()
        model.review(ReviewChange(decision: .keep, rating: 4, notes: .some("Private note")), for: [first], named: "Keep")
        await model.finishWrites()
        if sidecars {
            model.writeSidecars(nil)
            while model.job == nil { await Task.yield() }
            while model.job != nil { try await Task.sleep(for: .milliseconds(20)) }
            while model.backgroundTask != nil { try await Task.sleep(for: .milliseconds(20)) }
        }
    }

    func id(_ model: AppModel, _ n: Int) throws -> Int64 { try #require(model.items.first { $0.filename == "synthetic-\(n).png" }).id }
    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    func names(_ folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }
    func sidecar(_ n: Int) -> URL { pictures.appending(path: "synthetic-\(n).png.imageorg.json") }

    /// The review, the images and the source photo are all there, in `folder`.
    func expectComplete(_ model: AppModel, in folder: URL, _ comment: Comment? = nil) throws {
        try #require(model.phase == .ready, comment)
        #expect(model.location.library.path == folder.path && model.store.isMoved == (folder.path != home.path), comment)
        #expect(model.items.count == 3, comment)
        #expect(model.item(try id(model, 1))?.review == Review(decision: .keep, rating: 4, notes: "Private note"), comment)
        let connection = try SQLiteConnection(path: model.location.database.path, key: model.seal?.database)
        defer { connection.close() }
        let photos = try connection.query("SELECT resolved_path FROM image_sources") { $0.text(0) ?? "" }
        #expect(photos.count == 1 && photos.allSatisfy(FileManager.default.fileExists(atPath:)), comment)
        let photo = URL(fileURLWithPath: try #require(photos.first))
        #expect(photo.deletingLastPathComponent().path == folder.appending(path: "sources").path, comment)
        if let seal = model.seal {
            #expect(try seal.open(Data(contentsOf: photo), name: photo.lastPathComponent).starts(with: Data([0x89, 0x50, 0x4E, 0x47])), comment)
        } else {
            #expect(photo.lastPathComponent == "abc.png", comment)
        }
        #expect(try !names(folder).contains { $0.hasPrefix("comfy-setup") } && !exists(home.appending(path: "library-setup.json")), comment)
    }

    /// Runs the engine as someone would in Terminal.
    func engineAlone(_ arguments: [String]) async -> String {
        do {
            for try await _ in try await EngineClient().run(arguments, executable: EngineLocation.executable(in: RealEngineTests.engine!), environment: ["IMAGEORG_HOME": home.path]) {}
            return "ok"
        } catch { return AppModel.plain(error) }
    }

    func end() {
        for model in models {
            model.libraryWatch?.cancel()
            model.database = nil
        }
        library.remove()
    }
}

/// Like a crash: the app stops here for good, and nothing is tidied up.
@MainActor func crash(_ model: AppModel) async throws {
    model.store.lock = nil
    model.database = nil
    model.libraryHold?.close()  // macOS does this when a program ends
    while true { try? await Task.sleep(for: .seconds(1000)) }
}

@MainActor @Suite(.enabled(if: RealEngineTests.engine != nil))
struct LibraryMoveTests {
    private struct Broken: Error {}
    private static let name = LibraryStore.folderName

    private func scene(_ body: (Scene) async throws -> Void) async throws {
        let scene = try Scene()
        defer { scene.end() }
        try await body(scene)
    }

    @Test(.timeLimit(.minutes(2))) func thereAndBackAgain() async throws {
        try await scene { s in
            let model = s.model(), place = s.drive.appending(path: Self.name)
            try await s.fill(model, sidecars: true)
            #expect(await model.countSidecars() == 3)
            // One sidecar says something the library doesn't.
            let edited = try String(contentsOf: s.sidecar(1), encoding: .utf8).replacingOccurrences(of: "Private note", with: "Only written here")
            try Data(edited.utf8).write(to: s.sidecar(1))
            model.borrowed = ["/cloud/secret name.png": "stamp"]
            model.organizeChoice = .init(template: "Secret/{date}", destination: "/Pictures/Secret")

            await model.moveLibrary(LibraryMove(folder: s.drive, trashesOld: true, trashesSidecars: true))
            let summary = try #require(model.librarySummary)
            try s.expectComplete(model, in: place, "\(summary)")
            #expect(!s.exists(s.home.appending(path: "library.sqlite")) && !s.exists(s.home.appending(path: "sources")) && model.job == nil)
            let trashed = s.bin.appending(path: try #require(try s.names(s.bin).first))
            #expect(try s.names(s.bin).count == 1 && s.exists(trashed.appending(path: "library.sqlite")) && s.exists(trashed.appending(path: "sources/abc.png")))
            #expect(s.exists(s.sidecar(1)) && !s.exists(s.sidecar(2)) && !s.exists(s.sidecar(3)))
            #expect(summary.kept.count == 1 && summary.kept[0].contains("notes") && summary.lines.contains { $0.contains("Empty the Trash") }, "\(summary)")
            #expect(model.setting("sidecar_location") == "off" && model.store.leftovers.isEmpty)
            // What names images or people went along.
            #expect(!s.defaults.stored.contains("secret name") && !s.defaults.stored.contains("Secret"))
            #expect(model.borrowed.count == 1 && model.organizeChoice.destination == "/Pictures/Secret")

            // The ordinary jobs work there, and their files stay there.
            model.borrowed = [:]
            #expect(model.workFolder.path.hasPrefix(place.path))
            #expect(try await model.makePlan(template: "All", destination: s.pictures.path, ids: model.items.map(\.id)).get().moves.count == 3)
            model.review(ReviewChange(rating: 2), for: [try s.id(model, 2)], named: "Rating")
            #expect(await s.engineAlone(["regrade"]) == "ok")  // the engine finds it by itself

            // Quit, open again, and move it once more.
            await model.prepareToQuit()
            #expect(model.database == nil)
            model.store.lock = nil
            let second = s.model(), other = s.base.appending(path: "Other")
            await second.start()
            try s.expectComplete(second, in: place)
            #expect(second.item(try s.id(second, 2))?.review.rating == 2)
            try FileManager.default.createDirectory(at: other.appending(path: Self.name), withIntermediateDirectories: true)  // the name is taken
            await second.moveLibrary(LibraryMove(folder: other, trashesOld: true))
            try s.expectComplete(second, in: other.appending(path: "\(Self.name) 2"), "\(String(describing: second.librarySummary))")
            #expect(!s.exists(place) && second.librarySummary?.kept == [])
            #expect(second.moveProblem(other, needing: 0)?.contains("already") == true)

            // And back. A library that turned up there meanwhile is set aside, not replaced.
            try Data("someone else's".utf8).write(to: s.home.appending(path: "library.sqlite"))
            await second.moveLibrary(LibraryMove(trashesOld: false))
            try s.expectComplete(second, in: s.home, "\(String(describing: second.librarySummary))")
            #expect(!s.exists(s.home.appending(path: "library.json")) && s.exists(other.appending(path: "\(Self.name) 2/library.sqlite")))
            let aside = try s.names(s.home).filter { $0.hasPrefix("Earlier Library") }
            #expect(aside.count == 1 && (try? String(contentsOf: s.home.appending(path: "\(aside[0])/library.sqlite"), encoding: .utf8)) == "someone else's")
            #expect(second.organizeChoice.destination == "/Pictures/Secret")
        }
    }

    @Test(.timeLimit(.minutes(2))) func previewsMoveAlongAndLeaveWithTheirImage() async throws {
        try await scene { s in
            let model = s.model(), place = s.drive.appending(path: Self.name)
            @MainActor func files(_ folder: URL) -> [String] { ((try? s.names(folder.appending(path: PreviewStore.folderName))) ?? []).sorted() }
            @MainActor func look(_ n: Int) async throws {
                let item = try #require(model.item(try s.id(model, n)))
                await model.previews.make(item.id, path: item.path, status: item.status, version: item.modifiedAt)
            }
            try await s.fill(model)
            for n in 1...3 { try await look(n) }
            let made = files(s.home)
            #expect(made.count == 3)
            // One can't be read. It is only a preview, so the move goes on without it.
            #expect(chmod(s.home.appending(path: "\(PreviewStore.folderName)/\(made[2])").path, 0) == 0)

            await model.moveLibrary(LibraryMove(folder: s.drive, trashesOld: true))
            try s.expectComplete(model, in: place, "\(String(describing: model.librarySummary))")
            #expect(files(place) == Array(made.prefix(2)) && files(s.home).isEmpty)
            #expect(await model.previews.status.count == 2)
            for n in 1...3 { try await look(n) }
            #expect(files(place) == made && files(s.home).isEmpty)

            // An image in the Trash keeps no preview, and gets one again after Undo.
            let id = try s.id(model, 2)
            model.review(ReviewChange(decision: .reject), for: [id], named: "Reject")
            await model.finishWrites()
            let connection = try SQLiteConnection(path: model.location.database.path)
            try connection.run("UPDATE images SET status = 'trashed' WHERE id = ?", [.int(id)])
            await model.reload()
            #expect(files(place).count == 2 && !files(place).contains { $0.hasPrefix("\(id)-") })
            try connection.run("UPDATE images SET status = 'present' WHERE id = ?", [.int(id)])
            connection.close()
            await model.reload()
            try await look(2)
            #expect(files(place) == made)

            // Off means no new ones. Clear removes the rest.
            model.setSetting("app_keep_previews", "0")
            await model.finishWrites()
            await model.previews.clear()
            try await look(1)
            #expect(!s.exists(place.appending(path: PreviewStore.folderName)))
            await model.reload()
            try await look(1)
            #expect(files(place).isEmpty)

            // And back home, with some.
            model.setSetting("app_keep_previews", "1")
            await model.finishWrites()
            try await look(1)
            await model.moveLibrary(LibraryMove(trashesOld: true))
            try s.expectComplete(model, in: s.home, "\(String(describing: model.librarySummary))")
            #expect(files(s.home).count == 1 && !s.exists(place))
        }
    }

    /// Everything before the switch leaves the old library in use, whether that step fails or the app dies there.
    @Test(.timeLimit(.minutes(2)), arguments: [LibraryStore.Step.created, .copied, .checked, .placed], [false, true])
    func interruptedMove(at step: LibraryStore.Step, byCrash: Bool) async throws {
        try await scene { s in
            var model = s.model()
            try await s.fill(model)
            // Out of the usual place, on to another folder, and back again.
            for (from, to) in [(s.home, s.drive), (s.drive.appending(path: Self.name), s.base), (s.drive.appending(path: Self.name), nil)] as [(URL, URL?)] {
                if from != s.home, !model.store.isMoved {
                    await model.moveLibrary(LibraryMove(folder: s.drive, trashesOld: true))
                    try s.expectComplete(model, in: from)
                }
                let trashed = try s.names(s.bin).count
                try await interrupt(model, at: step, byCrash: byCrash, LibraryMove(folder: to, trashesOld: true, trashesSidecars: true))
                if byCrash {
                    model = s.model()
                    await model.start()
                } else {
                    #expect(model.librarySummary?.isProblem == true && model.job == nil)
                }
                model.store.reached = { _ in }
                try s.expectComplete(model, in: from, "\(from.lastPathComponent)")
                #expect(try s.names(s.bin).count == trashed)
                let left = try s.names(s.home) + s.names(s.base) + s.names(s.drive).filter { _ in from == s.home }
                #expect(!left.contains { $0.hasPrefix(Self.name) }, "\(left)")
                if from != s.home { #expect(try !s.names(s.home).contains("library.sqlite") && !s.names(s.home).contains("sources")) }
            }
        }
    }

    private func interrupt(_ model: AppModel, at step: LibraryStore.Step, byCrash: Bool, _ move: LibraryMove) async throws {
        var isThere = false
        model.store.reached = { now in
            guard now == step else { return }
            isThere = true
            if byCrash { try await crash(model) }
            throw Broken()
        }
        let run = Task { await model.moveLibrary(move) }
        while !isThere { try await Task.sleep(for: .milliseconds(20)); if model.librarySummary?.isProblem == true, !isThere { break } }
        #expect(isThere, "never reached \(step): \(String(describing: model.librarySummary))")
        if !byCrash { await run.value } else { try await Task.sleep(for: .milliseconds(50)) }
    }

    @Test(.timeLimit(.minutes(2))) func crashRightAfterTheSwitchKeepsTheNewLibrary() async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model)
            try await interrupt(model, at: .switched, byCrash: true, LibraryMove(folder: s.drive, trashesOld: true))
            let after = s.model()
            await after.start()
            try s.expectComplete(after, in: s.drive.appending(path: Self.name))
            // The cleanup didn't run, and is still offered.
            #expect(s.exists(s.home.appending(path: "library.sqlite")) && after.store.leftovers.count == 1)
            await after.cleanUpLibrary(old: true, sidecars: false)
            #expect(!s.exists(s.home.appending(path: "library.sqlite")) && after.store.leftovers.isEmpty && after.librarySummary?.kept == [])
        }
    }

    @Test(.timeLimit(.minutes(2))) func whatCannotBeTrustedIsNotUsed() async throws {
        try await scene { s in
            let model = s.model(), move = LibraryMove(folder: s.drive, trashesOld: true)
            try await s.fill(model)
            @MainActor func expectRefused(_ words: String) throws {
                #expect(model.librarySummary?.lines.contains { $0.contains(words) } == true, "\(String(describing: model.librarySummary))")
                try s.expectComplete(model, in: s.home)
                #expect(try s.names(s.drive) == [] && s.names(s.bin) == [])
            }
            // Something else tries to save to the library after it was copied, and can't.
            let file = s.home.appending(path: "library.sqlite").path
            var result = ""
            model.store.reached = {
                guard $0 == .checked else { return }
                do { try SQLiteConnection(path: file).run("UPDATE reviews SET reviewed_at = 5"); result = "saved" } catch { result = AppModel.plain(error) }
                throw LibraryStore.MoveFailure(text: "Tried it.")
            }
            await model.moveLibrary(move)
            try expectRefused("Tried it.")
            #expect(result.contains("busy"))
            // Something else is in the middle of saving.
            model.store.reached = { _ in }
            let other = try SQLiteConnection(path: file)
            try other.execute("BEGIN IMMEDIATE")
            await model.moveLibrary(move)
            other.close()
            try expectRefused("busy")
            // The copy is damaged on its way.
            model.store.reached = { [drive = s.drive] in
                guard $0 == .copied, let folder = try FileManager.default.contentsOfDirectory(atPath: drive.path).first else { return }
                try SQLiteConnection(path: drive.appending(path: "\(folder)/library.sqlite").path).run("UPDATE reviews SET notes = 'x'")
            }
            await model.moveLibrary(move)
            try expectRefused("doesn't match")
            // Stopped by the user.
            model.store.reached = { if $0 == .created { model.stopJob() } }
            await model.moveLibrary(move)
            #expect(model.librarySummary?.title == "Stopped")
            try s.expectComplete(model, in: s.home)
            // Places that don't work.
            model.store.reached = { _ in }
            for (folder, words) in [(s.home, "belongs to the app"), (s.home.appending(path: "sources"), "belongs to the app"), (s.base.appending(path: "None"), "can’t be found")] {
                await model.moveLibrary(LibraryMove(folder: folder))
                try expectRefused(words)
            }
            // Another copy of the app.
            model.store.lock = nil
            let second = s.model()
            await second.start()
            await model.moveLibrary(move)
            try expectRefused("Another copy")
        }
    }

    @Test(.timeLimit(.minutes(2))) func anOldCopyThatChangedLaterStaysAndSoDoOtherFiles() async throws {
        try await scene { s in
            let model = s.model(), first = s.drive.appending(path: Self.name)
            try await s.fill(model, sidecars: true)
            await model.moveLibrary(LibraryMove(folder: s.drive))
            try s.expectComplete(model, in: first)
            #expect(s.exists(s.home.appending(path: "library.sqlite")) && s.exists(s.sidecar(1)) && model.setting("sidecar_location") == "beside")
            let old = try SQLiteConnection(path: s.home.appending(path: "library.sqlite").path)
            try old.run("INSERT INTO settings VALUES ('new', 'thing')")
            old.close()
            await model.cleanUpLibrary(old: true, sidecars: true)
            #expect(s.exists(s.home.appending(path: "library.sqlite")) && model.librarySummary?.kept.count == 1)
            #expect(!s.exists(s.sidecar(1)) && model.setting("sidecar_location") == "off")
            // The user keeps something of their own in the library's folder.
            try Data("mine".utf8).write(to: first.appending(path: "mine.txt"))
            await model.moveLibrary(LibraryMove(folder: s.base, trashesOld: true))
            try s.expectComplete(model, in: s.base.appending(path: Self.name))
            #expect(try s.names(first) == ["mine.txt"])
        }
    }

    @Test(.timeLimit(.minutes(2))) func aPulledDriveIsNoticedAndNothingIsCreated() async throws {
        try await scene { s in
            let model = s.model(), place = s.drive.appending(path: Self.name)
            try await s.fill(model)
            await model.moveLibrary(LibraryMove(folder: s.drive, trashesOld: true))
            await model.checkLibraryIsThere()
            try s.expectComplete(model, in: place)
            try s.pullDrive()
            await model.checkLibraryIsThere()
            #expect(model.phase == .away(.notFound(place.path)))  // a drive under /Volumes would be named
            await model.start()
            #expect(model.phase == .away(.notFound(place.path)))
            #expect(await s.engineAlone(["init"]).contains("isn't open"))
            #expect(!s.exists(s.home.appending(path: "library.sqlite")) && !s.exists(s.drive))
            // Another library in its place isn't taken for it.
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            try s.library.create(at: place.appending(path: "library.sqlite"))
            await model.start()
            #expect(model.phase == .away(.notFound(place.path)))
            try FileManager.default.removeItem(at: s.drive)
            try s.connectDrive()
            await model.start()
            try s.expectComplete(model, in: place)
        }
    }

    @Test(.timeLimit(.minutes(2))) func anotherLibraryCanBeOpenedAndLeft() async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model)
            await model.moveLibrary(LibraryMove(folder: s.drive, trashesOld: true))
            // The folder got another name while the app was closed.
            await model.prepareToQuit()
            let renamed = s.base.appending(path: "Renamed")
            try FileManager.default.moveItem(at: s.drive, to: renamed)
            await model.start()
            guard case .away = model.phase else { Issue.record("wrong: \(model.phase)"); return }
            #expect(await model.openLibrary(s.pictures) == .notALibrary)
            guard case .away = model.phase else { Issue.record("wrong: \(model.phase)"); return }
            #expect(await model.openLibrary(renamed) == nil)  // the folder around it is fine too
            try s.expectComplete(model, in: renamed.appending(path: Self.name))

            // A new one in the usual place, and back. A bad choice changes nothing.
            #expect(await model.openLibrary(nil) == nil)
            #expect(model.phase == .ready && model.items.isEmpty && !model.store.isMoved)
            #expect(await model.openLibrary(s.pictures) == .notALibrary)
            #expect(model.phase == .ready && !model.store.isMoved)
            try FileManager.default.removeItem(at: renamed.appending(path: "\(Self.name)/library-id"))  // as if copied by hand
            #expect(await model.openLibrary(renamed.appending(path: Self.name)) == nil)
            try s.expectComplete(model, in: renamed.appending(path: Self.name))
            #expect(await model.openLibrary(s.home) == nil)
            #expect(!model.store.isMoved && model.items.isEmpty)
        }
    }

    @Test(arguments: ["", "{", "[]", #"{"version":2}"#, #"{"version":1,"id":"a","container":"/x.sparsebundle"}"#, #"{"version":9}"#])
    func aRecordThatCannotBeReadIsNotTheUsualPlace(_ text: String) async throws {
        try await scene { s in
            try FileManager.default.createDirectory(at: s.home, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: s.home.appending(path: "library.json"))
            let model = s.model()
            await model.start()
            guard case .away(let problem) = model.phase else { Issue.record("wrong: \(model.phase)"); return }
            #expect(text.contains("container") ? problem == .oldImage("/x.sparsebundle") : text.contains("9") ? problem != .damaged : problem == .damaged)
            #expect(!s.exists(s.home.appending(path: "library.sqlite")))
        }
    }

    /// The analysis is a stand-in that takes its time, so no vision model runs.
    @Test(.timeLimit(.minutes(2))) func aRunningJobIsStoppedFirstAndQuitWaits() async throws {
        try await scene { s in
            let model = s.model(), ended = s.base.appending(path: "ended")
            try await s.fill(model)
            let real = model.engineDirectory
            try s.library.writeEngine("""
                trap 'echo "{\\"event\\":\\"cancelled\\",\\"done\\":0}"; touch "\(ended.path)"; exit 0' TERM
                echo '{"event":"start","total":3}'
                while true; do sleep 0.1; done
                """)
            @MainActor func analyze() async throws {
                model.engineDirectory = s.library.engine
                model.analyze(model.items.map(\.id), again: true)
                while model.job?.total == nil { try await Task.sleep(for: .milliseconds(20)) }
                model.engineDirectory = real
            }
            try await analyze()
            await model.moveLibrary(LibraryMove(folder: s.drive, trashesOld: true, stopsJob: true))
            #expect(s.exists(ended))
            try s.expectComplete(model, in: s.drive.appending(path: Self.name), "\(String(describing: model.librarySummary))")
            try FileManager.default.removeItem(at: ended)
            try await analyze()
            await model.prepareToQuit()
            #expect(s.exists(ended) && model.database == nil)
        }
    }

    /// The case this is for: an encrypted disk image that the user made and opened. Also plain ones, and drives formatted for other systems.
    @Test(.timeLimit(.minutes(2)), arguments: ["APFS", "ExFAT"], [true, false]) func worksOnARealDiskImage(format: String, encrypted: Bool) async throws {
        try await scene { s in
            let image = s.base.appending(path: "user.dmg"), volume = s.drive
            func hdiutil(_ arguments: [String]) async throws -> Int32 {
                try await Task.detached {
                    let process = Process(), input = Pipe()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                    process.arguments = arguments
                    process.standardInput = input
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    try process.run()
                    try input.fileHandleForWriting.write(contentsOf: Data("made up".utf8))
                    try input.fileHandleForWriting.close()
                    process.waitUntilExit()
                    return process.terminationStatus
                }.value
            }
            let attach = ["attach", image.path, "-nobrowse", "-mountpoint", volume.path] + (encrypted ? ["-stdinpass"] : [])
            try #require(try await hdiutil(["create", image.path, "-size", "300m", "-fs", format, "-volname", "Private"] + (encrypted ? ["-encryption", "AES-256", "-stdinpass"] : [])) == 0)
            try #require(try await hdiutil(attach) == 0)
            do {
                let model = s.model(), place = volume.appending(path: Self.name)
                try await s.fill(model, sidecars: true)
                #expect(!model.isLibraryEncrypted && s.exists(s.sidecar(2)))
                await model.moveLibrary(LibraryMove(folder: volume, trashesOld: true))
                try s.expectComplete(model, in: place, "\(String(describing: model.librarySummary))")
                // Plain text isn't written beside an encrypted library, by the app or the engine. What is there stays until asked.
                #expect(model.isLibraryEncrypted == encrypted && model.setting("sidecar_location") == (encrypted ? "off" : "beside"))
                #expect(s.exists(s.sidecar(1)) && s.exists(s.sidecar(2)))
                try FileManager.default.removeItem(at: s.sidecar(2))
                #expect(await s.engineAlone(["sidecars", "--all"]) == "ok")
                #expect(s.exists(s.sidecar(2)) == !encrypted)
                model.review(ReviewChange(rating: 1), for: [try s.id(model, 3)], named: "Rating")
                #expect(await s.engineAlone(["regrade"]) == "ok")
                // After quitting it can be ejected at once, without force.
                await model.prepareToQuit()
                #expect(try await hdiutil(["detach", volume.path]) == 0)
                await model.start()
                guard case .away = model.phase else { Issue.record("wrong: \(model.phase)"); return }
                #expect(!s.exists(place))
                try #require(try await hdiutil(attach) == 0)
                await model.start()
                try s.expectComplete(model, in: place)
                #expect(model.item(try s.id(model, 3))?.review.rating == 1)
                await model.moveLibrary(LibraryMove(trashesOld: false))
                try s.expectComplete(model, in: s.home, "\(String(describing: model.librarySummary))")
                #expect(!model.isLibraryEncrypted && model.setting("sidecar_location") == (encrypted ? "off" : "beside"))  // never turned on again by itself
            } catch {
                _ = try? await hdiutil(["detach", volume.path, "-force"])
                throw error
            }
            #expect(try await hdiutil(["detach", volume.path]) == 0)
        }
    }
}
