import AppKit
import LocalAuthentication
import SwiftUI

/// What a move of the library did, for the end of the sheet and the status bar.
struct LibrarySummary: Equatable, Sendable {
    var title: String
    var lines: [String] = []
    /// Files that stayed where they were, and why.
    var kept: [String] = []
    var usedTrash = false
    /// The library this move replaced.
    var replaced: LibraryRecord.Leftover?
    var isProblem = false
}

/// Everything the user chose in the one sheet.
struct LibraryMove: Sendable {
    /// Nil for the app's own folder on this Mac.
    var folder: URL?
    var trashesOld = false
    /// Also stops saving new ones, because they would only come back.
    var trashesSidecars = false
    /// Stop a running job first, instead of waiting for it.
    var stopsJob = false
    /// Set to encrypt the library, next to where it is now. Then `folder` doesn't count.
    var newKey: LibraryKey?
}

extension AppModel {
    // MARK: Opening and closing

    /// Finds the library file. False when it can't be used, and then the screen says why.
    func findLibraryFile() -> Bool {
        do throws(LibraryProblem) {
            guard !location.isFixed else {
                isOnEncryptedDrive = LibraryPlace.isEncrypted(location.library)
                seal = try findSeal(in: location.library)
                loadBorrowed()
                return true
            }
            try store.readRecord()
            // The library can be open twice. Then the other copy may be in the middle of a move.
            if store.takeLock() { store.clearInterruptedMove() }
            try store.find()
            seal = try findSeal(in: store.folder)
        } catch {
            phase = .away(error)
            return false
        }
        location = location.with(library: store.folder)
        isOnEncryptedDrive = LibraryPlace.isEncrypted(location.library)
        clearWorkFiles()
        loadBorrowed()
        watchLibrary()
        return true
    }

    /// What opens the library in a folder. Nil when it isn't encrypted.
    private func findSeal(in folder: URL) throws(LibraryProblem) -> LibrarySeal? {
        let info: LibrarySeal.Info?, text: String?
        do { info = try LibrarySeal.info(in: folder) } catch {
            throw .failed("The file \(LibrarySeal.infoName) in the library’s folder can’t be read. Restore it from a backup.")
        }
        guard let info else {
            if store.record?.version == 3 { throw .failed("The file \(LibrarySeal.infoName) is missing from the library’s folder at \(folder.path). Restore it from a backup.") }
            return nil
        }
        do { text = try libraryKeys(info.keyID).read() } catch { throw .failed(Self.plain(error)) }
        guard let key = text.flatMap({ LibraryKey(id: info.keyID, recoveryText: $0) }) else { throw .locked }
        let seal = LibrarySeal(key)
        guard seal.info == info else { throw .locked }
        return seal
    }

    /// Opens an encrypted library whose key isn't in the Keychain, such as on another Mac. Returns what went wrong.
    func unlock(_ recoveryText: String) async -> String? {
        guard phase == .away(.locked), let info = try? LibrarySeal.info(in: store.folder) else { return "The library isn’t there any more. Choose Try Again." }
        guard let key = LibraryKey(id: info.keyID, recoveryText: recoveryText), LibrarySeal(key).info == info else {
            return "This isn’t the recovery key of this library. It has 52 letters and numbers. If you saved more than one, try the others."
        }
        do { try keep(key) } catch { return Self.plain(error) }
        // Like opening it for the first time: on another Mac its folder has another path.
        if let problem = await openLibrary(store.folder) { return LibraryAwayView.explain(problem).text }
        return nil
    }

    /// Saves a key in the Keychain and makes sure that it can be read again.
    private func keep(_ key: LibraryKey) throws {
        let place = libraryKeys(key.id)
        try place.save(key.recoveryText)
        guard try place.read() == key.recoveryText else { throw LibraryStore.MoveFailure(text: "The Keychain didn’t keep the key. Unlock your Mac’s login keychain, then try again.") }
    }

    static func askOwner() async -> Bool {
        guard !ComfyOutputOrgApp.isTesting else { return false }
        return (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "show the library’s recovery key")) ?? false
    }

    /// Uses a library that is already in a folder, or with nil the one in the app's own folder. Nothing is moved.
    /// Returns what went wrong. The library that was in use then stays in use.
    func openLibrary(_ chosen: URL?) async -> LibraryProblem? {
        guard job == nil, phase != .moving, phase != .starting, !location.isFixed else { return .failed("Another task is still running. Wait for it to finish, then try again.") }
        if phase == .ready {
            await quiet()
            await closeDatabase()
        }
        libraryWatch?.cancel()
        do throws(LibraryProblem) {
            if let chosen { try store.use(chosen) } else { try store.useHome() }
        } catch {
            await start()
            return error
        }
        phase = .starting
        guard findLibraryFile() else { return nil }
        // The folder may have had another path before, and the library remembers full paths of its source photo copies.
        if case .failed(let text) = await run("Opening the library", ["init"]) {
            phase = .needsEngine(text)
            return nil
        }
        await start()
        return nil
    }

    /// Waits for every change to be saved and every quiet job to end.
    private func quiet() async {
        await versions.stop()
        while let task = backgroundTask { await task.value }
        await finishWrites()
        await recipes.finish()
        await prompts.stop()
    }

    private func closeDatabase() async {
        await previews.close()
        try? await database?.checkpoint()
        database = nil
    }

    /// Called at quit, after a running job was asked to stop. Lets go of the drive, so it can be ejected.
    func closeLibraryFile(patience: Duration = .seconds(90)) async {
        await versions.stop()
        guard store.isMoved || phase == .moving else { return }
        libraryWatch?.cancel()
        // The engine finishes its current image first.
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
    }

    /// Notices a drive that was pulled out.
    private func watchLibrary() {
        libraryWatch?.cancel()
        guard store.isMoved else { return }
        libraryWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if Task.isCancelled { return }
                await self?.checkLibraryIsThere()
            }
        }
    }

    func checkLibraryIsThere() async {
        guard phase == .ready, let folder = store.record?.folder, await !store.isStillThere(), phase == .ready else { return }
        libraryWatch?.cancel()
        phase = .away(LibraryPlace.missingDrive(of: folder).map(LibraryProblem.driveMissing) ?? .notFound(folder))
        closeViewer()
        sheet = nil
        await engine.kill()
        await recipes.engine.kill()
        await prompts.kill()
        await previews.close()
        database = nil
    }

    // MARK: Moving

    /// The whole flow: copy, check, switch, then the cleanup the user agreed to. Until the switch, the library in use isn't changed.
    func moveLibrary(_ move: LibraryMove) async {
        librarySummary = nil
        let done = move.newKey == nil ? "moved" : "encrypted"
        if job != nil, move.stopsJob { stopJob() }
        while job != nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard phase == .ready, !location.isFixed else {
            librarySummary = LibrarySummary(title: "The library wasn’t \(done)", lines: ["It isn’t open right now. The main window shows why."], isProblem: true)
            return
        }
        job = Job(title: move.newKey == nil ? "Moving the library" : "Encrypting the library", step: "getting ready")
        phase = .moving
        libraryWatch?.cancel()
        await quiet()
        let choice = organizeChoice
        await closeDatabase()

        var summary: LibrarySummary
        do {
            if let key = move.newKey { try keep(key) }  // before there is anything that needs it
            newKey = move.newKey
            summary = try await switchLibrary(move)
        } catch {
            newKey = nil
            if let key = move.newKey { try? libraryKeys(key.id).remove() }
            let wasStopped = error is Stopped || job?.isStopping == true
            store.clearInterruptedMove()
            await start()
            job = nil
            librarySummary = LibrarySummary(title: wasStopped ? "Stopped" : "The library wasn’t \(done)",
                                            lines: [wasStopped ? "Your library is as it was." : (error as? LibraryStore.MoveFailure)?.text ?? Self.plain(error)]
                                                + (move.newKey == nil ? [] : ["The recovery key you saved opens nothing. The next try makes a new one."]), isProblem: true)
            return announce()
        }

        // The new library is in use from here on. Nothing below can undo that.
        if let key = move.newKey { seal = LibrarySeal(key) }
        newKey = nil
        location = location.with(library: store.folder)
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
        if move.trashesSidecars { setSetting("sidecar_location", "off") }
        await finishWrites()
        if let old = summary.replaced {
            if move.trashesOld { trashOldLibrary(old, into: &summary) } else { summary.lines.append("The old copy is still at \(old.folder).") }
        }
        if isLibraryEncrypted { summary.lines.append("Sidecar files are no longer saved, because they are plain text.") }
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
            case .failed(let text): throw LibraryStore.MoveFailure(text: text)
            }
        }
        func checkStop() throws { if job?.isStopping == true { throw Stopped() } }

        if let problem = move.newKey == nil ? moveProblem(move.folder, needing: neededSpace) : encryptProblem { throw LibraryStore.MoveFailure(text: problem) }
        // Until the switch, nothing else can save to the library, such as the engine in Terminal. Reading still works.
        let hold = try SQLiteConnection(path: location.database.path, key: seal?.database)
        try hold.execute("BEGIN IMMEDIATE")
        libraryHold = hold
        defer { hold.close(); libraryHold = nil }

        let draft = try await store.draft(in: move.newKey == nil ? move.folder : encryptParent, seal: move.newKey.map { LibrarySeal($0).info } ?? seal?.info)
        try checkStop()
        let paths = ["--to", draft.incoming.path, "--opens-at", (draft.final ?? store.home).path]
        _ = try await part("copying", ["copy-library"] + paths)
        try await store.reached(.copied)
        let copied = try await part("checking the copy", ["check-library"] + paths)
        try await store.reached(.checked)
        try checkStop()
        job?.step = "switching over"
        let old = store.leftover()
        let setAside = try await store.adopt(draft, replacing: old)
        try? await store.reached(.switched)
        var summary = LibrarySummary(title: move.newKey == nil ? "Your library was moved" : "Your library is encrypted", lines: [
            "It is at \(store.folder.path).",
            "Copied and checked: \(Self.count(copied["images"]?.int ?? 0, "image")), \(Self.count(copied["reviews"]?.int ?? 0, "review")) and \(Self.count(copied["source_photos"]?.int ?? 0, "source photo")).",
        ])
        summary.replaced = old
        if let setAside { summary.kept.append("\(setAside.lastPathComponent): another library was in that place. It is in the same folder now.") }
        return summary
    }

    /// The encrypted copy is made beside the library, on the same drive.
    private var encryptParent: URL? { store.isMoved ? location.library.deletingLastPathComponent() : nil }

    /// Why the library can't be encrypted, or nil when it can.
    var encryptProblem: String? {
        if seal != nil { return "The library is already encrypted." }
        return LibraryPlace.problem(with: encryptParent ?? store.home, needing: neededSpace)
    }

    /// Why the library can't be moved to a folder, or nil when it can.
    func moveProblem(_ folder: URL?, needing bytes: Int64) -> String? {
        guard let folder else { return !store.isAtHome ? LibraryPlace.problem(with: store.home, needing: bytes) : "The library is already there." }
        let place = LibraryStore.real(folder).path
        for own in [store.home, location.library] {
            let own = LibraryStore.real(own).path
            if place == own || place.hasPrefix(own + "/") { return "This folder belongs to the app or its library. Choose another." }
        }
        if store.isMoved, place == LibraryStore.real(location.library.deletingLastPathComponent()).path { return "The library is already in this folder." }
        return LibraryPlace.problem(with: folder, needing: bytes)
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

    private func trashOldLibrary(_ old: LibraryRecord.Leftover, into summary: inout LibrarySummary) {
        if let why = store.trash(old) {
            summary.kept.append("The old copy at \(old.folder): \(why)")
        } else {
            summary.lines.append("The old copy is in the Trash.")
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
        if old { for item in store.leftovers { trashOldLibrary(item, into: &summary) } }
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
        guard let events = try? await launch(["trash-sidecars", "--count"], on: EngineClient()) else { return nil }
        var found: Int?
        do { for try await case .result(let value) in events { found = value["found"]?.int } } catch { return nil }
        return found
    }

    /// The library file, its source photo copies and the previews.
    var librarySize: Int64 {
        let files = FileManager.default, folder = location.library
        let names = ["library.sqlite", "library.sqlite-wal"] + ["sources", PreviewStore.folderName].flatMap { part in
            ((try? files.contentsOfDirectory(atPath: folder.appending(path: part).path)) ?? []).map { "\(part)/\($0)" }
        }
        return names.reduce(0) { $0 + (((try? files.attributesOfItem(atPath: folder.appending(path: $1).path))?[.size] as? Int64) ?? 0) }
    }

    var neededSpace: Int64 { librarySize + librarySize / 5 + 200_000_000 }

    // MARK: Small files and settings that name images

    /// Lists and plans for the engine. With a moved library, or in this user's private temporary folder.
    /// They are plain text for as long as they exist, so never in the folder of an encrypted library.
    var workFolder: URL {
        guard store.isMoved, seal == nil else { return URL.temporaryDirectory }
        let folder = location.library.appending(path: "work")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return folder
    }

    /// Removes what a crash left behind.
    private func clearWorkFiles() {
        let files = FileManager.default
        if store.isMoved { try? files.removeItem(at: location.library.appending(path: "work")) }
        guard !ComfyOutputOrgApp.isTesting else { return }  // tests share the temporary folder
        for file in (try? files.contentsOfDirectory(at: URL.temporaryDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let name = file.lastPathComponent
            guard name.hasPrefix("imageorg-ids-") || name.hasPrefix("imageorg-plan-"),
                  let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, date < .now - 86_400 else { continue }
            try? files.removeItem(at: file)
        }
    }

    private var borrowedFile: URL { location.library.appending(path: seal == nil ? "borrowed.json" : "borrowed\(LibrarySeal.ending)") }

    private func loadBorrowed() {
        func read() throws -> [String: String] {
            let data = try Data(contentsOf: borrowedFile)
            return try JSONDecoder().decode([String: String].self, from: seal?.open(data, name: borrowedFile.lastPathComponent) ?? data)
        }
        borrowed = store.isMoved ? (try? read()) ?? [:]
            : defaults.object(forKey: "borrowedFromCloud") as? [String: String] ?? [:]
    }

    /// Written at once, because it has to survive a crash.
    func saveBorrowed() {
        guard store.isMoved else { return defaults.set(borrowed, forKey: "borrowedFromCloud") }
        defaults.removeObject(forKey: "borrowedFromCloud")
        guard let data = try? JSONEncoder().encode(borrowed) else { return }
        try? (seal?.seal(data, name: borrowedFile.lastPathComponent) ?? data).write(to: borrowedFile, options: .atomic)
    }

    struct OrganizeChoice: Equatable, Sendable {
        var template = LayoutToken.presets[0].template
        var destination = ""
    }

    /// The last folder layout and destination. They can name people, so a moved library takes them along.
    var organizeChoice: OrganizeChoice {
        get {
            func value(_ key: String, _ stored: String) -> String? { store.isMoved ? settings[stored] : defaults.string(forKey: key) }
            return OrganizeChoice(template: value("organizeTemplate", "app_organize_template") ?? LayoutToken.presets[0].template,
                                  destination: value("organizeDestination", "app_organize_destination") ?? "")
        }
        set {
            if store.isMoved {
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
