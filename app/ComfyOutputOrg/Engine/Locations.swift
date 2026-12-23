import Foundation

/// Where the library lives. `IMAGEORG_HOME` and `IMAGEORG_DB` override the default, same as the engine.
/// The folder keeps the app’s first name, “ImageOrg”, so existing libraries still open.
struct LibraryLocation: Sendable, Equatable {
    let home: URL
    private(set) var database: URL
    /// `IMAGEORG_DB` names one exact file, so that library can't be moved.
    let isFixed: Bool

    /// Where the library is right now: the support folder, or the folder it was moved to.
    var library: URL { database.deletingLastPathComponent() }

    func with(library folder: URL) -> LibraryLocation {
        var new = self
        new.database = folder.appending(path: "library.sqlite")
        return new
    }

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let override = environment["IMAGEORG_HOME"], !override.isEmpty {
            home = URL(fileURLWithPath: override)
        } else {
            home = URL.applicationSupportDirectory.appending(path: "ImageOrg")
        }
        if let override = environment["IMAGEORG_DB"], !override.isEmpty {
            database = URL(fileURLWithPath: override)
            isFixed = true
        } else {
            database = home.appending(path: "library.sqlite")
            isFixed = false
        }
    }
}

enum EngineLocation {
    static let defaultsKey = "engineDirectory"

    /// Set at build time from the project's own location.
    static var builtIn: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "EngineDirectory") as? String)
            .map { URL(fileURLWithPath: $0).standardizedFileURL }
    }

    static func directory(_ defaults: UserDefaults) -> URL {
        if let chosen = defaults.string(forKey: defaultsKey), !chosen.isEmpty {
            return URL(fileURLWithPath: chosen)
        }
        return builtIn ?? URL(fileURLWithPath: "/")
    }

    static func executable(in directory: URL) -> URL {
        directory.appending(path: ".venv/bin/imageorg")
    }
}

enum ICloud {
    /// Only looks at the text of the path. Never touches the disk.
    static func contains(_ path: String) -> Bool {
        path.contains("/Library/Mobile Documents/") || path.hasSuffix("/Library/Mobile Documents")
    }
}
