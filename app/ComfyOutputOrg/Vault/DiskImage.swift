import Foundation

enum DiskImageFailure: Error, Equatable {
    case wrongPassword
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
}

/// Uses the tools that come with macOS. `diskutil image` replaces `hdiutil`, which is deprecated, but macOS 15 needs
/// `hdiutil`. Each is the other's fallback, and success is judged by what is there afterwards: `diskutil` can report
/// success for options it doesn't know.
///
/// The password only ever travels through standard input. It is never an argument, a variable, a file or a log line.
struct DiskImageTool: DiskImaging {
    var prefersOlderTool: Bool = { if #available(macOS 26, *) { false } else { true } }()

    /// The most the library can grow to. An empty image takes a few megabytes.
    private static let size = "500g"

    func create(_ container: URL, name: String, password: String) async throws {
        var last = Output(status: 1, text: "", errors: "")
        for older in [prefersOlderTool, !prefersOlderTool] {
            last = older
                ? await Self.run("/usr/bin/hdiutil", ["create", "-quiet", "-stdinpass", "-encryption", "AES-256", "-type", "SPARSEBUNDLE", "-fs", "APFS",
                                                      "-size", Self.size, "-volname", name, "-nospotlight", container.path], input: password)
                : await Self.run("/usr/sbin/diskutil", ["image", "create", "--stdinpassphrase", "blank", "--encrypt", "--format", "UDSB", "--size", Self.size,
                                                        "--volumeName", name, container.path], input: password)
            if last.status == 0, FileManager.default.fileExists(atPath: container.appending(path: "Info.plist").path) { return }
            try? FileManager.default.removeItem(at: container)  // half-made, and only just started here
        }
        throw DiskImageFailure.failed(last.message)
    }

    func attach(_ container: URL, at mountPoint: URL, password: String) async throws {
        let files = FileManager.default
        try files.createDirectory(at: mountPoint.deletingLastPathComponent(), withIntermediateDirectories: true)
        // On the opened volume every user of this Mac counts as the owner, so the folder above it keeps others out.
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mountPoint.deletingLastPathComponent().path)
        var last = Output(status: 1, text: "", errors: "")
        for older in [prefersOlderTool, !prefersOlderTool, prefersOlderTool] {
            try? files.createDirectory(at: mountPoint, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            last = older
                ? await Self.run("/usr/bin/hdiutil", ["attach", "-stdinpass", "-nobrowse", "-noautoopen", "-plist", "-mountpoint", mountPoint.path, container.path],
                                 input: password)
                : await Self.run("/usr/sbin/diskutil", ["image", "attach", "--stdinpassphrase", "--plist", "--nobrowse", "--mountPoint", mountPoint.path, container.path],
                                 input: password)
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
                last = await Self.run("/usr/bin/hdiutil", ["detach"] + (force ? ["-force"] : []) + [mountPoint.path])
            } else if force {
                last = await Self.run("/usr/sbin/diskutil", ["unmount", "force", mountPoint.path])
                if let device { _ = await Self.run("/usr/sbin/diskutil", ["eject", device]) }
            } else {
                last = await Self.run("/usr/sbin/diskutil", ["eject", mountPoint.path])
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

    private struct Output: Sendable {
        var status: Int32
        var text: String
        var errors: String

        var isWrongPassword: Bool { errors.contains("Incorrect passphrase") || errors.contains("Authentication error") }

        /// macOS answers with the existing place when the image is open already.
        var mountedAt: String? {
            guard let start = text.range(of: "<?xml"),
                  let list = try? PropertyListSerialization.propertyList(from: Data(text[start.lowerBound...].utf8), format: nil) as? [String: Any]
            else { return nil }
            return (list["system-entities"] as? [[String: Any]])?.compactMap { $0["mount-point"] as? String }.first
        }

        var message: String {
            errors.split(separator: "\n").map(String.init).last { !$0.contains("WARNING") }?.trimmingCharacters(in: .whitespaces) ?? "macOS gave no reason."
        }
    }

    private static func run(_ tool: String, _ arguments: [String], input: String = "", patience: Double = 120) async -> Output {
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
