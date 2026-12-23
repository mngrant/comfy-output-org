import Foundation
import Testing
@testable import ComfyOutputOrg

struct LibrarySealTests {
    private let seal = LibrarySeal(LibraryKey(id: "key-1", bytes: Data(0..<32)))
    private func bytes(_ hex: String) -> Data {
        Data(stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! })
    }

    /// The same values are in test_sealed.py.
    @Test func theFormatIsTheOneTheEngineReads() throws {
        #expect(seal.database == "x'14ea1491970f0ea4f932fb5cf107742634433d1e96490a7f9922d140cb1fbf54'")
        #expect(seal.info.check == "ded559a432f6a8196216086b135c72550985d35b2b589ea232e20471f6d900f5")
        #expect(try seal.open(Data("COOSEAL1".utf8) + Data(count: 12) + bytes("a6aeeaa395dbbe6c6147bd3fdfb2e240de67b6db3ecb69"), name: "name.sealed") == Data("made up".utf8))
        #expect(seal.previewStem("000000000000000000000000" + "332765d84596d8554860da528f1b9fd794f87d6111b5dd3f.sealed") == "12-5250c")
    }

    @Test func whatIsSealedOpensOnlyAsItself() throws {
        let data = Data("something private".utf8), sealed = try seal.seal(data, name: "a.sealed")
        #expect(try seal.open(sealed, name: "a.sealed") == data && sealed.range(of: Data("private".utf8)) == nil)
        #expect(try seal.seal(data, name: "a.sealed") != sealed)
        let other = LibrarySeal(.random())
        var changed = sealed
        changed[changed.count - 1] ^= 1
        #expect(throws: (any Error).self) { try seal.open(sealed, name: "b.sealed") }
        #expect(throws: (any Error).self) { try seal.open(changed, name: "a.sealed") }
        #expect(throws: (any Error).self) { try seal.open(data, name: "a.sealed") }
        #expect(throws: (any Error).self) { try seal.open(Data(), name: "a.sealed") }
        #expect(throws: (any Error).self) { try other.open(sealed, name: "a.sealed") }
        let name = try seal.previewName("7-1000")
        #expect(seal.previewStem(name) == "7-1000" && other.previewStem(name) == nil && !name.contains("1000"))
        for bad in ["7-1000.heic", "zz.sealed", "abc.sealed", ".sealed", ""] { #expect(seal.previewStem(bad) == nil) }
    }

    @Test func recoveryKeysCanBeTypedBack() throws {
        for _ in 0..<50 {
            let key = LibraryKey.random(), text = key.recoveryText
            #expect(text.count == 64 && text.split(separator: "-").count == 13)
            #expect(LibraryKey(id: key.id, recoveryText: text) == key)
            #expect(LibraryKey(id: key.id, recoveryText: "  \(text.lowercased().replacingOccurrences(of: "-", with: " "))\n") == key)
            #expect(LibraryKey(id: key.id, recoveryText: String(text.dropLast())) == nil && LibraryKey(id: key.id, recoveryText: text + "A") == nil)
        }
        for bad in ["", "hello", "0189", String(repeating: "Ä", count: 52)] { #expect(LibraryKey(id: "x", recoveryText: bad) == nil) }
    }

    /// Two connections at once, like the app and the engine.
    @Test func theDatabaseOpensOnlyWithItsKey() throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let file = library.database.path
        let first = try SQLiteConnection(path: file, create: true, key: seal.database)
        try first.execute("CREATE TABLE t (x TEXT); INSERT INTO t VALUES ('private words')")
        #expect(try SQLiteConnection(path: file, key: seal.database).query("SELECT x FROM t") { $0.text(0) } == ["private words"])
        #expect(throws: DatabaseError.self) { try SQLiteConnection(path: file) }
        #expect(throws: DatabaseError.self) { try SQLiteConnection(path: file, key: LibrarySeal(.random()).database) }
        for name in ["", "-wal"] {
            let data = try Data(contentsOf: URL(fileURLWithPath: file + name))
            #expect(data.range(of: Data("private words".utf8)) == nil && data.range(of: Data("CREATE TABLE".utf8)) == nil)
        }
    }
}

@MainActor @Suite(.enabled(if: RealEngineTests.engine != nil))
struct EncryptionTests {
    private struct Broken: Error {}
    private static let name = LibraryStore.sealedFolderName

    private func scene(_ body: (Scene) async throws -> Void) async throws {
        let scene = try Scene()
        defer { scene.end() }
        try await body(scene)
    }

    private func encrypt(_ model: AppModel, trashesOld: Bool = true) async throws -> LibraryKey {
        let key = LibraryKey.random()
        await model.moveLibrary(LibraryMove(trashesOld: trashesOld, trashesSidecars: true, newKey: key))
        try #require(model.seal?.key == key, "\(String(describing: model.librarySummary))")
        return key
    }

    private func look(_ model: AppModel, _ id: Int64) async throws {
        let item = try #require(model.item(id))
        await model.previews.make(id, path: item.path, status: item.status, version: item.modifiedAt)
    }

    /// Reads every file in the folder, as someone browsing it could.
    private func expectUnreadable(_ folder: URL, _ comment: Comment? = nil) throws {
        let secrets = ["Private note", "synthetic", "secret name", "CREATE TABLE", "SQLite format", "ftypheic", "abc.png"].map { Data($0.utf8) }
            + [Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])]  // a PNG file. Three letters alone turn up in random data
        let known = ["library.sqlite", "library.sqlite-wal", "library.sqlite-shm", "library-id", LibrarySeal.infoName]
        let paths = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
        #expect(paths.count > 5, comment)
        for path in paths {
            let url = folder.appending(path: path)
            guard let data = try? Data(contentsOf: url) else { continue }  // a folder
            #expect(known.contains(path) || (path.hasSuffix(LibrarySeal.ending) && data.starts(with: Data("COOSEAL1".utf8))), "\(path)")
            for secret in secrets { #expect(data.range(of: secret) == nil && Data(path.utf8).range(of: secret) == nil, "found \(String(decoding: secret, as: UTF8.self)) in \((path as NSString).pathExtension), \(data.count) bytes") }
        }
    }

    @Test(.timeLimit(.minutes(2)), arguments: [false, true]) func theLibraryIsEncryptedWhereItIsAndEverythingWorks(onDrive: Bool) async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model, sidecars: true)
            if onDrive {
                await model.moveLibrary(LibraryMove(folder: s.drive, trashesOld: true))
                try s.expectComplete(model, in: s.drive.appending(path: LibraryStore.folderName))
            }
            let old = model.location.library, place = (onDrive ? s.drive : s.home).appending(path: Self.name), trashed = try s.names(s.bin).count
            for item in model.items { try await look(model, item.id) }
            model.borrowed = ["/cloud/secret name.png": "stamp"]
            let key = try await encrypt(model)
            try s.expectComplete(model, in: place, "\(String(describing: model.librarySummary))")
            #expect(model.librarySummary?.isProblem == false && model.librarySummary?.title == "Your library is encrypted")
            try expectUnreadable(place)
            // The old one is in the Trash, in one piece. So are the sidecars.
            #expect(!s.exists(old.appending(path: "library.sqlite")) && !s.exists(old.appending(path: "sources")) && !s.exists(old.appending(path: PreviewStore.folderName)))
            #expect(try s.names(s.bin).count == trashed + 1 && !s.exists(s.sidecar(1)) && model.setting("sidecar_location") == "off")
            #expect(s.ring.ids == [key.id] && !s.defaults.stored.contains("secret name") && !s.defaults.stored.contains(key.hex) && !s.defaults.stored.contains(key.recoveryText))
            #expect(model.borrowed == ["/cloud/secret name.png": "stamp"] && model.store.leftovers.isEmpty && model.encryptProblem?.contains("already") == true)

            // The previews came along and can be used. New ones are encrypted too.
            #expect(await model.previews.status.count == 3)
            let first = try s.id(model, 1), item = try #require(model.item(first))
            #expect(await model.previews.file(first, version: item.modifiedAt, acceptsCloud: true)?.read()?.range(of: Data("ftyp".utf8)) != nil)
            await model.previews.clear()
            for item in model.items { try await look(model, item.id) }
            // The copy of a source photo shows in the app, and Finder isn't sent to a file nobody can open.
            let source = try #require(await model.detail(first)?.sources.first), path = try #require(source.resolvedPath)
            #expect(try await ImageStore.decode(path: path, status: .present, pixels: 200, seal: model.seal).size.width == 80)
            await #expect(throws: LocalFile.Failure.unreadable) { try await ImageStore.decode(path: path, status: .present, pixels: 200) }
            #expect(source.finderPath == nil && source.problem.contains("encrypted copy"))

            // The ordinary jobs work, and leave nothing readable behind.
            try Synthetic.write(s.pictures.appending(path: "synthetic-4.png"), width: 150)
            await model.index([s.pictures.path])
            #expect(model.items.count == 4 && model.alert == nil)
            #expect(!model.workFolder.path.hasPrefix(place.path))
            #expect(try await model.makePlan(template: "All", destination: s.pictures.path, ids: model.items.map(\.id)).get().moves.count == 4)
            #expect(await model.countSidecars() == 0)
            model.review(ReviewChange(notes: .some("Private note, again")), for: [try s.id(model, 2)], named: "Note")
            await model.finishWrites()
            try expectUnreadable(place)
            #expect(await s.engineAlone(["regrade"]).contains("only Comfy Output Org can open it"))

            // Quit and open again.
            await model.prepareToQuit()
            model.store.lock = nil
            let second = s.model()
            await second.start()
            #expect(second.phase == .ready && second.items.count == 4 && second.seal?.key == key && second.borrowed.count <= 1)
            #expect(second.item(try s.id(second, 2))?.review.notes == "Private note, again")
            #expect(await second.previews.status.count == 3)
        }
    }

    @Test(.timeLimit(.minutes(2))) func anEncryptedLibraryStaysEncryptedWhenItMoves() async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model)
            for item in model.items { try await look(model, item.id) }
            let key = try await encrypt(model)
            #expect(model.store.isMoved && model.store.isAtHome && model.moveProblem(nil, needing: 0)?.contains("already") == true)
            for (folder, place) in [(s.drive, s.drive), (nil, s.home)] as [(URL?, URL)] {
                let from = model.location.library
                await model.moveLibrary(LibraryMove(folder: folder, trashesOld: true))
                try s.expectComplete(model, in: place.appending(path: Self.name), "\(String(describing: model.librarySummary))")
                try expectUnreadable(place.appending(path: Self.name))
                #expect(model.seal?.key == key && s.ring.ids == [key.id] && !s.exists(from))
                #expect(await model.previews.status.count == 3)
            }
            #expect(!s.exists(s.home.appending(path: "library.sqlite")))
        }
    }

    /// Until the switch the plain library stays in use, whether a step fails or the app dies there.
    @Test(.timeLimit(.minutes(2)), arguments: [LibraryStore.Step.created, .copied, .checked, .placed, .switched], [false, true])
    func interruptedEncryption(at step: LibraryStore.Step, byCrash: Bool) async throws {
        try await scene { s in
            var model = s.model()
            try await s.fill(model)
            var isThere = false
            model.store.reached = { [model] now in
                guard now == step else { return }
                isThere = true
                if byCrash { try await crash(model) }
                throw Broken()
            }
            let first = model, run = Task { await first.moveLibrary(LibraryMove(trashesOld: false, newKey: .random())) }
            while !isThere { try await Task.sleep(for: .milliseconds(20)) }
            if byCrash {
                try await Task.sleep(for: .milliseconds(50))
                model = s.model()
                await model.start()
            } else {
                await run.value
            }
            model.store.reached = { _ in }
            if step == .switched {
                try s.expectComplete(model, in: s.home.appending(path: Self.name))
                #expect(model.seal != nil && s.ring.ids.count == 1 && model.store.leftovers.count == 1)
                return
            }
            try s.expectComplete(model, in: s.home)
            #expect(model.seal == nil && model.newKey == nil && (byCrash || s.ring.ids.isEmpty))
            #expect(try !s.names(s.home).contains { $0.hasPrefix(LibraryStore.folderName) })
            // And then it works.
            _ = try await encrypt(model)
            try s.expectComplete(model, in: s.home.appending(path: Self.name))
        }
    }

    @Test(.timeLimit(.minutes(2))) func withoutTheKeychainTheRecoveryKeyOpensIt() async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model)
            let key = try await encrypt(model), place = s.home.appending(path: Self.name)
            await model.moveLibrary(LibraryMove(folder: s.drive, trashesOld: true))
            await model.prepareToQuit()
            model.store.lock = nil
            s.ring.empty()
            let second = s.model()
            await second.start()
            #expect(second.phase == .away(.locked) && second.database == nil && second.seal == nil)
            for wrong in ["", "nonsense", LibraryKey.random().recoveryText] { #expect(await second.unlock(wrong)?.contains("isn’t the recovery key") == true) }
            #expect(second.phase == .away(.locked) && s.ring.ids.isEmpty)
            #expect(await second.unlock(key.recoveryText.lowercased()) == nil)
            try s.expectComplete(second, in: s.drive.appending(path: Self.name))
            #expect(s.ring.ids == [key.id] && !s.exists(place))
            await second.prepareToQuit()

            // On another Mac: nothing is known there, and the drive has another name.
            let there = s.base.appending(path: "Elsewhere")
            try FileManager.default.moveItem(at: s.drive, to: there)
            let ring = MemoryKeyRing(), defaults = MemoryDefaults()
            defaults.set(try #require(RealEngineTests.engine).path, forKey: EngineLocation.defaultsKey)
            let other = AppModel(location: LibraryLocation(environment: ["IMAGEORG_HOME": s.base.appending(path: "home2").path]), defaults: defaults,
                                 keys: MemoryKeyStore(), libraryKeys: ring.store)
            s.models.append(other)
            await other.start()
            #expect(other.phase == .ready && other.items.isEmpty)
            #expect(await other.openLibrary(there) == nil && other.phase == .away(.locked))
            #expect(await other.unlock(key.recoveryText) == nil)
            try s.expectComplete(other, in: there.appending(path: Self.name))
        }
    }

    @Test(.timeLimit(.minutes(2))) func whatIsMissingIsExplainedAndNothingIsReplaced() async throws {
        try await scene { s in
            let model = s.model()
            try await s.fill(model)
            // A Keychain that refuses: nothing is started.
            s.ring.refuses = true
            await model.moveLibrary(LibraryMove(trashesOld: true, newKey: .random()))
            #expect(model.librarySummary?.isProblem == true && model.librarySummary?.lines.first?.contains("Keychain said no") == true)
            try s.expectComplete(model, in: s.home)
            s.ring.refuses = false

            _ = try await encrypt(model)
            let place = s.home.appending(path: Self.name), info = place.appending(path: LibrarySeal.infoName), saved = try Data(contentsOf: info)
            await model.prepareToQuit()
            for text in [nil, "{}"] as [String?] {
                if let text { try Data(text.utf8).write(to: info) } else { try FileManager.default.removeItem(at: info) }
                await model.start()
                guard case .away(.failed(let why)) = model.phase else { Issue.record("wrong: \(model.phase)"); return }
                #expect(why.contains(LibrarySeal.infoName))
            }
            #expect(!s.exists(s.home.appending(path: "library.sqlite")))
            try saved.write(to: info)
            await model.start()
            try s.expectComplete(model, in: place)
        }
    }
}
