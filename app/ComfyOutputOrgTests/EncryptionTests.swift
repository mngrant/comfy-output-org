import Foundation
import Testing
@testable import ComfyOutputOrg

/// Encrypting, moving and decrypting a library from start to end: the app, the real engine and real disk images,
/// in temporary folders, with made-up data and a stand-in for the Keychain. Everything opened here is closed here.
@MainActor
final class Scene {
    let library: TestLibrary
    let base: URL
    let passwords = FakePasswords()
    let defaults = MemoryDefaults()
    let password = RecoveryPassword.make()
    let tool = DiskImageTool()
    var models: [AppModel] = []
    /// Acts as an external drive. Its Trash is on it too, so tests leave nothing in the user's Trash.
    let drive: URL
    private let driveImage: URL
    var home: URL { base.appending(path: "home") }
    var pictures: URL { drive.appending(path: "pictures") }
    var bin: URL { base.appending(path: "bin") }

    init() async throws {
        library = try TestLibrary()
        base = URL(fileURLWithPath: try #require(realpath(library.folder.path, nil).map { String(cString: $0) }))
        drive = base.appending(path: "Drives/Drive")
        driveImage = base.appending(path: "drive.sparsebundle")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defaults.set(try #require(RealEngineTests.engine).path, forKey: EngineLocation.defaultsKey)
        try await tool.create(driveImage, name: "Test Drive", password: "DRIVE")
        try await connectDrive()
    }

    func connectDrive() async throws { try await tool.attach(driveImage, at: drive, password: "DRIVE") }
    func pullDrive() async throws { try await tool.detach(drive, force: true) }

    func model(images: any DiskImaging = DiskImageTool()) -> AppModel {
        let model = AppModel(location: LibraryLocation(environment: ["IMAGEORG_HOME": home.path]), defaults: defaults, images: images, passwords: passwords)
        model.backgroundDelay = .seconds(600)  // so nothing rewrites a sidecar in the middle of a test
        model.vault.closePause = .milliseconds(100)
        model.vault.moveToTrash = { [bin] in try FileManager.default.moveItem(at: $0, to: bin.appending(path: $0.lastPathComponent)) }
        models.append(model)
        return model
    }

    /// Three images, one with a source photo, a review and a note.
    func fill(_ model: AppModel, sidecars: Bool = false) async throws {
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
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
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
    func sidecar(_ n: Int) -> URL { pictures.appending(path: "synthetic-\(n).png.imageorg.json") }

    /// The review, the images and the source photo are all there.
    func expectComplete(_ model: AppModel, encrypted: Bool, _ comment: Comment? = nil) throws {
        try #require(model.phase == .ready, comment)
        #expect(model.vault.isEncrypted == encrypted, comment)
        #expect(model.items.count == 3, comment)
        #expect(model.item(try id(model, 1))?.review == Review(decision: .keep, rating: 4, notes: "Private note"), comment)
        let connection = try SQLiteConnection(path: model.location.database.path)
        defer { connection.close() }
        let photos = try connection.query("SELECT resolved_path FROM image_sources") { $0.text(0) ?? "" }
        #expect(photos == [model.location.library.appending(path: "sources/abc.png").path] && photos.allSatisfy(exists), comment)
        #expect(model.location.library == (encrypted ? model.vault.mountPoint : home) || model.location.library.path == (encrypted ? model.vault.mountPoint : home).path, comment)
    }

    /// Runs the engine as someone would in Terminal.
    func engineAlone(_ arguments: [String]) async -> String {
        do {
            for try await _ in try await EngineClient().run(arguments, executable: EngineLocation.executable(in: RealEngineTests.engine!), environment: ["IMAGEORG_HOME": home.path]) {}
            return "ok"
        } catch { return AppModel.plain(error) }
    }

    func end() async {
        for model in models {
            model.libraryWatch?.cancel()
            model.database = nil
        }
        for name in ["Library", "Setup"] { try? await tool.detach(home.appending(path: "Unlocked/\(name)"), force: true) }
        try? await tool.detach(drive, force: true)
        #expect(!tool.isOpen(home.appending(path: "Unlocked/Library")) && !tool.isOpen(home.appending(path: "Unlocked/Setup")) && !tool.isOpen(drive))
        library.remove()
    }
}

/// Like a crash: the app stops here for good, and nothing is tidied up.
@MainActor private func crash(_ model: AppModel) async throws {
    model.vault.lock = nil
    model.database = nil
    model.libraryHold?.close()  // macOS does this when a program ends
    while true { try? await Task.sleep(for: .seconds(1000)) }
}

@MainActor @Suite(.serialized, .enabled(if: RealEngineTests.engine != nil))
struct EncryptionTests {
    private struct Broken: Error {}

    private func scene(_ body: (Scene) async throws -> Void) async throws {
        let scene = try await Scene()
        do { try await body(scene) } catch { await scene.end(); throw error }
        await scene.end()
    }

    @Test(.timeLimit(.minutes(4))) func thereAndBackAgain() async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model, sidecars: true)
            #expect(await model.countSidecars() == 3)
            // One sidecar says something the library doesn't.
            let edited = try String(contentsOf: s.sidecar(1), encoding: .utf8).replacingOccurrences(of: "Private note", with: "Only written here")
            try Data(edited.utf8).write(to: s.sidecar(1))
            model.borrowed = ["/cloud/secret name.png": "stamp"]
            model.organizeChoice = .init(template: "Secret/{date}", destination: "/Pictures/Secret")
            #expect(s.defaults.stored.contains("secret name") && s.defaults.stored.contains("/Pictures/Secret"))

            // Encrypt, with both cleanups.
            await model.moveLibrary(LibraryMove(kind: .encrypt, folder: s.drive, password: s.password, trashesOld: true, trashesSidecars: true))
            let summary = try #require(model.librarySummary)
            try s.expectComplete(model, encrypted: true, "\(summary)")
            let container = s.drive.appending(path: "Comfy Output Org Library.sparsebundle")
            #expect(model.vault.record?.container == container.path && s.exists(container.path) && model.job == nil)
            #expect(!s.exists(s.home.appending(path: "library.sqlite").path) && !s.exists(s.home.appending(path: "sources").path))
            #expect(s.exists(s.bin.appending(path: "Old Unencrypted Library/library.sqlite").path) && s.exists(s.bin.appending(path: "Old Unencrypted Library/sources/abc.png").path))
            #expect(s.exists(s.sidecar(1).path) && !s.exists(s.sidecar(2).path) && !s.exists(s.sidecar(3).path))
            #expect(summary.kept.count == 1 && summary.kept[0].contains("notes") && summary.lines.contains { $0.contains("Empty the Trash") }, "\(summary)")
            #expect(model.setting("sidecar_location") == "off" && model.vault.leftovers.isEmpty)
            #expect(!s.defaults.stored.contains("secret name") && !s.defaults.stored.contains("Secret"))
            #expect(model.borrowed.count == 1 && model.organizeChoice.destination == "/Pictures/Secret")
            #expect(try s.passwords.password(for: #require(model.vault.record?.id)) == s.password)
            #expect(!s.exists(s.home.appending(path: "library-setup.json").path))

            // The ordinary jobs work inside, and their files stay inside.
            model.borrowed = [:]
            #expect(model.workFolder.path.hasPrefix(model.vault.mountPoint.path))
            let plan = await model.makePlan(template: "All", destination: s.pictures.path, ids: model.items.map(\.id))
            #expect(try plan.get().moves.count == 3)
            model.review(ReviewChange(rating: 2), for: [try s.id(model, 2)], named: "Rating")
            #expect(await s.engineAlone(["regrade"]) == "ok")  // the engine finds the open library by itself

            // Quit. Nothing is readable, and the engine alone says why.
            await model.prepareToQuit()
            #expect(!s.tool.isOpen(model.vault.mountPoint) && !s.exists(model.vault.mountPoint.appending(path: "library.sqlite").path))
            #expect(await s.engineAlone(["regrade"]).contains("locked"))
            #expect(!s.exists(s.home.appending(path: "library.sqlite").path))
            model.vault.lock = nil

            // Open again, then move it.
            let second = s.model()
            await second.start()
            try s.expectComplete(second, encrypted: true)
            #expect(second.item(try s.id(second, 2))?.review.rating == 2)
            let folder = s.base.appending(path: "Other place")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            await second.moveLibrary(LibraryMove(kind: .relocate, folder: folder, trashesOld: true))
            try s.expectComplete(second, encrypted: true, "\(String(describing: second.librarySummary))")
            #expect(second.vault.record?.container == folder.appending(path: container.lastPathComponent).path, "\(String(describing: second.librarySummary))")
            #expect(!s.exists(container.path) && s.exists(s.bin.appending(path: container.lastPathComponent).path))

            // And back to a plain library. One that turned up there meanwhile is set aside, not replaced.
            try Data("someone else's".utf8).write(to: s.home.appending(path: "library.sqlite"))
            await second.moveLibrary(LibraryMove(kind: .decrypt, trashesOld: false))
            try s.expectComplete(second, encrypted: false, "\(String(describing: second.librarySummary))")
            #expect(!s.exists(s.home.appending(path: "library.json").path) && !s.tool.isOpen(second.vault.mountPoint))
            #expect(s.exists(folder.appending(path: container.lastPathComponent).path))
            let aside = try FileManager.default.contentsOfDirectory(atPath: s.home.path).filter { $0.hasPrefix("Earlier Library") }
            #expect(aside.count == 1 && (try? String(contentsOf: s.home.appending(path: "\(aside[0])/library.sqlite"), encoding: .utf8)) == "someone else's")
            #expect(second.organizeChoice.destination == "/Pictures/Secret")
        }
    }

    /// Everything before the switch leaves the plain library in use, whether that step fails or the app dies there.
    @Test(.timeLimit(.minutes(10)), arguments: [LibraryVault.Step.created, .opened, .copied, .reopened, .checked, .closedOld, .renamed, .mounted], [false, true])
    func interruptedEncryption(at step: LibraryVault.Step, byCrash: Bool) async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model)
            let before = try Data(contentsOf: s.home.appending(path: "sources/abc.png"))
            try await interrupt(model, at: step, byCrash: byCrash, LibraryMove(kind: .encrypt, folder: s.drive, password: s.password, trashesOld: true, trashesSidecars: true))
            let after = byCrash ? s.model() : model
            if byCrash { await after.start() }
            try s.expectComplete(after, encrypted: false)
            #expect(try Data(contentsOf: s.home.appending(path: "sources/abc.png")) == before)
            #expect(try FileManager.default.contentsOfDirectory(atPath: s.drive.path).filter { $0.hasSuffix(".sparsebundle") } == [])
            #expect(try FileManager.default.contentsOfDirectory(atPath: s.bin.path) == [])
            #expect(!s.tool.isOpen(model.vault.mountPoint) && !s.exists(s.home.appending(path: "library-setup.json").path) && !s.exists(s.home.appending(path: "library.json").path))
            #expect(s.passwords.items.withLock { $0.isEmpty })
            if !byCrash { #expect(after.librarySummary?.isProblem == true && after.job == nil) }
        }
    }

    @Test(.timeLimit(.minutes(4))) func crashRightAfterTheSwitchKeepsTheEncryptedLibrary() async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model)
            try await interrupt(model, at: .switched, byCrash: true, LibraryMove(kind: .encrypt, folder: s.drive, password: s.password, trashesOld: true))
            let after = s.model()
            await after.start()
            try s.expectComplete(after, encrypted: true)
            // The cleanup didn't run, and is still offered.
            #expect(s.exists(s.home.appending(path: "library.sqlite").path) && after.vault.leftovers.count == 1)
            await after.cleanUpLibrary(old: true, sidecars: false)
            #expect(!s.exists(s.home.appending(path: "library.sqlite").path) && after.vault.leftovers.isEmpty && after.librarySummary?.kept == [])
        }
    }

    @Test(.timeLimit(.minutes(10)), arguments: [LibraryVault.Step.copied, .closedOld, .renamed, .mounted, .placed], [false, true])
    func interruptedMoveAndDecryption(at step: LibraryVault.Step, byCrash: Bool) async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model)
            await model.moveLibrary(LibraryMove(kind: .encrypt, folder: s.drive, password: s.password, trashesOld: true))
            try s.expectComplete(model, encrypted: true)
            let place = try #require(model.vault.record)
            let kinds: [LibraryMove.Kind] = step == .placed ? [.decrypt] : [.renamed, .mounted].contains(step) ? [.relocate] : [.relocate, .decrypt]
            var current = model
            for kind in kinds {
                try await interrupt(current, at: step, byCrash: byCrash, LibraryMove(kind: kind, folder: s.base, trashesOld: true))
                if byCrash {
                    current = s.model()
                    await current.start()
                }
                current.vault.reached = { _ in }
                try s.expectComplete(current, encrypted: true, "\(kind)")
                #expect(current.vault.record == place && s.exists(place.container))
                let left = try FileManager.default.contentsOfDirectory(atPath: s.home.path)
                #expect(!left.contains("library.sqlite") && !left.contains("sources") && !left.contains { $0.hasPrefix("Incoming") }, "\(left)")
                #expect(try FileManager.default.contentsOfDirectory(atPath: s.base.path).filter { $0.contains("Library") } == [])
            }
        }
    }

    private func interrupt(_ model: AppModel, at step: LibraryVault.Step, byCrash: Bool, _ move: LibraryMove) async throws {
        var isThere = false
        model.vault.reached = { now in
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

    @Test(.timeLimit(.minutes(4))) func whatCannotBeTrustedIsNotUsed() async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model)
            let move = LibraryMove(kind: .encrypt, folder: s.drive, password: s.password, trashesOld: true)
            @MainActor func expectRefused(_ words: String) throws {
                #expect(model.librarySummary?.lines.contains { $0.contains(words) } == true, "\(String(describing: model.librarySummary))")
                try s.expectComplete(model, encrypted: false)
            }
            // The Keychain doesn't work.
            s.passwords.isBroken.withLock { $0 = true }
            await model.moveLibrary(move)
            try expectRefused("Keychain")
            s.passwords.isBroken.withLock { $0 = false }
            // Something else tries to save to the library after it was copied, and can't.
            let file = s.home.appending(path: "library.sqlite").path
            var result = ""
            model.vault.reached = {
                guard $0 == .checked else { return }
                do { try SQLiteConnection(path: file).run("UPDATE reviews SET reviewed_at = 5"); result = "saved" } catch { result = AppModel.plain(error) }
                throw LibraryVault.SetupFailure(text: "Tried it.")
            }
            await model.moveLibrary(move)
            try expectRefused("Tried it.")
            #expect(result.contains("busy"))
            // Something else is in the middle of saving.
            model.vault.reached = { _ in }
            let other = try SQLiteConnection(path: file)
            try other.execute("BEGIN IMMEDIATE")
            await model.moveLibrary(move)
            other.close()
            try expectRefused("busy")
            // The copy is damaged on its way.
            model.vault.reached = { [mount = s.home.appending(path: "Unlocked/Setup")] in
                if $0 == .copied { try SQLiteConnection(path: mount.appending(path: "library.sqlite").path).run("UPDATE reviews SET notes = 'x'") }
            }
            await model.moveLibrary(move)
            try expectRefused("doesn't match")
            // Stopped by the user.
            model.vault.reached = { if $0 == .opened { model.stopJob() } }
            await model.moveLibrary(move)
            #expect(model.librarySummary?.title == "Stopped")
            try s.expectComplete(model, encrypted: false)
            // Another copy of the app.
            model.vault.lock = nil
            let second = s.model()
            await second.start()
            await model.moveLibrary(move)
            try expectRefused("Another copy")
        }
    }

    @Test(.timeLimit(.minutes(4)), arguments: [DiskImageToolTests.Lie.bothMakePlain, .plainCalledEncrypted, .unknownAnswer])
    func nothingMovesIntoAnImageThatIsNotProvenEncrypted(_ lie: DiskImageToolTests.Lie) async throws {
        try await scene { s in
            let model = s.model(images: DiskImageToolTests.lying(lie))
            try await s.fill(model)
            var steps: [LibraryVault.Step] = []
            model.vault.reached = { steps.append($0) }
            await model.moveLibrary(LibraryMove(kind: .encrypt, folder: s.drive, password: s.password, trashesOld: true, trashesSidecars: true))
            try s.expectComplete(model, encrypted: false)
            #expect(steps.isEmpty)  // not even "created"
            #expect(model.librarySummary?.lines.contains { $0.contains("couldn’t confirm") } == true, "\(String(describing: model.librarySummary))")
            #expect(try FileManager.default.contentsOfDirectory(atPath: s.drive.path).filter { $0.hasSuffix(".sparsebundle") } == [])
            #expect(!s.exists(s.home.appending(path: "library.json").path) && s.passwords.items.withLock { $0.isEmpty })
        }
    }

    @Test(.timeLimit(.minutes(4))) func anOldLibraryThatChangedLaterStays() async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model, sidecars: true)
            await model.moveLibrary(LibraryMove(kind: .encrypt, folder: s.drive, password: s.password))
            try s.expectComplete(model, encrypted: true)
            #expect(s.exists(s.home.appending(path: "library.sqlite").path) && s.exists(s.sidecar(1).path))
            #expect(model.setting("sidecar_location") == "beside")  // the choice was left unticked
            let old = try SQLiteConnection(path: s.home.appending(path: "library.sqlite").path)
            try old.run("INSERT INTO settings VALUES ('new', 'thing')")
            old.close()
            await model.cleanUpLibrary(old: true, sidecars: true)
            #expect(s.exists(s.home.appending(path: "library.sqlite").path) && model.librarySummary?.kept.count == 1)
            #expect(!s.exists(s.sidecar(1).path) && model.setting("sidecar_location") == "off")
        }
    }

    @Test(.timeLimit(.minutes(4))) func aPulledDriveIsNoticedAndNothingIsCreated() async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model)
            await model.moveLibrary(LibraryMove(kind: .encrypt, folder: s.drive, password: s.password, trashesOld: true))
            try s.expectComplete(model, encrypted: true)
            await model.checkLibraryIsThere()
            #expect(model.phase == .ready)
            try await s.pullDrive()
            await model.checkLibraryIsThere()
            guard case .locked = model.phase else { Issue.record("still \(model.phase)"); return }
            await model.start()
            guard case .locked(.notFound) = model.phase else { Issue.record("wrong: \(model.phase)"); return }  // a drive under /Volumes would be named
            #expect(await s.engineAlone(["init"]).contains("locked"))
            #expect(!s.exists(s.home.appending(path: "library.sqlite").path) && !s.exists(model.vault.mountPoint.appending(path: "library.sqlite").path))
            try await s.connectDrive()
            await model.start()
            try s.expectComplete(model, encrypted: true)
        }
    }

    /// The analysis is a stand-in that takes its time, so no vision model runs.
    @Test(.timeLimit(.minutes(4))) func aRunningJobIsStoppedFirstAndQuitWaits() async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model)
            let real = model.engineDirectory
            try s.library.writeEngine("""
                trap 'echo "{\\"event\\":\\"cancelled\\",\\"done\\":0}"; touch "\(s.base.path)/ended"; exit 0' TERM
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
            await model.moveLibrary(LibraryMove(kind: .encrypt, folder: s.drive, password: s.password, trashesOld: true, stopsJob: true))
            #expect(s.exists(s.base.appending(path: "ended").path))
            try s.expectComplete(model, encrypted: true, "\(String(describing: model.librarySummary))")

            try FileManager.default.removeItem(at: s.base.appending(path: "ended"))
            try await analyze()
            await model.prepareToQuit()
            #expect(s.exists(s.base.appending(path: "ended").path) && !s.tool.isOpen(model.vault.mountPoint))
        }
    }

    @Test(.timeLimit(.minutes(4))) func anotherMacNeedsOnlyTheRecoveryPassword() async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model)
            await model.moveLibrary(LibraryMove(kind: .encrypt, folder: s.drive, password: s.password, trashesOld: true))
            let container = URL(fileURLWithPath: try #require(model.vault.record?.container))
            await model.prepareToQuit()
            // The same drive, with an app that has its own folder and an empty Keychain.
            let elsewhere = s.base.appending(path: "home2"), defaults = MemoryDefaults()
            defaults.set(model.engineDirectory.path, forKey: EngineLocation.defaultsKey)
            let other = AppModel(location: LibraryLocation(environment: ["IMAGEORG_HOME": elsewhere.path]), defaults: defaults, passwords: FakePasswords())
            await other.start()
            #expect(other.phase == .ready && other.items.isEmpty)
            #expect(await other.unlock(container, password: "wrong") == .wrongPassword)
            #expect(other.phase == .ready && !other.vault.isEncrypted)
            #expect(await other.unlock(container, password: s.password.lowercased()) == nil)
            #expect(other.items.count == 3 && other.vault.isEncrypted)
            let db = try SQLiteConnection(path: other.location.database.path)
            #expect(try db.query("SELECT resolved_path FROM image_sources") { $0.text(0) } == [other.vault.mountPoint.appending(path: "sources/abc.png").path])
            db.close()
            await other.prepareToQuit()
            #expect(!s.tool.isOpen(other.vault.mountPoint))
        }
    }
}
