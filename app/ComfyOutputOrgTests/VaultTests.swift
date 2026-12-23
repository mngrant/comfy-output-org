import AppKit
import SwiftUI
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

    func isEncrypted(_ container: URL) async -> Bool { FileManager.default.fileExists(atPath: container.appending(path: "password").path) }

    func isOpen(_ mountPoint: URL, from container: URL) async -> Bool { state.withLock { $0.open[mountPoint.path]?.path == container.path } }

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

    /// Lays the new screens out without drawing them.
    @MainActor @Test func screensCanBeShown() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { try $0.addImage(1) }
        let model = library.model()
        await model.start()
        model.librarySummary = LibrarySummary(title: "Done", lines: ["One"], kept: ["a.json: Kept"])
        let problems: [VaultProblem] = [.driveMissing("Backup"), .notFound("/x"), .needsPassword, .wrongPassword, .openElsewhere("/Volumes/x"), .anotherApp, .notALibrary, .notEncrypted, .damaged, .failed("x")]
        func show(_ view: some View) -> CGSize {
            let host = NSHostingView(rootView: view.environment(model))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize
        }
        #expect(show(LibrarySettings()).width >= 0)
        #expect(show(LibraryMoveSheet(kind: .encrypt)) == CGSize(width: 540, height: 620))
        #expect(show(LibraryMoveSheet(kind: .decrypt)) == CGSize(width: 540, height: 380) && show(LibraryMoveSheet(kind: .relocate)).height == 380)
        for problem in problems {
            #expect(show(LockedView(problem: problem)).height > 0 && !LockedView.explain(problem).text.isEmpty)
        }
        #expect(show(LibraryMovingView()).height > 0)
    }

    @Test func missingDrivesAreNamed() {
        #expect(LibraryPlace.missingDrive(of: "/Volumes/Backup/a/b.sparsebundle") { _ in false } == "Backup")
        #expect(LibraryPlace.missingDrive(of: "/Volumes/Backup/a/b.sparsebundle") { _ in true } == nil)
        #expect(LibraryPlace.missingDrive(of: "/Users/someone/b.sparsebundle") { _ in false } == nil)
    }

    /// On a pasteboard of its own, never the user's clipboard.
    @MainActor @Test func aCopiedPasswordIsClearedUnlessSomethingElseWasCopied() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = SecretClipboard(board: board, keeps: .milliseconds(150))
        clipboard.copy("AAAAA-BBBBB")
        #expect(board.string(forType: .string) == "AAAAA-BBBBB" && clipboard.isHolding)
        #expect(board.types?.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) == true)
        try await Task.sleep(for: .milliseconds(500))
        #expect(board.string(forType: .string) == nil && !clipboard.isHolding)

        clipboard.copy("AAAAA-BBBBB")
        board.clearContents()
        board.setString("something of the user's", forType: .string)
        try await Task.sleep(for: .milliseconds(500))
        #expect(board.string(forType: .string) == "something of the user's" && !clipboard.isHolding)
        clipboard.clear()
        #expect(board.string(forType: .string) == "something of the user's")
    }

    @MainActor @Test func aCopiedPasswordIsClearedAtQuit() async throws {
        let library = try TestLibrary(), board = NSPasteboard.withUniqueName()
        defer { library.remove(); board.releaseGlobally() }
        let model = library.model()
        model.clipboard = SecretClipboard(board: board)
        model.clipboard.copy("AAAAA-BBBBB")
        await model.prepareToQuit()
        #expect(board.string(forType: .string) == nil)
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
        #expect(await vault.isStillThere())
        #expect(vault.isOpen && FileManager.default.fileExists(atPath: vault.mountPoint.appending(path: "library.sqlite").path))
        #expect(await vault.close())
        #expect(await !vault.isStillThere())
        #expect(!vault.isOpen)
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
    enum Lie: CaseIterable { case oneToolMakesPlain, bothMakePlain, plainCalledEncrypted, noAnswer, unknownAnswer, failedAnswer }

    /// Real tools, except that some leave encryption out or answer wrongly, while reporting success.
    static func lying(_ lie: Lie, sees: @escaping @Sendable ([String]) -> Void = { _ in }) -> DiskImageTool {
        var tool = DiskImageTool()
        let first = tool.prefersOlderTool ? "/usr/bin/hdiutil" : "/usr/sbin/diskutil"
        tool.tool = { path, arguments, input in
            typealias Output = DiskImageTool.Output
            sees(arguments)
            if arguments.first == "isencrypted" {
                switch lie {
                case .plainCalledEncrypted: return Output(status: 0, text: #"<?xml version="1.0"?><plist version="1.0"><dict><key>encrypted</key><true/></dict></plist>"#, errors: "")
                case .noAnswer: return Output(status: 0, text: "", errors: "")
                case .unknownAnswer: return Output(status: 0, text: #"<?xml version="1.0"?><plist version="1.0"><dict><key>other</key><true/></dict></plist>"#, errors: "")
                case .failedAnswer: return Output(status: 1, text: #"<?xml version="1.0"?><plist version="1.0"><dict><key>encrypted</key><true/></dict></plist>"#, errors: "")
                case .oneToolMakesPlain, .bothMakePlain: break
                }
            }
            let makesPlain = lie == .bothMakePlain || lie == .plainCalledEncrypted || (lie == .oneToolMakesPlain && path == first)
            guard makesPlain, arguments.contains("create") else { return await DiskImageTool.run(path, arguments, input: input) }
            return await DiskImageTool.run(path, arguments.filter { !["-stdinpass", "-encryption", "AES-256", "--stdinpassphrase", "--encrypt"].contains($0) }, input: "")
        }
        return tool
    }

    @Test(.timeLimit(.minutes(3)), arguments: Lie.allCases) func onlyProvenEncryptionIsAccepted(_ lie: Lie) async throws {
        let library = try TestLibrary(), seen = Mutex<[[String]]>([]), real = DiskImageTool()
        let tool = Self.lying(lie) { arguments in seen.withLock { $0.append(arguments) } }
        defer { library.remove() }
        let container = library.folder.appending(path: "L.sparsebundle"), neighbor = library.folder.appending(path: "Other.sparsebundle")
        try FileManager.default.createDirectory(at: neighbor, withIntermediateDirectories: true)
        if lie == .oneToolMakesPlain {
            try await tool.create(container, name: "L", password: "AAAAA")
            #expect(await real.isEncrypted(container))
        } else {
            await #expect(throws: DiskImageFailure.notEncrypted) { try await tool.create(container, name: "L", password: "AAAAA") }
            #expect(!FileManager.default.fileExists(atPath: container.path))
        }
        #expect(FileManager.default.fileExists(atPath: neighbor.path))
        // Something already in that place is never taken for a failed attempt.
        await #expect(throws: DiskImageFailure.self) { try await tool.create(neighbor, name: "L", password: "AAAAA") }
        #expect(FileManager.default.fileExists(atPath: neighbor.path))
        // Wherever a trial opening took place, nothing is open or left there, and the password never was an argument.
        let used = seen.withLock { $0 }
        #expect(!used.joined().contains { $0.contains("AAAAA") })
        #expect(used.joined().filter { $0.contains("imageorg-check-") }.allSatisfy { !FileManager.default.fileExists(atPath: ($0 as NSString).deletingLastPathComponent) })
    }

    /// A plain image put in the library's place would open with any password.
    @MainActor @Test(.timeLimit(.minutes(3))) func aPlainImageInTheLibrarysPlaceIsRefused() async throws {
        let library = try TestLibrary(), tool = DiskImageTool(), passwords = FakePasswords()
        defer { library.remove() }
        let container = library.folder.appending(path: "L.sparsebundle")
        let made = await DiskImageTool.run("/usr/sbin/diskutil", ["image", "create", "blank", "--format", "UDSB", "--size", "100m", "--volumeName", "L", container.path], input: "")
        #expect(made.status == 0)
        try passwords.save("AAAAA", for: "one")
        try JSONEncoder().encode(VaultRecord(id: "one", container: container.path)).write(to: library.folder.appending(path: "library.json"))
        let vault = LibraryVault(home: library.folder, images: tool, passwords: passwords)
        try vault.readRecord()
        await #expect(throws: VaultProblem.notEncrypted) { try await vault.open() }
        await #expect(throws: VaultProblem.notEncrypted) { try await vault.open(container, password: "AAAAA") }
        #expect(!vault.isOpen && !tool.isOpen(vault.mountPoint))

        // Already open in the library's place, with the right id inside, as if left by a crash.
        try FileManager.default.createDirectory(at: vault.mountPoint, withIntermediateDirectories: true)
        _ = await DiskImageTool.run("/usr/sbin/diskutil", ["image", "attach", "--nobrowse", "--mountPoint", vault.mountPoint.path, container.path], input: "")
        #expect(tool.isOpen(vault.mountPoint))
        #expect(await tool.isOpen(vault.mountPoint, from: container))
        #expect(await !tool.isOpen(vault.mountPoint, from: library.folder.appending(path: "Other.sparsebundle")))
        try Data("one".utf8).write(to: vault.mountPoint.appending(path: "library-id"))
        try library.create(at: vault.mountPoint.appending(path: "library.sqlite"))
        await #expect(throws: VaultProblem.notEncrypted) { try await vault.open() }
        #expect(!vault.isOpen && !tool.isOpen(vault.mountPoint))
    }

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
