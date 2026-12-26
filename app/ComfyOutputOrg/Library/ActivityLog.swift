import Foundation

/// Notes down what the person did and what the app decided and why, so that problems can be understood afterwards.
/// It stays on this Mac and holds no file names, folders, prompts or keys: only numbers and fixed words.
@MainActor
final class ActivityLog {
    enum Value: Sendable, Encodable, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
        case number(Double), flag(Bool), word(StaticString)
        /// A message made at run time. Anything in it that could name a file, folder, web address or key is taken out.
        case reason(String)

        init(integerLiteral value: Int) { self = .number(Double(value)) }
        init(booleanLiteral value: Bool) { self = .flag(value) }
        static func count(_ value: Int) -> Value { .number(Double(value)) }
        /// Nil is left out of the log.
        static func seconds(_ value: Double?) -> Value? { value.map { .number($0.rounded()) } }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .number(let value): if value == value.rounded(), abs(value) < 1e15 { try container.encode(Int(value)) } else { try container.encode(value) }
            case .flag(let value): try container.encode(value)
            case .word(let value): try container.encode("\(value)")
            case .reason(let text): try container.encode(ActivityLog.withoutNames(text))
            }
        }
    }

    let file: URL
    var older: URL { file.deletingPathExtension().appendingPathExtension("older.jsonl") }
    var isOn: Bool { didSet { if !isOn { counts = [:] } } }
    /// Then the file becomes the older one, and the one before that is gone.
    var largest = 1_000_000
    private var counts: [String: Int] = [:]
    private var countedSince = Date.now

    init(home: URL, isOn: Bool) {
        file = home.appending(path: "activity.jsonl")
        self.isOn = isOn
    }

    /// `now` is written in universal time, to the second.
    func note(_ event: StaticString, _ facts: [String: Value?] = [:], now: Date = .now) { write("\(event)", facts.compactMapValues(\.self), now) }

    /// For what happens often, such as keys. Only how often is written, a few minutes later.
    func count(_ name: String) {
        guard isOn else { return }
        if counts.isEmpty { countedSince = .now }
        counts[name, default: 0] += 1
        if Date.now.timeIntervalSince(countedSince) > 300 { flush() }
    }

    /// Writes what was counted so far.
    func flush() {
        guard !counts.isEmpty else { return }
        let done = counts
        counts = [:]
        write("used", done.mapValues { .count($0) }, .now)
    }

    func clear() {
        counts = [:]
        for url in [file, older] { try? FileManager.default.removeItem(at: url) }
    }

    private struct Line: Encodable { let at: String, event: String, facts: [String: Value] }

    private func write(_ event: String, _ facts: [String: Value], _ now: Date) {
        guard isOn, let folder = try? file.deletingLastPathComponent().checkResourceIsReachable(), folder else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(Line(at: now.formatted(.iso8601), event: event, facts: facts)) else { return }
        data.append(0x0A)
        guard let handle = try? FileHandle(forWritingTo: file) else {
            FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
            return
        }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.write(contentsOf: data)
        try? handle.close()
        if size > UInt64(largest) {
            try? FileManager.default.removeItem(at: older)
            try? FileManager.default.moveItem(at: file, to: older)
        }
    }

    /// Names in the app's messages are in quotes, or have a slash or an ending. Keys are long.
    nonisolated static func withoutNames(_ text: String) -> String {
        var text = String(text.prefix(1000))
        for quoted in [/“[^”]*”/, /"[^"]*"/] { text = text.replacing(quoted, with: "(name)") }
        return text.split(whereSeparator: \.isWhitespace).map { word in
            word.contains("/") || word.contains("\\") || word.count > 30 || word.contains(/\.[A-Za-z][A-Za-z0-9]{1,11}[^A-Za-z0-9]*$/) ? "(name)" : String(word)
        }.joined(separator: " ")
    }
}
