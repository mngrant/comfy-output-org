import Foundation

/// One line of the engine's JSON Lines output (see docs/CONTRACT.md).
enum EngineEvent: Sendable, Equatable {
    case start(command: String?, total: Int?)
    case progress(done: Int, total: Int?, path: String?, imageID: Int64?)
    case warning(message: String, path: String?)
    /// One moment of an analysis, for the live view.
    case live(JSONValue)
    /// The engine got over a problem in its own work, such as with the details of one image. For the activity log.
    case trouble(what: String, place: String)
    /// How the rented GPU is doing.
    case remote(JSONValue)
    case result(JSONValue)
    case cancelled(done: Int?)
    case error(message: String)
    /// Not JSON, or an event this version of the app doesn't know. Ignored on purpose.
    case unrecognized

    init(line: Data) {
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: line),
              let event = json["event"]?.string else {
            self = .unrecognized
            return
        }
        switch event {
        case "start":
            self = .start(command: json["command"]?.string, total: json["total"]?.int)
        case "progress":
            self = .progress(done: json["done"]?.int ?? 0, total: json["total"]?.int,
                             path: json["path"]?.string, imageID: json["image_id"]?.int.map(Int64.init))
        case "warning":
            self = .warning(message: json["message"]?.string ?? "Something needs a look.", path: json["path"]?.string)
        case "live":
            self = .live(json)
        case "trouble":
            self = .trouble(what: json["what"]?.string ?? "", place: json["where"]?.string ?? "")
        case "remote":
            self = .remote(json)
        case "result":
            self = .result(json)
        case "cancelled":
            self = .cancelled(done: json["done"]?.int)
        case "error":
            self = .error(message: json["message"]?.string ?? "The engine reported a problem without details.")
        default:
            self = .unrecognized
        }
    }
}

/// Splits a byte stream into lines. Chunks may end anywhere, including inside a UTF-8 character.
struct JSONLParser: Sendable {
    private var buffer = Data()

    mutating func feed(_ chunk: Data) -> [EngineEvent] {
        buffer.append(chunk)
        var events: [EngineEvent] = []
        var start = buffer.startIndex
        while let newline = buffer[start...].firstIndex(of: 0x0A) {
            if let event = Self.parse(buffer[start..<newline]) { events.append(event) }
            start = buffer.index(after: newline)
        }
        buffer = Data(buffer[start...])
        return events
    }

    /// Call at end of output: the last line may have no newline.
    mutating func finish() -> [EngineEvent] {
        defer { buffer = Data() }
        return Self.parse(buffer).map { [$0] } ?? []
    }

    private static func parse(_ line: Data) -> EngineEvent? {
        let isBlank = line.allSatisfy { $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }
        return isBlank ? nil : EngineEvent(line: Data(line))
    }
}
