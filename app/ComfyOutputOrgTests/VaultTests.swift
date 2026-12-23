import Foundation
import Synchronization
import Testing
@testable import ComfyOutputOrg

/// Stands in for the Keychain. Shared between models, as the real one is between launches.
final class FakePasswords: PasswordStoring {
    let items = Mutex<[String: String]>([:])
    let isBroken = Mutex(false)

    func password(for library: String) throws -> String? { items.withLock { $0[library] } }
    func save(_ password: String, for library: String) throws {
        if isBroken.withLock({ $0 }) { throw KeychainFailure(status: errSecInteractionNotAllowed) }
        items.withLock { $0[library] = password }
    }
    func remove(for library: String) throws { items.withLock { $0[library] = nil } }
}

/// A folder that acts as a disk image: opening it moves its contents to the mount point.
final class FakeImages: DiskImaging {
    struct State { var open: [String: URL] = [:]; var busyTries = 0; var forced = 0; var asked = 0 }
    let state = Mutex(State())

    func create(_ container: URL, name: String, password: String) async throws {
        try FileManager.default.createDirectory(at: container.appending(path: "contents"), withIntermediateDirectories: true)
        try Data(password.utf8).write(to: container.appending(path: "password"))
    }

    func attach(_ container: URL, at mountPoint: URL, password: String) async throws {
        state.withLock { $0.asked += 1 }
        guard try String(contentsOf: container.appending(path: "password"), encoding: .utf8) == password else { throw DiskImageFailure.wrongPassword }
        guard !state.withLock({ $0.open.values.contains { $0.path == container.path } }) else { throw DiskImageFailure.openElsewhere("/Volumes/Library") }
        try FileManager.default.createDirectory(at: mountPoint.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: container.appending(path: "contents"), to: mountPoint)
        state.withLock { $0.open[mountPoint.path] = container }
    }

    func detach(_ mountPoint: URL, force: Bool) async throws {
        let container: URL? = try state.withLock { s in
            if force { s.forced += 1 } else if s.busyTries > 0 { s.busyTries -= 1; throw DiskImageFailure.failed("Resource busy") }
            return s.open.removeValue(forKey: mountPoint.path)
        }
        if let container { try FileManager.default.moveItem(at: mountPoint, to: container.appending(path: "contents")) }
    }

    func isOpen(_ mountPoint: URL) -> Bool { state.withLock { $0.open[mountPoint.path] != nil } }
}

struct VaultPartsTests {
    @Test func passwordsAreStrongAndForgiveTyping() {
        let password = RecoveryPassword.make()
        #expect(password.count == 35 && password.split(separator: "-").count == 6)
        #expect(Set((0..<200).map { _ in RecoveryPassword.make() }).count == 200)
        #expect(password.allSatisfy { $0 == "-" || RecoveryPassword.letters.contains($0) } && RecoveryPassword.letters.count == 32)
        #expect(RecoveryPassword.tidy(" " + password.lowercased().replacingOccurrences(of: "-", with: " ") + "\n") == password)
        #expect(RecoveryPassword.tidy(password.replacingOccurrences(of: "-", with: "")) == password)
    }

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
        #expect(problem("/Volumes/Gone", nil)?.contains("connect") == true)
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
        #expect(LibraryPlace.missingDrive(of: "/Volumes/Backup/a/b.sparsebundle") { _ in false } == "Backup")
        #expect(LibraryPlace.missingDrive(of: "/Volumes/Backup/a/b.sparsebundle") { _ in true } == nil)
        #expect(LibraryPlace.missingDrive(of: "/Users/someone/b.sparsebundle") { _ in false } == nil)
    }

    /// Uses the real Keychain, under a name made up for this test. Runs only when asked: TEST_RUNNER_IMAGEORG_KEYCHAIN_TEST=1
    @Test(.enabled(if: ProcessInfo.processInfo.environment["IMAGEORG_KEYCHAIN_TEST"] != nil)) func keychain() throws {
        let store = KeychainPasswords(service: "imageorg-test-\(UUID().uuidString)")
        defer { try? store.remove(for: "a") }
        #expect(try store.password(for: "a") == nil)
        try store.save("one", for: "a")
        try store.save("two", for: "a")
        #expect(try store.password(for: "a") == "two")
        try store.remove(for: "a")
        #expect(try store.password(for: "a") == nil)
    }
}

/// Opening and closing, with a stand-in for disk images.
@MainActor
struct VaultOpeningTests {
    private let library: TestLibrary
    private let images = FakeImages(), passwords = FakePasswords()
    private var home: URL { library.folder }
    private var container: URL { home.appending(path: "Drive/L.sparsebundle") }

    init() throws { library = try TestLibrary() }

    private func vault() -> LibraryVault {
        let vault = LibraryVault(home: home, images: images, passwords: passwords)
        vault.closePause = .milliseconds(1)
        return vault
    }

    /// An encrypted library that was set up before.
    private func setUp(password: String = "AAAAA-BBBBB", inKeychain: Bool = true) async throws {
        try await images.create(container, name: "L", password: password)
        try library.create(at: container.appending(path: "contents/library.sqlite"))
        try Data("one".utf8).write(to: container.appending(path: "contents/library-id"))
        if inKeychain { try passwords.save(password, for: "one") }
        try record(VaultRecord(id: "one", container: container.path))
    }

    private func record(_ record: VaultRecord) throws { try JSONEncoder().encode(record).write(to: home.appending(path: "library.json")) }

    private func problem(_ vault: LibraryVault, _ chosen: URL? = nil, password: String? = nil) async -> VaultProblem? {
        do throws(VaultProblem) {
            try vault.readRecord()
            try await vault.open(chosen, password: password)
            return nil
        } catch { return error }
    }

    @Test func opensAndClosesWithTheKeychain() async throws {
        defer { library.remove() }
        try await setUp()
        let vault = vault()
        #expect(await problem(vault) == nil)
        #expect(vault.isOpen && vault.isStillThere && FileManager.default.fileExists(atPath: vault.mountPoint.appending(path: "library.sqlite").path))
        #expect(await vault.close())
        #expect(!vault.isOpen && !vault.isStillThere)
    }

    @Test func missingKeychainEntryAsksForThePasswordOnce() async throws {
        defer { library.remove() }
        try await setUp(inKeychain: false)
        let first = vault()
        #expect(await problem(first) == .needsPassword)
        #expect(await problem(first, password: "wrong") == .wrongPassword)
        #expect(try passwords.password(for: "one") == nil && !first.isOpen)
        #expect(await problem(first, password: "aaaaabbbbb ") == nil)
        #expect(try passwords.password(for: "one") == "AAAAA-BBBBB")
    }

    @Test func missingDriveAndMovedLibraryCreateNothing() async throws {
        defer { library.remove() }
        try await setUp()
        let elsewhere = home.appending(path: "Moved.sparsebundle")
        try FileManager.default.moveItem(at: container, to: elsewhere)
        let vault = vault()
        #expect(await problem(vault) == .notFound(container.path))
        try record(VaultRecord(id: "one", container: "/Volumes/No Such Drive \(UUID().uuidString)/L.sparsebundle"))
        guard case .driveMissing(let name) = await problem(vault) else { Issue.record("wrong problem"); return }
        #expect(name.hasPrefix("No Such Drive"))
        #expect(!FileManager.default.fileExists(atPath: vault.mountPoint.path) && !FileManager.default.fileExists(atPath: library.database.path))
        // Locating it is remembered.
        #expect(await problem(vault, elsewhere) == nil)
        await vault.close()
        #expect(await problem(self.vault()) == .anotherApp)  // the first is still running
        vault.lock = nil
        let next = self.vault()
        #expect(await problem(next) == nil)
        #expect(next.record?.container == elsewhere.path)
    }

    @Test func aLibraryFromAnotherMacIsOpenedWithItsPassword() async throws {
        defer { library.remove() }
        try await setUp(inKeychain: false)
        try FileManager.default.removeItem(at: home.appending(path: "library.json"))
        let vault = vault()
        #expect(await problem(vault, container) == .needsPassword)
        #expect(vault.candidate == container && vault.record == nil)
        #expect(await problem(vault, container, password: "AAAAABBBBB") == nil)
        #expect(vault.record == VaultRecord(id: "one", container: container.path) && vault.candidate == nil)
    }

    @Test func otherDiskImagesAreClosedAgain() async throws {
        defer { library.remove() }
        try await images.create(container, name: "L", password: "AAAAA")
        let vault = vault()
        #expect(await problem(vault, container, password: "AAAAA") == .notALibrary)
        #expect(!images.isOpen(vault.mountPoint) && vault.record == nil && !FileManager.default.fileExists(atPath: home.appending(path: "library.json").path))
    }

    @Test(arguments: ["", "{", "[]", #"{"version":1}"#]) func aDamagedRecordIsNotAPlainLibrary(_ text: String) async throws {
        defer { library.remove() }
        try await setUp()
        try Data(text.utf8).write(to: home.appending(path: "library.json"))
        #expect(await problem(vault()) == .damaged)
        let model = library.model()
        await model.start()
        #expect(model.phase == .locked(.damaged) && !FileManager.default.fileExists(atPath: library.database.path))
    }

    @Test func leftOpenByACrashIsUsedAgainOnlyWhenItIsTheRightOne() async throws {
        defer { library.remove() }
        try await setUp()
        let crashed = vault()
        #expect(await problem(crashed) == nil)
        crashed.lock = nil
        let next = vault()
        #expect(await problem(next) == nil)
        #expect(images.state.withLock { $0.asked } == 1 && next.currentPassword() == "AAAAA-BBBBB")
        // Another library is open in that place.
        try Data("two".utf8).write(to: next.mountPoint.appending(path: "library-id"))
        next.lock = nil
        #expect(await problem(vault()) == nil)
        #expect(images.state.withLock { $0.asked } == 2)  // closed and opened again, instead of trusted
    }

    @Test func aBusyVolumeIsForcedOnlyAtTheEnd() async throws {
        defer { library.remove() }
        try await setUp()
        let vault = vault()
        #expect(await problem(vault) == nil)
        images.state.withLock { $0.busyTries = 2 }
        #expect(await vault.close())
        #expect(images.state.withLock { $0.forced } == 0)
        #expect(await problem(vault) == nil)
        images.state.withLock { $0.busyTries = 100 }
        #expect(await vault.close())
        #expect(images.state.withLock { $0.forced } == 1)
    }

    @Test func openInFinderIsExplained() async throws {
        defer { library.remove() }
        try await setUp()
        images.state.withLock { $0.open["/Volumes/Library"] = container }
        #expect(await problem(vault()) == .openElsewhere("/Volumes/Library"))
    }
}

/// The real tools, on images in a temporary folder.
@Suite(.serialized) struct DiskImageToolTests {
    @Test(.timeLimit(.minutes(3)), arguments: [true, false]) func createsOpensAndCloses(older: Bool) async throws {
        let library = try TestLibrary(), tool = DiskImageTool(prefersOlderTool: older), password = RecoveryPassword.make()
        defer { library.remove() }
        let container = library.folder.appending(path: "A b.sparsebundle"), place = library.folder.appending(path: "Unlocked/Library"), other = library.folder.appending(path: "Unlocked/Other")
        try await tool.create(container, name: "Test Library", password: password)
        await #expect(throws: DiskImageFailure.wrongPassword) { try await tool.attach(container, at: place, password: "AAAAA") }
        #expect(!tool.isOpen(place) && !FileManager.default.fileExists(atPath: place.path))
        try await tool.attach(container, at: place, password: password)
        #expect(tool.isOpen(place))
        let mode = try FileManager.default.attributesOfItem(atPath: place.deletingLastPathComponent().path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
        #expect(!FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes)!.contains { $0.path.hasSuffix("Unlocked/Library") })

        let secret = "a secret prompt \(UUID().uuidString)"
        try Data(secret.utf8).write(to: place.appending(path: "x.txt"))
        await #expect(throws: DiskImageFailure.self) { try await tool.attach(container, at: other, password: password) }
        #expect(!tool.isOpen(other) && tool.isOpen(place))

        // Something has a file open.
        let handle = try FileHandle(forReadingFrom: place.appending(path: "x.txt"))
        await #expect(throws: DiskImageFailure.self) { try await tool.detach(place, force: false) }
        #expect(tool.isOpen(place))
        try await tool.detach(place, force: true)
        try? handle.close()
        #expect(!tool.isOpen(place))

        // Nothing readable on disk, and the other tool opens it too.
        for file in try FileManager.default.subpathsOfDirectory(atPath: container.path) {
            if let data = try? Data(contentsOf: container.appending(path: file)) { #expect(data.range(of: Data(secret.utf8)) == nil) }
        }
        let twin = DiskImageTool(prefersOlderTool: !older)
        try await twin.attach(container, at: place, password: password)
        #expect(try String(contentsOf: place.appending(path: "x.txt"), encoding: .utf8) == secret)
        try await twin.detach(place, force: false)
        #expect(!tool.isOpen(place))
    }
}
