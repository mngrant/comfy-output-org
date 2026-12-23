import Foundation
import Observation

/// `library.json` in the support folder. While it exists, the library is the encrypted one it names. The engine reads it too.
struct VaultRecord: Codable, Equatable, Sendable {
    /// A library that was replaced by a checked copy and hasn't been moved to the Trash yet.
    struct Leftover: Codable, Equatable, Sendable {
        var isEncrypted: Bool
        var path: String
        /// Size and date of the library file when it was replaced. If they changed, it isn't the one that was copied.
        var size: Int64?
        var modified: Double?
    }
    var version = 1
    var id: String
    var container: String
    var leftovers: [Leftover]? = nil
}

/// Why the encrypted library isn't open.
enum VaultProblem: Error, Equatable, Sendable {
    case driveMissing(String)
    case notFound(String)
    case needsPassword
    case wrongPassword
    case openElsewhere(String)
    case anotherApp
    case notALibrary
    case notEncrypted
    case damaged
    case failed(String)
}

/// Held while the app is open, so two copies of the app never open or close the same encrypted library.
final class FileLock: Sendable {
    private let descriptor: Int32

    init?(_ file: URL) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        descriptor = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { close(descriptor); return nil }
    }

    deinit { close(descriptor) }
}

/// The encrypted library's disk image: opening, closing, replacing. Copying what is inside is the engine's job.
@MainActor @Observable
final class LibraryVault {
    let home: URL
    private(set) var record: VaultRecord?
    private(set) var isOpen = false
    /// The library picked with Locate, while it waits for its password.
    private(set) var candidate: URL?
    @ObservationIgnored let images: any DiskImaging
    @ObservationIgnored let passwords: any PasswordStoring
    /// Kept only while the library is open, so moving it doesn't need the Keychain again.
    @ObservationIgnored private var password: String?
    @ObservationIgnored var lock: FileLock?
    @ObservationIgnored var moveToTrash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    /// How long to wait between tries to close a busy volume.
    @ObservationIgnored var closePause = Duration.milliseconds(500)
    /// Tests stop here to act out a crash or a failure.
    @ObservationIgnored var reached: (Step) async throws -> Void = { _ in }

    enum Step: CaseIterable, Sendable { case created, opened, copied, reopened, checked, closedOld, renamed, mounted, placed, switched }

    init(home: URL, images: any DiskImaging, passwords: any PasswordStoring) {
        self.home = home
        self.images = images
        self.passwords = passwords
    }

    static let fileName = "Comfy Output Org Library"
    static let oldFolderName = "Old Unencrypted Library"

    /// Always the same place, because the library remembers the full paths of its source photo copies.
    var mountPoint: URL { home.appending(path: "Unlocked/Library") }
    private var setupMountPoint: URL { home.appending(path: "Unlocked/Setup") }
    private var recordFile: URL { home.appending(path: "library.json") }
    private var setupFile: URL { home.appending(path: "library-setup.json") }
    var isEncrypted: Bool { record != nil }
    var drive: String? { record.flatMap { LibraryPlace.missingDrive(of: $0.container) } }

    // MARK: Opening and closing

    /// Reads the record. Nil means a plain library.
    func readRecord() throws(VaultProblem) {
        let data: Data
        do {
            data = try Data(contentsOf: recordFile)
        } catch CocoaError.fileReadNoSuchFile {
            record = nil
            return
        } catch {
            throw .damaged
        }
        guard let found = try? JSONDecoder().decode(VaultRecord.self, from: data) else { throw .damaged }
        guard found.version == 1 else { throw .failed("This library was set up by a newer version of Comfy Output Org. Update the app, then open it again.") }
        record = found
    }

    func takeLock() -> Bool {
        if lock == nil { lock = FileLock(home.appending(path: "library.lock")) }
        return lock != nil
    }

    /// Opens the library in the record, or the one the user picked. Never creates anything inside it.
    /// - Parameter typed: The recovery password. Without it the Keychain is asked.
    func open(_ chosen: URL? = nil, password typed: String? = nil) async throws(VaultProblem) {
        candidate = chosen
        guard let container = chosen ?? record.map({ URL(fileURLWithPath: $0.container) }) else { return }
        guard takeLock() else { throw .anotherApp }
        if images.isOpen(mountPoint) {
            // Left open by a crash. Use it only if it is the right one. Otherwise it is closed and opened again.
            if chosen == nil, let id = insideID(mountPoint), id == record?.id, await images.isEncrypted(container), await images.isOpen(mountPoint, from: container) {
                password = typed ?? (try? passwords.password(for: id)) ?? nil
                isOpen = true
                return
            }
            guard await close() else { throw .failed("Another library is still open. Restart this Mac, then try again.") }
        }
        guard FileManager.default.fileExists(atPath: container.path) else {
            if let drive = LibraryPlace.missingDrive(of: container.path) { throw .driveMissing(drive) }
            throw .notFound(container.path)
        }
        var secret = typed.map(RecoveryPassword.tidy)
        if secret == nil, let id = record?.id { secret = (try? passwords.password(for: id)) ?? nil }
        guard let secret, !secret.isEmpty else { throw .needsPassword }
        do {
            try await images.attach(container, at: mountPoint, password: secret)
        } catch DiskImageFailure.wrongPassword {
            throw .wrongPassword
        } catch DiskImageFailure.notEncrypted {
            throw .notEncrypted
        } catch DiskImageFailure.openElsewhere(let place) {
            throw .openElsewhere(place)
        } catch DiskImageFailure.failed(let reason) {
            throw .failed("macOS couldn’t open the encrypted library: \(reason)")
        } catch {
            throw .failed("macOS couldn’t open the encrypted library.")
        }
        guard let id = insideID(mountPoint), FileManager.default.fileExists(atPath: mountPoint.appending(path: "library.sqlite").path) else {
            await close()
            throw .notALibrary
        }
        if id != record?.id || container.path != record?.container {
            do {
                try save(VaultRecord(id: id, container: container.path, leftovers: id == record?.id ? record?.leftovers : nil))
            } catch {
                await close()
                throw .failed("The library’s new place couldn’t be saved. Check that this Mac’s disk isn’t full.")
            }
        }
        if typed != nil { try? passwords.save(secret, for: id) }  // if this fails, the password is asked for again next time
        password = secret
        candidate = nil
        isOpen = true
    }

    /// Closes the volume. The database has to be closed first. Another program that is only looking gets a few seconds.
    @discardableResult
    func close() async -> Bool { await close(mountPoint) }

    private func close(_ place: URL) async -> Bool {
        for attempt in 0..<6 {
            if (try? await images.detach(place, force: attempt == 5)) != nil { break }
            try? await Task.sleep(for: closePause)
        }
        let closed = !images.isOpen(place)
        if closed, place == mountPoint { isOpen = false; password = nil }
        return closed
    }

    /// False once the drive was pulled out or something else closed the volume. Looks in the background, because a sleeping drive takes a while to answer.
    func isStillThere() async -> Bool {
        guard let record else { return true }
        let images = images, mountPoint = mountPoint
        return await Task.detached { images.isOpen(mountPoint) && FileManager.default.fileExists(atPath: record.container) }.value
    }

    private func insideID(_ place: URL) -> String? {
        (try? String(contentsOf: place.appending(path: "library-id"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save(_ new: VaultRecord) throws {
        try Self.write(new, to: recordFile)
        record = new
    }

    /// On disk completely before it takes the old file's place, so a crash leaves one or the other.
    private static func write(_ value: some Encodable, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent)-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        do {
            let file = try FileHandle(forWritingTo: temporary)
            try file.write(contentsOf: JSONEncoder().encode(value))
            try file.synchronize()
            try file.close()
            guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    // MARK: A new encrypted copy

    /// What a setup has made so far, so an interrupted one can be cleared away.
    private struct Setup: Codable {
        var id: String
        /// The new disk image, before and after it gets its final name.
        var container: String?
        var final: String?
        /// The folder of a new plain copy, and whether it was being put in place.
        var incoming: String?
        var isPlacing: Bool?
    }

    struct Draft: Sendable {
        let id: String
        fileprivate(set) var container: URL
        let final: URL
        /// Where the engine puts the copy.
        let place: URL
        fileprivate let password: String
    }

    struct SetupFailure: Error { let text: String }

    /// Makes an empty encrypted image in `folder` and opens it beside the current library.
    func draft(in folder: URL, password: String) async throws -> Draft {
        guard takeLock() else { throw SetupFailure(text: "Another copy of Comfy Output Org is open. Quit it, then try again.") }
        await clearInterruptedSetup()
        guard !images.isOpen(setupMountPoint) else { throw SetupFailure(text: "An earlier setup is still open. Restart this Mac, then try again.") }
        let files = FileManager.default, id = UUID().uuidString
        var final = folder.appending(path: "\(Self.fileName).sparsebundle"), n = 1
        while files.fileExists(atPath: final.path) { n += 1; final = folder.appending(path: "\(Self.fileName) \(n).sparsebundle") }
        let container = folder.appending(path: "\(Self.fileName) \(id.prefix(8)) (incomplete).sparsebundle")
        try Self.write(Setup(id: id, container: container.path, final: final.path), to: setupFile)
        do {
            try await images.create(container, name: Self.fileName, password: password)
            try Data().write(to: Self.mark(id, in: container))
            try await reached(.created)
            try await images.attach(container, at: setupMountPoint, password: password)
        } catch DiskImageFailure.failed(let reason) {
            throw SetupFailure(text: "The encrypted library couldn’t be created: \(reason)")
        } catch DiskImageFailure.notEncrypted {
            throw SetupFailure(text: "macOS couldn’t confirm that the new library is encrypted, so it won’t be used. The library is unchanged.")
        } catch is DiskImageFailure {
            throw SetupFailure(text: "The encrypted library couldn’t be opened after it was created.")
        }
        try Data(id.utf8).write(to: setupMountPoint.appending(path: "library-id"))
        try Data().write(to: setupMountPoint.appending(path: ".metadata_never_index"))
        try await reached(.opened)
        return Draft(id: id, container: container, final: final, place: setupMountPoint, password: password)
    }

    /// Closes the copy and opens it again with the password as the Keychain returns it. That proves both before anything depends on them.
    func reopen(_ draft: Draft) async throws {
        do {
            try passwords.save(draft.password, for: draft.id)
        } catch {
            throw SetupFailure(text: "\((error as? KeychainFailure)?.errorDescription ?? "The password couldn’t be saved in this Mac’s Keychain.") The library is unchanged.")
        }
        guard let saved = (try? passwords.password(for: draft.id)) ?? nil, saved == draft.password else {
            throw SetupFailure(text: "The password couldn’t be read back from this Mac’s Keychain. The library is unchanged.")
        }
        guard await close(setupMountPoint) else { throw SetupFailure(text: "The new library couldn’t be closed to check it. Try again.") }
        do {
            try await images.attach(draft.container, at: setupMountPoint, password: saved)
        } catch {
            throw SetupFailure(text: "The new library couldn’t be opened again to check it, so it won’t be used. The library is unchanged.")
        }
        guard insideID(setupMountPoint) == draft.id else { throw SetupFailure(text: "The new library couldn’t be checked, so it won’t be used. The library is unchanged.") }
        try await reached(.reopened)
    }

    /// Makes the checked copy the library. Everything before the last line can fail or crash and the old library stays in use.
    func adopt(_ draft: Draft, replacing leftover: VaultRecord.Leftover) async throws {
        guard await close(setupMountPoint) else { throw SetupFailure(text: "The new library is in use by another program. Try again.") }
        if isEncrypted {
            guard await close() else { throw SetupFailure(text: "The library is in use by another program. Try again.") }
        }
        try await reached(.closedOld)
        guard !FileManager.default.fileExists(atPath: draft.final.path), rename(draft.container.path, draft.final.path) == 0 else { throw SetupFailure(text: "The new library couldn’t be given its name.") }
        try await reached(.renamed)
        do {
            try await images.attach(draft.final, at: mountPoint, password: draft.password)
        } catch {
            throw SetupFailure(text: "The new library couldn’t be opened in its place.")
        }
        guard insideID(mountPoint) == draft.id else { throw SetupFailure(text: "The new library couldn’t be opened in its place.") }
        try await reached(.mounted)
        try save(VaultRecord(id: draft.id, container: draft.final.path, leftovers: (record?.leftovers ?? []) + [leftover]))
        password = draft.password
        isOpen = true
        try? FileManager.default.removeItem(at: Self.mark(draft.id, in: draft.final))
        try? FileManager.default.removeItem(at: setupFile)
    }

    /// After a setup failed: removes the unfinished copy and opens the library that is still in use.
    func abandonSetup() async throws(VaultProblem) {
        await clearInterruptedSetup()
        if isEncrypted, !isOpen { try await open() }
    }

    /// A file in the image's bundle until it is in use. Only an image with this file is ever removed.
    private static func mark(_ id: String, in container: URL) -> URL { container.appending(path: "comfy-setup-\(id)") }

    /// Clears away what an interrupted setup left. Only ever removes files that setup made itself.
    func clearInterruptedSetup() async {
        guard let data = try? Data(contentsOf: setupFile), let setup = try? JSONDecoder().decode(Setup.self, from: data) else { return }
        let files = FileManager.default
        if images.isOpen(setupMountPoint) { _ = await close(setupMountPoint) }
        if setup.id != record?.id, setup.incoming == nil {
            if images.isOpen(mountPoint), insideID(mountPoint) == setup.id { await close() }  // stopped just before the switch
            for url in [setup.container, setup.final].compactMap({ $0 }).map({ URL(fileURLWithPath: $0) }) where files.fileExists(atPath: Self.mark(setup.id, in: url).path) {
                try? files.removeItem(at: url)
            }
            try? passwords.remove(for: setup.id)
        }
        if let incoming = setup.incoming {
            if (incoming as NSString).deletingLastPathComponent == home.path { try? files.removeItem(atPath: incoming) }
            // The encrypted library is still in use, so these are copies of it that were never needed.
            if setup.isPlacing == true, isEncrypted { for file in plainFiles { try? files.removeItem(at: file) } }
        }
        try? files.removeItem(at: setupFile)
    }

    // MARK: A new plain copy

    private var plainFiles: [URL] { ["library.sqlite", "library.sqlite-wal", "library.sqlite-shm", "sources"].map { home.appending(path: $0) } }

    func plainDraft() async throws -> URL {
        await clearInterruptedSetup()
        let id = UUID().uuidString, incoming = home.appending(path: "Incoming-\(id)")
        try Self.write(Setup(id: id, incoming: incoming.path), to: setupFile)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try await reached(.created)
        return incoming
    }

    /// Makes a checked plain copy the library. Returns where the encrypted one is, and the folder an unencrypted library that was here went to.
    func adoptPlain(_ incoming: URL) async throws -> (encrypted: URL, setAside: URL?) {
        guard let old = record else { throw SetupFailure(text: "The library isn’t encrypted.") }
        guard await close() else { throw SetupFailure(text: "The library is in use by another program. Try again.") }
        try await reached(.closedOld)
        let files = FileManager.default
        var setAside: URL?
        let present = plainFiles.filter { files.fileExists(atPath: $0.path) }
        if !present.isEmpty {
            let date = Date.now.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
                                                    timeZone: .current, calendar: .current))
            let folder = home.appending(path: "Earlier Library \(date)")
            try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for file in present { try files.moveItem(at: file, to: folder.appending(path: file.lastPathComponent)) }
            setAside = folder
        }
        try Self.write(Setup(id: old.id, incoming: incoming.path, isPlacing: true), to: setupFile)
        for file in ["library.sqlite", "sources"] where files.fileExists(atPath: incoming.appending(path: file).path) {
            try files.moveItem(at: incoming.appending(path: file), to: home.appending(path: file))
        }
        try await reached(.placed)
        guard unlink(recordFile.path) == 0 else { throw SetupFailure(text: "The library’s settings couldn’t be changed.") }
        record = nil
        password = nil
        try? files.removeItem(at: incoming)
        try? files.removeItem(at: setupFile)
        return (URL(fileURLWithPath: old.container), setAside)
    }

    /// The password of the open library, for making another encrypted copy with it.
    func currentPassword() -> String? { password ?? record.flatMap { (try? passwords.password(for: $0.id)) ?? nil } }

    // MARK: What was replaced

    /// Taken after everything was written to the main file, and while nothing else can save to it.
    func leftover() -> VaultRecord.Leftover {
        if let record { return VaultRecord.Leftover(isEncrypted: true, path: record.container) }
        let info = stamp(home.appending(path: "library.sqlite"))
        return VaultRecord.Leftover(isEncrypted: false, path: home.path, size: info?.size, modified: info?.modified)
    }

    private func stamp(_ file: URL) -> (size: Int64, modified: Double)? {
        guard let info = try? FileManager.default.attributesOfItem(atPath: file.path), let size = info[.size] as? Int64, let date = info[.modificationDate] as? Date else { return nil }
        return (size, date.timeIntervalSinceReferenceDate)
    }

    private func files(of leftover: VaultRecord.Leftover) -> [URL] {
        let all = leftover.isEncrypted ? [URL(fileURLWithPath: leftover.path)] : plainFiles + [home.appending(path: Self.oldFolderName)]
        return all.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Old libraries that can still be moved to the Trash.
    var leftovers: [VaultRecord.Leftover] { (record?.leftovers ?? []).filter { !files(of: $0).isEmpty } }

    /// Moves a replaced library to the Trash. Returns why it stayed, if it did.
    func trash(_ leftover: VaultRecord.Leftover) -> String? {
        guard var record, isOpen else { return "The encrypted library isn’t open." }
        let manager = FileManager.default, found = files(of: leftover)
        do {
            if leftover.isEncrypted {
                guard leftover.path != record.container else { return "It is the library in use." }
                for url in found { try moveToTrash(url) }
            } else if !found.isEmpty {
                let file = home.appending(path: "library.sqlite"), folder = home.appending(path: Self.oldFolderName)
                if manager.fileExists(atPath: file.path) {
                    let now = stamp(file)
                    guard let now, now.size == leftover.size, now.modified == leftover.modified, (stamp(home.appending(path: "library.sqlite-wal"))?.size ?? 0) == 0 else {
                        return "It changed after it was copied, so it may hold something the encrypted library doesn’t."
                    }
                }
                // One folder, so it is one item in the Trash. If this stops halfway, the next try carries on.
                try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                for url in found where url.lastPathComponent != Self.oldFolderName {
                    try manager.moveItem(at: url, to: folder.appending(path: url.lastPathComponent))
                }
                try moveToTrash(folder)
            }
        } catch {
            return "macOS couldn’t move it to the Trash: \(error.localizedDescription)"
        }
        record.leftovers = (record.leftovers ?? []).filter { $0 != leftover }
        try? save(record)
        return nil
    }
}
