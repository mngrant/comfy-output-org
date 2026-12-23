import Foundation

enum DiskImageFailure: Error, Equatable {
    case wrongPassword
    /// macOS didn't confirm that the image is encrypted. A plain image opens with any password, so opening proves nothing.
    case notEncrypted
    /// Already open somewhere else, for example after a double-click in Finder.
    case openElsewhere(String)
    case failed(String)
}

/// Opens and closes encrypted disk images. A protocol, so tests can fail at any step.
protocol DiskImaging: Sendable {
    func create(_ container: URL, name: String, password: String) async throws
    func attach(_ container: URL, at mountPoint: URL, password: String) async throws
    func detach(_ mountPoint: URL, force: Bool) async throws
    func isOpen(_ mountPoint: URL) -> Bool
    /// True only when macOS says so. No answer counts as no.
    func isEncrypted(_ container: URL) async -> Bool
    /// True only when what is open at `mountPoint` comes from this image.
    func isOpen(_ mountPoint: URL, from container: URL) async -> Bool
}

/// Uses the tools that come with macOS. `diskutil image` replaces `hdiutil`, which is deprecated, but macOS 15 needs
/// `hdiutil`. Each is the other's fallback, and success is judged by what is there afterwards: `diskutil` can report
/// success for options it doesn't know.
///
/// The password only ever travels through standard input. It is never an argument, a variable, a file or a log line.
struct DiskImageTool: DiskImaging {
    var prefersOlderTool: Bool = { if #available(macOS 26, *) { false } else { true } }()

    /// Runs a tool with something on its standard input. Tests replace it with tools that give wrong answers.
    var tool: @Sendable (_ path: String, _ arguments: [String], _ input: String) async -> Output = { await run($0, $1, input: $2) }

    /// The most the library can grow to. An empty image takes a few megabytes.
    private static let size = "500g"

    func create(_ container: URL, name: String, password: String) async throws {
        // Whatever is removed below was made below.
        guard !FileManager.default.fileExists(atPath: container.path) else { throw DiskImageFailure.failed("A file with that name is already there.") }
        var last = Output(status: 1, text: "", errors: ""), wasMade = false
        for older in [prefersOlderTool, !prefersOlderTool] {
            last = older
                ? await tool("/usr/bin/hdiutil", ["create", "-quiet", "-stdinpass", "-encryption", "AES-256", "-type", "SPARSEBUNDLE", "-fs", "APFS",
                                                      "-size", Self.size, "-volname", name, "-nospotlight", container.path], password)
                : await tool("/usr/sbin/diskutil", ["image", "create", "--stdinpassphrase", "blank", "--encrypt", "--format", "UDSB", "--size", Self.size,
                                                        "--volumeName", name, container.path], password)
            wasMade = last.status == 0 && FileManager.default.fileExists(atPath: container.appending(path: "Info.plist").path)
            if wasMade, await refusesWrongPassword(container) { return }
            try? FileManager.default.removeItem(at: container)
        }
        throw wasMade ? DiskImageFailure.notEncrypted : .failed(last.message)
    }

    /// The proof that a new image is protected: macOS calls it encrypted, and another password is turned down for being wrong.
    private func refusesWrongPassword(_ container: URL) async -> Bool {
        let folder = FileManager.default.temporaryDirectory.appending(path: "imageorg-check-\(UUID().uuidString)"), place = folder.appending(path: "Volume")
        defer { rmdir(folder.path) }
        do {
            try await attach(container, at: place, password: RecoveryPassword.make())
            try? await detach(place, force: true)
            return false
        } catch {
            return error as? DiskImageFailure == .wrongPassword
        }
    }

    func isEncrypted(_ container: URL) async -> Bool {
        let answer = await tool("/usr/bin/hdiutil", ["isencrypted", "-plist", container.path], "")
        return answer.status == 0 && answer.list?["encrypted"] as? Bool == true
    }

    func isOpen(_ mountPoint: URL, from container: URL) async -> Bool {
        guard isOpen(mountPoint) else { return false }
        func real(_ path: String) -> String? { realpath(path, nil).map { defer { free($0) }; return String(cString: $0) } }
        let answer = await tool("/usr/bin/hdiutil", ["info", "-plist"], "")
        guard answer.status == 0, let place = real(mountPoint.path), let file = real(container.path) else { return false }
        return (answer.list?["images"] as? [[String: Any]] ?? []).contains { image in
            (image["image-path"] as? String).flatMap(real) == file
                && (image["system-entities"] as? [[String: Any]] ?? []).contains { ($0["mount-point"] as? String).flatMap(real) == place }
        }
    }

    func attach(_ container: URL, at mountPoint: URL, password: String) async throws {
        guard await isEncrypted(container) else { throw DiskImageFailure.notEncrypted }
        let files = FileManager.default
        try files.createDirectory(at: mountPoint.deletingLastPathComponent(), withIntermediateDirectories: true)
        // On the opened volume every user of this Mac counts as the owner, so the folder above it keeps others out.
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mountPoint.deletingLastPathComponent().path)
        var last = Output(status: 1, text: "", errors: "")
        for older in [prefersOlderTool, !prefersOlderTool, prefersOlderTool] {
            try? files.createDirectory(at: mountPoint, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            last = older
                ? await tool("/usr/bin/hdiutil", ["attach", "-stdinpass", "-nobrowse", "-noautoopen", "-plist", "-mountpoint", mountPoint.path, container.path],
                                 password)
                : await tool("/usr/sbin/diskutil", ["image", "attach", "--stdinpassphrase", "--plist", "--nobrowse", "--mountPoint", mountPoint.path, container.path],
                                 password)
            if isOpen(mountPoint) { return }
            rmdir(mountPoint.path)
            if last.isWrongPassword { throw DiskImageFailure.wrongPassword }
            if let place = last.mountedAt { throw DiskImageFailure.openElsewhere(place) }
            try await Task.sleep(for: .milliseconds(400))  // it may still be closing from a moment ago
        }
        throw DiskImageFailure.failed(last.message)
    }

    func detach(_ mountPoint: URL, force: Bool) async throws {
        guard isOpen(mountPoint) else { rmdir(mountPoint.path); return }
        let device = Self.device(of: mountPoint)
        var last = Output(status: 1, text: "", errors: "")
        for older in [prefersOlderTool, !prefersOlderTool] {
            if older {
                last = await tool("/usr/bin/hdiutil", ["detach"] + (force ? ["-force"] : []) + [mountPoint.path], "")
            } else if force {
                last = await tool("/usr/sbin/diskutil", ["unmount", "force", mountPoint.path], "")
                if let device { _ = await tool("/usr/sbin/diskutil", ["eject", device], "") }
            } else {
                last = await tool("/usr/sbin/diskutil", ["eject", mountPoint.path], "")
            }
            if !isOpen(mountPoint) { rmdir(mountPoint.path); return }  // only ever removes an empty folder
            if !force { break }
        }
        throw DiskImageFailure.failed(last.message)
    }

    /// True when something is mounted exactly here, as opposed to an ordinary folder.
    func isOpen(_ mountPoint: URL) -> Bool {
        var here = stat(), above = stat()
        guard stat(mountPoint.path, &here) == 0, stat(mountPoint.deletingLastPathComponent().path, &above) == 0 else { return false }
        return here.st_dev != above.st_dev
    }

    private static func device(of mountPoint: URL) -> String? {
        var info = statfs()
        guard statfs(mountPoint.path, &info) == 0 else { return nil }
        return withUnsafeBytes(of: &info.f_mntfromname) { $0.bindMemory(to: CChar.self).baseAddress.map { String(cString: $0) } }
    }

    // MARK: Running the tools

    struct Output: Sendable {
        var status: Int32
        var text: String
        var errors: String

        var isWrongPassword: Bool { errors.contains("Incorrect passphrase") || errors.contains("Authentication error") }

        var list: [String: Any]? {
            guard let start = text.range(of: "<?xml") else { return nil }
            return try? PropertyListSerialization.propertyList(from: Data(text[start.lowerBound...].utf8), format: nil) as? [String: Any]
        }

        /// macOS answers with the existing place when the image is open already.
        var mountedAt: String? {
            (list?["system-entities"] as? [[String: Any]])?.compactMap { $0["mount-point"] as? String }.first
        }

        var message: String {
            errors.split(separator: "\n").map(String.init).last { !$0.contains("WARNING") }?.trimmingCharacters(in: .whitespaces) ?? "macOS gave no reason."
        }
    }

    static func run(_ tool: String, _ arguments: [String], input: String, patience: Double = 120) async -> Output {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process(), inlet = Pipe(), outlet = Pipe(), errors = Pipe()
                process.executableURL = URL(fileURLWithPath: tool)
                process.arguments = arguments
                process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
                process.standardInput = inlet
                process.standardOutput = outlet
                process.standardError = errors
                // Written before the tool starts. It fits in the pipe, and a tool that quits early can't break the write.
                try? inlet.fileHandleForWriting.write(contentsOf: Data(input.utf8))
                try? inlet.fileHandleForWriting.close()
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: Output(status: 1, text: "", errors: "A macOS tool couldn’t be started."))
                    return
                }
                let watchdog = DispatchWorkItem { process.terminate() }
                DispatchQueue.global().asyncAfter(deadline: .now() + patience, execute: watchdog)
                let text = outlet.fileHandleForReading.readDataToEndOfFile(), problems = errors.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                watchdog.cancel()
                continuation.resume(returning: Output(status: process.terminationReason == .exit ? process.terminationStatus : -1,
                                                      text: String(decoding: text, as: UTF8.self), errors: String(decoding: problems, as: UTF8.self)))
            }
        }
    }
}
