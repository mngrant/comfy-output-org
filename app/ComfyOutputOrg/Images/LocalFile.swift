import Foundation

/// Reads image files without ever causing an iCloud download. Previews of iCloud-only files come from `CloudPreviews`.
enum LocalFile {
    enum Failure: Error, Equatable { case cloudOnly, missing, unreadable }

    static let datalessFlag: UInt32 = 0x4000_0000  // SF_DATALESS: contents live only in iCloud

    static func isDataless(flags: UInt32) -> Bool { flags & datalessFlag != 0 }

    /// Decides from the library's status and the file's flags. Reading flags never downloads anything.
    static func check(path: String, status: FileStatus, flags: (String) -> UInt32? = Self.flags) -> Failure? {
        switch status {
        case .cloudOnly: return .cloudOnly
        case .missing, .trashed: return .missing
        case .present: break
        }
        guard let value = flags(path) else { return .missing }
        return isDataless(flags: value) ? .cloudOnly : nil
    }

    static func flags(_ path: String) -> UInt32? {
        var info = stat()
        return stat(path, &info) == 0 ? info.st_flags : nil
    }

    /// Two guards: the flag check, and a macOS policy on this thread that makes a read fail rather than download,
    /// in case iCloud evicts the file between the check and the read.
    static func read(path: String, status: FileStatus) throws(Failure) -> Data {
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer {
            setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, max(previous, 0))
        }
        if let failure = check(path: path, status: status) { throw failure }

        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw errno == EDEADLK ? .cloudOnly : errno == ENOENT ? .missing : .unreadable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0 else { throw .unreadable }
        if isDataless(flags: info.st_flags) { throw .cloudOnly }

        let size = Int(info.st_size)
        var data = Data(count: size)
        var failure: Failure?
        let total = data.withUnsafeMutableBytes { buffer -> Int in
            var offset = 0
            while offset < size {
                let count = Darwin.read(fd, buffer.baseAddress! + offset, size - offset)
                if count > 0 {
                    offset += count
                } else if count == 0 {
                    break
                } else if errno != EINTR {
                    failure = errno == EDEADLK ? .cloudOnly : .unreadable
                    break
                }
            }
            return offset
        }
        if let failure { throw failure }
        return total == size ? data : data.prefix(total)
    }
}
