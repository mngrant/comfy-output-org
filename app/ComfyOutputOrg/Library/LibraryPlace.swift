import Foundation

/// Whether the library can live in a folder.
enum LibraryPlace {
    struct Facts: Sendable {
        var isLocal = true
        var isWritable = true
        var isInCloud = false
        /// Names of files directly inside the folder and the folders above it.
        var markers: Set<String> = []
        var free: Int64?
    }

    /// Left by sync apps at the top of the folder they sync.
    static let syncMarkers: Set<String> = [".dropbox", ".dropbox.cache", ".stfolder", ".sync", ".tresorit", ".csync_journal.db", ".owncloudsync.log"]
    private static let syncNames = ["dropbox", "onedrive", "google drive", "googledrive", "box", "box sync", "icloud drive", "nextcloud", "owncloud", "pcloud drive", "mega", "sync"]

    /// Why this folder can't be used, or nil when it can.
    static func problem(with folder: URL, needing bytes: Int64 = 0, home: URL = .homeDirectory, read: (URL) -> Facts? = facts) -> String? {
        let folder = folder.resolvingSymlinksInPath().standardizedFileURL
        let cloud = "This folder is synced by iCloud Drive. A synced library can be damaged and would leave this Mac. Choose a folder that isn’t synced."
        let synced = "This folder is synced to another service. A synced library can be damaged and would leave this Mac. Choose a folder that isn’t synced."
        // By name first, so nothing in a synced folder is touched.
        if ICloud.contains(folder.path + "/") { return cloud }
        if folder.path.contains("/Library/CloudStorage/") || folder.path.hasSuffix("/Library/CloudStorage") { return synced }
        let homeParts = home.resolvingSymlinksInPath().standardizedFileURL.pathComponents, parts = folder.pathComponents
        if parts.starts(with: homeParts), let top = parts.dropFirst(homeParts.count).first?.lowercased(),
           syncNames.contains(where: { top == $0 || top.hasPrefix($0 + " ") }) { return synced }
        if parts.contains(".Trash") || parts.contains(".Trashes") { return "This folder is in the Trash. Choose another." }
        if parts.contains(where: { $0.hasSuffix(".sparsebundle") }) { return "This is the inside of a disk image file. Open the image in Finder, then choose its volume." }
        guard let facts = read(folder) else { return "This folder can’t be found. If it is on another drive or in a disk image, open that first." }
        if facts.isInCloud { return cloud }
        if !facts.markers.isDisjoint(with: syncMarkers) { return synced }
        if !facts.isLocal { return "This folder is on a network drive. A dropped connection could damage the library. Choose a drive connected to this Mac." }
        if !facts.isWritable { return "Comfy Output Org can’t save in this folder. Choose another." }
        if let free = facts.free, free < bytes {
            return "The library needs \(bytes.formatted(.byteCount(style: .file))), and this drive has \(free.formatted(.byteCount(style: .file))) free. Free some space or choose another drive."
        }
        return nil
    }

    /// True when macOS says the drive or disk image is encrypted. The Mac's own disk says no, even with FileVault,
    /// which is what matters here: that disk is unlocked for as long as someone is logged in.
    static func isEncrypted(_ folder: URL) -> Bool {
        (try? folder.resourceValues(forKeys: [.volumeIsEncryptedKey]).volumeIsEncrypted) ?? false
    }

    static func facts(_ folder: URL) -> Facts? {
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeIsReadOnlyKey, .isUbiquitousItemKey, .isDirectoryKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? folder.resourceValues(forKeys: keys), values.isDirectory == true else { return nil }
        var markers: Set<String> = [], above = folder
        while above.path != "/" {
            for name in syncMarkers where FileManager.default.fileExists(atPath: above.appending(path: name).path) { markers.insert(name) }
            above.deleteLastPathComponent()
        }
        // The first figure counts space macOS can clear, but is 0 on many external drives.
        let free = [values.volumeAvailableCapacityForImportantUsage, values.volumeAvailableCapacity.map(Int64.init)].compactMap { $0 }.max()
        return Facts(isLocal: values.volumeIsLocal ?? true,
                     isWritable: values.volumeIsReadOnly != true && FileManager.default.isWritableFile(atPath: folder.path),
                     isInCloud: values.isUbiquitousItem ?? false, markers: markers, free: free)
    }

    /// The drive a path is on when it isn't connected, as in “Backup” for /Volumes/Backup/Library.
    static func missingDrive(of path: String, exists: (String) -> Bool = FileManager.default.fileExists(atPath:)) -> String? {
        let parts = (path as NSString).pathComponents
        guard parts.count > 2, parts[1] == "Volumes", !exists("/Volumes/\(parts[2])") else { return nil }
        return parts[2]
    }
}
