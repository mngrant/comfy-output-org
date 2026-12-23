import AppKit
import SwiftUI

/// What a move of the library did, for the end of the sheet and the status bar.
struct LibrarySummary: Equatable, Sendable {
    var title: String
    var lines: [String] = []
    /// Files that stayed where they were, and why.
    var kept: [String] = []
    var usedTrash = false
    var isProblem = false
}

/// Everything the user chose in the one sheet.
struct LibraryMove: Sendable {
    enum Kind: Sendable { case encrypt, relocate, decrypt }
    var kind: Kind
    /// For the encrypted library. Decrypting always goes back to the usual place.
    var folder: URL?
    /// The new recovery password. Moving an encrypted library keeps the one it has.
    var password: String?
    var trashesOld = false
    /// Also stops saving new ones, because they would only come back.
    var trashesSidecars = false
    /// Stop a running job first, instead of waiting for it.
    var stopsJob = false
}

extension AppModel {
    // MARK: Opening and closing

    /// Gets the library file ready to open. False when it can't be, and then the screen says why.
    func openLibraryFile(_ chosen: URL? = nil, password: String? = nil) async -> Bool {
        guard !location.isFixed else { loadBorrowed(); return true }
        do throws(VaultProblem) {
            do {
                try vault.readRecord()
                // A plain library can still be open twice, as before. Then the other copy may be in the middle of a setup.
                if vault.takeLock() { await vault.clearInterruptedSetup() }
            } catch {
                if chosen == nil { throw error }  // choosing a library again is the way out of a damaged record
            }
            try await vault.open(chosen, password: password)
        } catch {
            phase = .locked(error)
            return false
        }
        location = location.with(library: vault.isEncrypted ? vault.mountPoint : location.home)
        clearWorkFiles()
        loadBorrowed()
        watchLibrary()
        return true
    }

    /// Opens an encrypted library with its recovery password, or one the user picked because it moved.
    /// Returns what went wrong, for the screen that asked. A plain library stays in use if this fails.
    func unlock(_ chosen: URL? = nil, password: String? = nil) async -> VaultProblem? {
        guard job == nil, phase != .moving, phase != .starting else { return .failed("Another task is still running. Wait for it to finish, then try again.") }
        let wasReady = phase == .ready
        if wasReady {
            await quiet()
            await closeDatabase()
        }
        phase = .starting
        guard await openLibraryFile(chosen, password: password) else {
            guard case .locked(let problem) = phase else { return nil }
            if wasReady { await start() }
            return problem
        }
        // The library may come from another Mac, where its source photos had another path.
        if case .failed(let text) = await run("Opening the library", ["init"]) {
            phase = .needsEngine(text)
            return nil
        }
        await start()
        return nil
    }

    /// Waits for every change to be saved and every quiet job to end.
    private func quiet() async {
        while let task = backgroundTask { await task.value }
        await finishWrites()
    }

    private func closeDatabase() async {
        try? await database?.checkpoint()
        database = nil
    }

    /// Called at quit, after a running job was asked to stop. A plain library needs nothing.
    func closeLibraryFile(patience: Duration = .seconds(90)) async {
        guard vault.isEncrypted || phase == .moving else { return }
        libraryWatch?.cancel()
        // The engine finishes its current image first. Closing under it would lose that image.
        let deadline = ContinuousClock.now + patience
        while true {
            let isRunning = await engine.isRunning
            if job == nil, !isRunning { break }
            if ContinuousClock.now > deadline { await engine.kill() }
            if ContinuousClock.now > deadline + .seconds(10) { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        await quiet()
        await closeDatabase()
        await vault.close()
    }

    /// Notices a drive that was pulled out.
    private func watchLibrary() {
        libraryWatch?.cancel()
        guard vault.isEncrypted else { return }
        libraryWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if Task.isCancelled { return }
                await self?.checkLibraryIsThere()
            }
        }
    }

    func checkLibraryIsThere() async {
        guard phase == .ready, vault.isEncrypted, await !vault.isStillThere(), phase == .ready else { return }
        libraryWatch?.cancel()
        let problem = vault.drive.map(VaultProblem.driveMissing) ?? .failed("The library was closed by another program or its drive stopped responding.")
        phase = .locked(problem)
        closeViewer()
        sheet = nil
        await engine.kill()
        database = nil
        await vault.close()
    }

    // MARK: Encrypting, moving and decrypting

    /// The whole flow: copy, check, switch, then the cleanup the user agreed to. Until the switch, the library in use isn't changed.
    func moveLibrary(_ move: LibraryMove) async {
        librarySummary = nil
        if job != nil, move.stopsJob { stopJob() }
        while job != nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard phase == .ready, !location.isFixed else {
            librarySummary = LibrarySummary(title: "The library wasn’t changed", lines: ["It isn’t open right now. The main window shows why."], isProblem: true)
            return
        }
        let title = switch move.kind {
        case .encrypt: "Encrypting the library"
        case .relocate: "Moving the library"
        case .decrypt: "Removing encryption"
        }
        job = Job(title: title, step: "getting ready")
        phase = .moving
        libraryWatch?.cancel()
        await quiet()
        let sidecars = setting("sidecar_location"), choice = organizeChoice
        await closeDatabase()

        var summary: LibrarySummary
        do {
            summary = try await switchLibrary(move)
        } catch {
            let wasStopped = error is Stopped || job?.isStopping == true
            try? await vault.abandonSetup()
            await start()
            job = nil
            librarySummary = LibrarySummary(title: wasStopped ? "Stopped" : "The library wasn’t changed",
                                            lines: [wasStopped ? "Your library is as it was." : (error as? LibraryVault.SetupFailure)?.text ?? Self.plain(error)], isProblem: true)
            if move.kind == .encrypt { librarySummary?.lines.append("The recovery password you just saved isn’t in use. You get a new one next time.") }
            return announce()
        }

        // The new library is in use from here on. Nothing below can undo that.
        location = location.with(library: vault.isEncrypted ? vault.mountPoint : location.home)
        saveBorrowed()
        await start()
        guard phase == .ready else {
            job = nil
            summary.lines.append("It couldn’t be opened again just now. The main window shows why. Nothing was moved to the Trash.")
            summary.isProblem = true
            librarySummary = summary
            return
        }
        organizeChoice = choice
        if move.kind == .encrypt { setSetting("sidecar_location", move.trashesSidecars ? "off" : sidecars) }
        await finishWrites()
        if move.trashesOld, move.kind != .decrypt, let old = vault.leftovers.last { trashOldLibrary(old, into: &summary) }
        if move.trashesSidecars { await trashSidecars(into: &summary) }
        job = nil
        finish(&summary)
    }

    private struct Stopped: Error {}

    /// Everything up to and including the switch. Throws with the old library still in place.
    private func switchLibrary(_ move: LibraryMove) async throws -> LibrarySummary {
        func part(_ step: String, _ arguments: [String]) async throws -> JSONValue {
            job?.step = step
            job?.done = 0
            job?.total = nil
            switch await run("", arguments, partFrom: 0) {
            case .finished(let result, _): return result
            case .cancelled: throw Stopped()
            case .failed(let text): throw LibraryVault.SetupFailure(text: text)
            }
        }
        func checkStop() throws { if job?.isStopping == true { throw Stopped() } }

        // Until the switch, nothing else can save to the library, such as the engine in Terminal. Reading still works.
        let hold = try SQLiteConnection(path: location.database.path)
        try hold.execute("BEGIN IMMEDIATE")
        libraryHold = hold
        defer { hold.close(); libraryHold = nil }

        var copied: JSONValue
        var summary: LibrarySummary
        if move.kind == .decrypt {
            let incoming = try await vault.plainDraft()
            let paths = ["--to", incoming.path, "--opens-at", location.home.path]
            _ = try await part("copying", ["copy-library"] + paths)
            try await vault.reached(.copied)
            copied = try await part("checking the copy", ["check-library"] + paths)
            try await vault.reached(.checked)
            try checkStop()
            job?.step = "switching over"
            hold.close()
            let (encrypted, setAside) = try await vault.adoptPlain(incoming)
            summary = LibrarySummary(title: "Encryption is off", lines: ["The library is in its usual place on this Mac, and it can be read without a password."])
            if move.trashesOld {
                do {
                    try vault.moveToTrash(encrypted)
                    summary.lines.append("The encrypted copy is in the Trash.")
                    summary.usedTrash = true
                } catch {
                    summary.kept.append("\(encrypted.path): macOS couldn’t move it to the Trash.")
                }
            } else {
                summary.lines.append("The encrypted copy is still at \(encrypted.path).")
            }
            if let setAside { summary.kept.append("\(setAside.lastPathComponent): an older unencrypted library was in that place. It is in the same folder now.") }
        } else {
            guard let folder = move.folder, let password = move.kind == .encrypt ? move.password : vault.currentPassword() else {
                throw LibraryVault.SetupFailure(text: "The recovery password isn’t in this Mac’s Keychain. Quit, open the library with the recovery password, then try again.")
            }
            if let problem = LibraryPlace.problem(with: folder, needing: neededSpace) { throw LibraryVault.SetupFailure(text: problem) }
            job?.step = "creating the encrypted library"
            let draft = try await vault.draft(in: folder, password: password)
            try checkStop()
            let paths = ["--to", draft.place.path, "--opens-at", vault.mountPoint.path]
            _ = try await part("copying", ["copy-library"] + paths)
            try await vault.reached(.copied)
            job?.step = "closing and reopening the copy"
            try await vault.reopen(draft)
            copied = try await part("checking the copy", ["check-library"] + paths)
            try await vault.reached(.checked)
            try checkStop()
            job?.step = "switching over"
            let old = vault.leftover()
            if vault.isEncrypted { hold.close() }  // or its volume couldn't be closed
            try await vault.adopt(draft, replacing: old)
            summary = LibrarySummary(title: move.kind == .encrypt ? "Your library is encrypted" : "Your library was moved", lines: ["It is at \(draft.final.path)."])
        }
        try? await vault.reached(.switched)
        summary.lines.insert("Copied and checked: \(Self.count(copied["images"]?.int ?? 0, "image")), \(Self.count(copied["reviews"]?.int ?? 0, "review")) and \(Self.count(copied["source_photos"]?.int ?? 0, "source photo")).", at: 1)
        return summary
    }

    private func finish(_ summary: inout LibrarySummary) {
        if summary.usedTrash {
            summary.lines.append("Empty the Trash to finish. Until then, those files can still be opened. Backups such as Time Machine may hold older copies too.")
        }
        summary.isProblem = !summary.kept.isEmpty
        librarySummary = summary
        announce()
    }

    /// Also shown in the main window, in case Settings was closed meanwhile.
    private func announce() {
        guard let summary = librarySummary else { return }
        notice = Notice(text: ([summary.title + "."] + summary.lines.prefix(1)).joined(separator: " "), details: Array(summary.lines.dropFirst()) + summary.kept, isProblem: summary.isProblem)
    }

    // MARK: Cleanup, at the end of the flow or later

    private func trashOldLibrary(_ old: VaultRecord.Leftover, into summary: inout LibrarySummary) {
        let name = old.isEncrypted ? "The earlier encrypted copy" : "The old unencrypted library"
        if let why = vault.trash(old) {
            summary.kept.append("\(name): \(why)")
        } else {
            summary.lines.append("\(name) is in the Trash.")
            summary.usedTrash = true
        }
    }

    private func trashSidecars(into summary: inout LibrarySummary) async {
        job?.step = "checking sidecar files"
        switch await run("", ["trash-sidecars"], partFrom: 0) {
        case .finished(let result, let warnings):
            let trashed = result["trashed"]?.int ?? 0, kept = result["kept"]?.int ?? 0
            summary.lines.append(trashed == 0 && kept == 0 ? "There were no sidecar files." : "\(Self.count(trashed, "sidecar file")) moved to the Trash.")
            if trashed > 0 { summary.usedTrash = true }
            if kept > 0 { summary.lines.append("\(Self.count(kept, "sidecar file")) stayed, because the library doesn’t hold the same content or the file isn’t from this app.") }
            summary.kept += warnings
        case .cancelled: summary.kept.append("Sidecar files: stopped before all were checked. The rest are where they were.")
        case .failed(let text): summary.kept.append("Sidecar files: \(text)")
        }
    }

    /// The cleanup that was left unticked, from Settings.
    func cleanUpLibrary(old: Bool, sidecars: Bool) async {
        guard phase == .ready, job == nil else { return }
        var summary = LibrarySummary(title: "Cleanup finished")
        job = Job(title: "Cleaning up")
        if old { for item in vault.leftovers { trashOldLibrary(item, into: &summary) } }
        if sidecars {
            setSetting("sidecar_location", "off")
            await finishWrites()
            await trashSidecars(into: &summary)
        }
        job = nil
        finish(&summary)
    }

    /// How many sidecars there are. Has its own engine, so it works while images are analyzed. It only looks at names.
    func countSidecars() async -> Int? {
        var environment = ProcessInfo.processInfo.environment
        environment["IMAGEORG_HOME"] = location.home.path
        guard let events = try? await EngineClient().run(["--db", location.database.path, "trash-sidecars", "--count"],
                                                         executable: EngineLocation.executable(in: engineDirectory), environment: environment) else { return nil }
        var found: Int?
        do { for try await case .result(let value) in events { found = value["found"]?.int } } catch { return nil }
        return found
    }

    /// The library file and its source photo copies.
    var librarySize: Int64 {
        let files = FileManager.default, folder = location.library
        let names = ["library.sqlite", "library.sqlite-wal"] + ((try? files.contentsOfDirectory(atPath: folder.appending(path: "sources").path)) ?? []).map { "sources/\($0)" }
        return names.reduce(0) { $0 + (((try? files.attributesOfItem(atPath: folder.appending(path: $1).path))?[.size] as? Int64) ?? 0) }
    }

    var neededSpace: Int64 { librarySize + librarySize / 5 + 200_000_000 }

    // MARK: Small files and settings that name images

    /// Lists and plans for the engine. Inside the encrypted library, or in this user's private temporary folder.
    var workFolder: URL {
        guard vault.isEncrypted else { return URL.temporaryDirectory }
        let folder = location.library.appending(path: "work")
        if vault.isOpen { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        return folder
    }

    /// Removes what a crash left behind.
    private func clearWorkFiles() {
        let files = FileManager.default
        if vault.isOpen { try? files.removeItem(at: location.library.appending(path: "work")) }
        guard !ComfyOutputOrgApp.isTesting else { return }  // tests share the temporary folder
        for file in (try? files.contentsOfDirectory(at: URL.temporaryDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let name = file.lastPathComponent
            guard name.hasPrefix("imageorg-ids-") || name.hasPrefix("imageorg-plan-"),
                  let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, date < .now - 86_400 else { continue }
            try? files.removeItem(at: file)
        }
    }

    private var borrowedFile: URL { location.library.appending(path: "borrowed.json") }

    private func loadBorrowed() {
        borrowed = vault.isEncrypted ? (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: borrowedFile))) ?? [:]
            : defaults.object(forKey: "borrowedFromCloud") as? [String: String] ?? [:]
    }

    /// Written at once, because it has to survive a crash.
    func saveBorrowed() {
        guard vault.isEncrypted else { return defaults.set(borrowed, forKey: "borrowedFromCloud") }
        defaults.removeObject(forKey: "borrowedFromCloud")
        if vault.isOpen { try? JSONEncoder().encode(borrowed).write(to: borrowedFile, options: .atomic) }
    }

    struct OrganizeChoice: Equatable, Sendable {
        var template = LayoutToken.presets[0].template
        var destination = ""
    }

    /// The last folder layout and destination. They can name people, so an encrypted library keeps them inside.
    var organizeChoice: OrganizeChoice {
        get {
            func value(_ key: String, _ stored: String) -> String? { vault.isEncrypted ? settings[stored] : defaults.string(forKey: key) }
            return OrganizeChoice(template: value("organizeTemplate", "app_organize_template") ?? LayoutToken.presets[0].template,
                                  destination: value("organizeDestination", "app_organize_destination") ?? "")
        }
        set {
            if vault.isEncrypted {
                setSetting("app_organize_template", newValue.template)
                setSetting("app_organize_destination", newValue.destination)
                defaults.removeObject(forKey: "organizeTemplate")
                defaults.removeObject(forKey: "organizeDestination")
            } else {
                defaults.set(newValue.template, forKey: "organizeTemplate")
                defaults.set(newValue.destination, forKey: "organizeDestination")
            }
        }
    }
}
