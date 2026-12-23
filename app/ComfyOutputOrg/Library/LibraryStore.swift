import Foundation
import Observation

/// `library.json` in the support folder. While it exists, the library is in the folder it names. The engine reads it too.
struct LibraryRecord: Codable, Equatable, Sendable {
    /// A library that was replaced by a checked copy and hasn't been moved to the Trash yet.
    struct Leftover: Codable, Equatable, Sendable {
        var folder: String
        /// Size and date of the library file when it was replaced. If they changed, it isn't the one that was copied.
        var size: Int64?
        var modified: Double?
    }
    /// 3 for an encrypted library, so that versions of the app that can't open one say so.
    var version = 2
    /// Also in the folder's `library-id`, so another library in that place is never taken for this one.
    var id: String
    var folder: String
    var leftovers: [Leftover]? = nil
}

/// Why the library isn't open.
enum LibraryProblem: Error, Equatable, Sendable {
    case driveMissing(String)
    case notFound(String)
    case notALibrary
    /// Version 1 kept the library in a disk image that the app made itself.
    case oldImage(String)
    /// Encrypted, and the Keychain doesn't have its key.
    case locked
    case damaged
    case failed(String)
}

/// Held while the app is open, so two copies of the app never move the same library.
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

/// Which folder the library is in: finding it, and replacing it with a checked copy somewhere else. Copying is the engine's job.
@MainActor @Observable
final class LibraryStore {
    /// The support folder. The library is here unless it was moved.
    let home: URL
    private(set) var record: LibraryRecord?
    @ObservationIgnored var lock: FileLock?
    @ObservationIgnored var moveToTrash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    /// Tests stop here to act out a crash or a failure.
    @ObservationIgnored var reached: (Step) async throws -> Void = { _ in }

    enum Step: CaseIterable, Sendable { case created, copied, checked, placed, switched }

    init(home: URL) { self.home = home }

    static let folderName = "Comfy Output Org Library"
    static let sealedFolderName = "Comfy Output Org Library (Encrypted)"
    static let oldFolderName = "Old Comfy Output Org Library"

    private var recordFile: URL { home.appending(path: "library.json") }
    private var setupFile: URL { home.appending(path: "library-setup.json") }
    var isMoved: Bool { record != nil }
    /// Also true for an encrypted library, which has a folder of its own there.
    var isAtHome: Bool { !isMoved || folder.deletingLastPathComponent().path == Self.real(home).path }
    var folder: URL { record.map { URL(fileURLWithPath: $0.folder) } ?? home }

    // MARK: Finding the library

    /// Reads the record. Nil means the library is in the support folder.
    func readRecord() throws(LibraryProblem) {
        let data: Data
        do {
            data = try Data(contentsOf: recordFile)
        } catch CocoaError.fileReadNoSuchFile {
            record = nil
            return
        } catch {
            throw .damaged
        }
        struct Version: Decodable { var version: Int; var container: String? }
        guard let found = try? JSONDecoder().decode(Version.self, from: data) else { throw .damaged }
        if found.version > 3 { throw .failed("This library was moved by a newer version of Comfy Output Org. Update the app, then open it again.") }
        if found.version == 1, let image = found.container { throw .oldImage(image) }
        guard let new = try? JSONDecoder().decode(LibraryRecord.self, from: data) else { throw .damaged }
        record = new
    }

    func takeLock() -> Bool {
        if lock == nil { lock = FileLock(home.appending(path: "library.lock")) }
        return lock != nil
    }

    /// Makes sure the library is where the record says. Never creates anything.
    func find() throws(LibraryProblem) {
        guard let record else { return }
        if isThere(record) { return }
        if let drive = LibraryPlace.missingDrive(of: record.folder) { throw .driveMissing(drive) }
        throw .notFound(record.folder)
    }

    private func isThere(_ record: LibraryRecord) -> Bool {
        let folder = URL(fileURLWithPath: record.folder)
        return Self.id(in: folder) == record.id && FileManager.default.fileExists(atPath: folder.appending(path: "library.sqlite").path)
    }

    /// False once the drive was pulled out. Looks in the background, because a sleeping drive takes a while to answer.
    func isStillThere() async -> Bool {
        guard let record else { return true }
        let files = ["library-id", "library.sqlite"].map { "\(record.folder)/\($0)" }
        return await Task.detached { files.allSatisfy(FileManager.default.fileExists(atPath:)) }.value
    }

    /// Uses a library that is already in a folder. The user may pick that folder or the one around it.
    func use(_ chosen: URL) throws(LibraryProblem) {
        let chosen = Self.real(chosen)
        if let problem = LibraryPlace.problem(with: chosen) { throw .failed(problem) }
        guard let folder = [chosen, chosen.appending(path: Self.sealedFolderName), chosen.appending(path: Self.folderName)].first(where: { FileManager.default.fileExists(atPath: $0.appending(path: "library.sqlite").path) }) else { throw .notALibrary }
        if folder.path == Self.real(home).path { return try useHome() }
        if !Self.isSealed(folder) {  // or its key is needed first
            do { _ = try LibraryDatabase(path: folder.appending(path: "library.sqlite").path) } catch { throw .notALibrary }
        }
        do {
            var id = Self.id(in: folder)
            if id == nil {  // copied here by hand
                id = UUID().uuidString
                try Data(id!.utf8).write(to: folder.appending(path: "library-id"))
            }
            try save(LibraryRecord(id: id!, folder: folder.path, leftovers: id == record?.id ? record?.leftovers : nil))
        } catch {
            throw .failed("The library’s place couldn’t be saved: \(error.localizedDescription)")
        }
    }

    var homeHasLibrary: Bool { FileManager.default.fileExists(atPath: home.appending(path: "library.sqlite").path) }

    /// Goes back to the support folder, whatever is in it. The library in the other folder stays there.
    func useHome() throws(LibraryProblem) {
        guard unlink(recordFile.path) == 0 || errno == ENOENT else { throw .failed("The library’s settings couldn’t be changed.") }
        record = nil
    }

    /// The one true spelling of a path. The engine compares and stores paths this way.
    static func real(_ url: URL) -> URL {
        guard let path = realpath(url.path, nil) else { return url }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }

    private static func id(in folder: URL) -> String? {
        let text = (try? String(contentsOf: folder.appending(path: "library-id"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }

    static func isSealed(_ folder: URL) -> Bool { FileManager.default.fileExists(atPath: folder.appending(path: LibrarySeal.infoName).path) }

    private func save(_ new: LibraryRecord) throws {
        var new = new
        new.version = Self.isSealed(URL(fileURLWithPath: new.folder)) ? 3 : 2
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

    // MARK: A new copy

    /// What a move has made so far, so an interrupted one can be cleared away.
    private struct Setup: Codable {
        var id: String
        /// The new folder, before and after it gets its final name.
        var incoming: String
        /// Nil when the library goes back to the support folder.
        var final: String?
        /// Set while files are being put in the support folder.
        var isPlacing = false
    }

    struct Draft: Sendable {
        let id: String
        /// Where the engine puts the copy.
        let incoming: URL
        /// Where the library will be. Nil for the support folder.
        let final: URL?
    }

    struct MoveFailure: Error { let text: String }

    /// Makes an empty folder for the copy inside `parent`, or inside the support folder when that is nil.
    /// `seal` makes it an encrypted copy. That always gets a folder of its own, also in the support folder.
    func draft(in parent: URL?, seal: LibrarySeal.Info? = nil) async throws -> Draft {
        guard takeLock() else { throw MoveFailure(text: "Another copy of Comfy Output Org is open. Quit it, then try again.") }
        clearInterruptedMove()
        let files = FileManager.default, id = UUID().uuidString, parent = (parent ?? (seal == nil ? nil : home)).map(Self.real)
        let name = seal == nil ? Self.folderName : Self.sealedFolderName
        var final: URL?
        if let parent {
            var place = parent.appending(path: name), n = 1
            while files.fileExists(atPath: place.path) { n += 1; place = parent.appending(path: "\(name) \(n)") }
            final = place
        }
        let incoming = (parent ?? home).appending(path: "\(Self.folderName) \(id.prefix(8)) (incomplete)")
        try Self.write(Setup(id: id, incoming: incoming.path, final: final?.path), to: setupFile)
        try files.createDirectory(at: incoming, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data().write(to: Self.mark(id, in: incoming))
        if final != nil {
            try Data(id.utf8).write(to: incoming.appending(path: "library-id"))
        }
        if let seal { try Self.write(seal, to: incoming.appending(path: LibrarySeal.infoName)) }
        try await reached(.created)
        return Draft(id: id, incoming: incoming, final: final)
    }

    /// Makes the checked copy the library. Until the record changes, anything can fail or crash and the old library stays in use.
    /// Returns the folder that an unused library in the support folder was put in, if there was one.
    func adopt(_ draft: Draft, replacing old: LibraryRecord.Leftover) async throws -> URL? {
        let files = FileManager.default
        if let final = draft.final {
            guard !files.fileExists(atPath: final.path), rename(draft.incoming.path, final.path) == 0 else { throw MoveFailure(text: "The new library folder couldn’t be given its name.") }
            try await reached(.placed)
            try save(LibraryRecord(id: draft.id, folder: final.path, leftovers: (record?.leftovers ?? []).filter { $0.folder != old.folder } + [old]))
            try? files.removeItem(at: Self.mark(draft.id, in: final))
            try? files.removeItem(at: setupFile)
            return nil
        }
        guard isMoved else { throw MoveFailure(text: "The library is already there.") }
        var setAside: URL?
        let present = Self.files(in: home)
        if !present.isEmpty {
            let date = Date.now.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
                                                    timeZone: .current, calendar: .current))
            let folder = home.appending(path: "Earlier Library \(date)")
            try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for file in present { try files.moveItem(at: file, to: folder.appending(path: file.lastPathComponent)) }
            setAside = folder
        }
        try Self.write(Setup(id: draft.id, incoming: draft.incoming.path, isPlacing: true), to: setupFile)
        for file in ["library.sqlite", "sources", PreviewStore.folderName] where files.fileExists(atPath: draft.incoming.appending(path: file).path) {
            try files.moveItem(at: draft.incoming.appending(path: file), to: home.appending(path: file))
        }
        try await reached(.placed)
        do { try useHome() } catch { throw MoveFailure(text: "The library’s settings couldn’t be changed.") }
        try? files.removeItem(at: draft.incoming)
        try? files.removeItem(at: setupFile)
        return setAside
    }

    /// A file in a new folder until it is in use. Only a folder with this file is ever removed.
    private static func mark(_ id: String, in folder: URL) -> URL { folder.appending(path: "comfy-setup-\(id)") }

    /// Clears away what an interrupted move left. Only ever removes what that move made itself.
    func clearInterruptedMove() {
        guard let data = try? Data(contentsOf: setupFile), let setup = try? JSONDecoder().decode(Setup.self, from: data) else { return }
        let files = FileManager.default
        if setup.id == record?.id {  // stopped right after the switch, so the folder is the library now
            try? files.removeItem(at: Self.mark(setup.id, in: folder))
        } else {
            for url in [setup.incoming, setup.final].compactMap({ $0 }).map({ URL(fileURLWithPath: $0) }) where files.fileExists(atPath: Self.mark(setup.id, in: url).path) {
                try? files.removeItem(at: url)
            }
            // The moved library is still in use, so these are copies of it that were never needed.
            if setup.isPlacing, isMoved { for file in Self.files(in: home) { try? files.removeItem(at: file) } }
        }
        try? files.removeItem(at: setupFile)
    }

    // MARK: What was replaced

    /// Everything the app keeps in a library folder. Other files there are never touched.
    private static func files(in folder: URL) -> [URL] {
        ["library.sqlite", "library.sqlite-wal", "library.sqlite-shm", "sources", PreviewStore.folderName].map { folder.appending(path: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Taken after everything was written to the main file, and while nothing else can save to it.
    func leftover() -> LibraryRecord.Leftover {
        let info = Self.stamp(folder.appending(path: "library.sqlite"))
        return LibraryRecord.Leftover(folder: folder.path, size: info?.size, modified: info?.modified)
    }

    private static func stamp(_ file: URL) -> (size: Int64, modified: Double)? {
        guard let info = try? FileManager.default.attributesOfItem(atPath: file.path), let size = info[.size] as? Int64, let date = info[.modificationDate] as? Date else { return nil }
        return (size, date.timeIntervalSinceReferenceDate)
    }

    /// Old libraries that can still be moved to the Trash.
    var leftovers: [LibraryRecord.Leftover] {
        (record?.leftovers ?? []).filter { old in
            let folder = URL(fileURLWithPath: old.folder)
            return !Self.files(in: folder).isEmpty || FileManager.default.fileExists(atPath: folder.appending(path: Self.oldFolderName).path)
        }
    }

    /// Moves a replaced library to the Trash. Returns why it stayed, if it did.
    func trash(_ old: LibraryRecord.Leftover) -> String? {
        let place = URL(fileURLWithPath: old.folder), files = FileManager.default
        guard place.path != folder.path else { return "It is the library in use." }
        let file = place.appending(path: "library.sqlite"), bundle = place.appending(path: Self.oldFolderName)
        do {
            if files.fileExists(atPath: file.path) {
                guard let now = Self.stamp(file), now.size == old.size, now.modified == old.modified,
                      (Self.stamp(place.appending(path: "library.sqlite-wal"))?.size ?? 0) == 0 else {
                    return "It changed after it was copied, so it may hold something the library in use doesn’t."
                }
            }
            var found = Self.files(in: place)
            if place.path != home.path {  // the small files that only a moved library has
                found += ["library-id", LibrarySeal.infoName, "borrowed.json", "borrowed\(LibrarySeal.ending)", "work"].map { place.appending(path: $0) }.filter { files.fileExists(atPath: $0.path) }
            }
            if !found.isEmpty || files.fileExists(atPath: bundle.path) {
                // One folder, so it is one item in the Trash. If this stops halfway, the next try carries on.
                try files.createDirectory(at: bundle, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                for url in found { try files.moveItem(at: url, to: bundle.appending(path: url.lastPathComponent)) }
                try moveToTrash(bundle)
            }
            if place.path != home.path { rmdir(place.path) }  // does nothing when the user keeps other files there
        } catch {
            return "macOS couldn’t move it to the Trash: \(error.localizedDescription)"
        }
        if var record {
            record.leftovers = (record.leftovers ?? []).filter { $0 != old }
            try? save(record)
        }
        return nil
    }
}
