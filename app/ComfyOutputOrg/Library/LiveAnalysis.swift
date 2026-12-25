import Foundation

/// What the engine is doing right now, built from its `live` events (see docs/CONTRACT.md).
struct LiveAnalysis: Sendable, Equatable {
    enum Progress: Sendable { case waiting, now, done }

    enum Line: Sendable, Equatable {
        case note(String)
        /// Where a close-up was checked, when some may go to a rented GPU.
        case place(String, wasSent: Bool)
        case issue(Issue)
    }

    struct Step: Identifiable, Sendable, Equatable {
        let id: Int
        let title: String
        /// The part of the image the model is given. Nil means all of it.
        var box: NormalizedBox?
        var progress = Progress.waiting
        var lines: [Line] = []
    }

    struct Graded: Identifiable, Sendable, Equatable {
        let id: Int64
        let path: String
        let letter: String?
        let grade: Double?
    }

    private(set) var imageID: Int64?
    private(set) var path = ""
    private(set) var modelName = ""
    private(set) var startedAt = Date.now
    private(set) var steps: [Step] = []
    private(set) var faces: [NormalizedBox] = []
    private(set) var hands: [NormalizedBox] = []
    /// While looking: what the model has reported so far. Once graded: what counted.
    private(set) var issues: [Issue] = []
    /// Complaints from the first look that a close-up didn’t confirm.
    private(set) var ruledOut: Set<String> = []
    private(set) var graded: Graded?
    private(set) var summary: String?
    /// Newest first.
    private(set) var recent: [Graded] = []

    var current: Step? { steps.first { $0.progress == .now } }

    mutating func apply(_ event: JSONValue, now: Date = .now) {
        switch event["kind"]?.string {
        case "open":
            let recent = recent
            self = LiveAnalysis()
            self.recent = recent
            imageID = event["image_id"]?.int.map(Int64.init)
            path = event["path"]?.string ?? ""
            modelName = event["model"]?.string ?? ""
            startedAt = now
            steps = [Step(id: 0, title: event["rest"]?.bool == true ? "Catch up on the checks that waited for this Mac" : "Find faces and hands", progress: .now)]
        case "plan":
            faces = Self.boxes(event["faces"])
            hands = Self.boxes(event["hands"])
            say(.note("\(AppModel.count(faces.count, "face")) and \(AppModel.count(hands.count, "hand")) found"))
            let crops = event["crops"]?.array ?? []
            var titles = ["Look at the whole image"], places: [NormalizedBox?] = [nil], seen: [String: Int] = [:]
            for crop in crops {
                let name = crop["part"]?.string ?? ""
                if name == "scene" {
                    titles.append("Check whether the whole scene looks real")
                    places.append(nil)
                    continue
                }
                if name == "fit" {
                    titles.append("Check whether the face fits the picture")
                    places.append(Self.box(crop["box"]))
                    continue
                }
                let part = ["face", "mouth"].contains(name) ? name : "hand"
                seen[part, default: 0] += 1
                let several = crops.count { $0["part"]?.string == crop["part"]?.string } > 1
                titles.append("Look closely at \(several ? "\(part) \(seen[part]!)" : "the \(part)")")
                places.append(Self.box(crop["box"]))
            }
            titles += ["Compare the face with the source photo", "Work out the grade"]
            places += [nil, nil]
            steps += zip(titles, places).enumerated().map { Step(id: $0 + 1, title: $1.0, box: $1.1) }
        case "look":
            if let step = event["step"]?.int { go(to: step) }
        case "note":
            if let text = event["text"]?.string { say(.note(text)) }
        case "checked":
            say(.place(Self.place(event), wasSent: event["sent"]?.bool == true))
        case "found":
            guard let issue = Self.issue(event["issue"], id: -Int64(issues.count) - 1) else { return }
            issues.append(issue)
            say(.issue(issue))
        case "again":
            guard let index = steps.firstIndex(where: { $0.progress == .now }) else { return }
            let dropped = steps[index].lines
            issues.removeAll { dropped.contains(.issue($0)) }
            steps[index].lines = steps[index].lines.filter { if case .place = $0 { true } else { false } }
                + [.note(event["text"]?.string ?? "The answer couldn’t be read, so the model is trying again.")]
        case "graded":
            go(to: steps.count)
            issues = (event["issues"]?.array ?? []).enumerated().compactMap { Self.issue($1, id: -Int64($0) - 1) }
            summary = event["summary"]?.string
            ruledOut = Set((event["ruled_out"]?.array ?? []).compactMap(\.string))
            guard let imageID else { return }
            let result = Graded(id: imageID, path: path, letter: event["letter"]?.string, grade: event["grade"]?.double)
            graded = result
            recent.removeAll { $0.id == imageID }
            recent.insert(result, at: 0)
            recent = Array(recent.prefix(12))
        default:
            break  // from a newer engine
        }
    }

    /// Everything before `step` is finished.
    private mutating func go(to step: Int) {
        for index in steps.indices { steps[index].progress = index < step ? .done : index == step ? .now : .waiting }
    }

    private mutating func say(_ line: Line) {
        guard let index = steps.firstIndex(where: { $0.progress == .now }) else { return }
        steps[index].lines.append(line)
    }

    private static func place(_ event: JSONValue) -> String {
        let view = switch (event["part"]?.string, event["view"]?.string) {
        case ("hand", "closer"): " (closer view)"
        case ("hand", _): " (first view)"
        case ("full", "mirrored"): " (second look)"
        default: ""
        }
        if event["on"]?.string == "runpod" {
            let time = event["seconds"]?.double.map { " in \($0.formatted(.number.precision(.fractionLength(0...1)))) seconds" } ?? ""
            return "Sent to the rented GPU\(view), answered\(time)"
        }
        if event["sent"]?.bool == true { return "Sent to the rented GPU\(view), but checked on this Mac" }
        return event["why"]?.string == "faces" ? "Not sent\(view), because it shows a face" : "Not sent\(view), checked on this Mac"
    }

    private static func boxes(_ value: JSONValue?) -> [NormalizedBox] { (value?.array ?? []).compactMap(box) }

    private static func box(_ value: JSONValue?) -> NormalizedBox? {
        guard let edges = value?.array?.compactMap(\.double), edges.count == 4 else { return nil }
        return NormalizedBox(x: edges[0], y: edges[1], width: edges[2], height: edges[3])
    }

    private static func issue(_ value: JSONValue?, id: Int64) -> Issue? {
        guard let value, let text = value["description"]?.string else { return nil }
        let edges = ["x", "y", "w", "h"].compactMap { value[$0]?.double }
        return Issue(id: id, category: value["category"]?.string ?? "other", severity: value["severity"]?.int ?? 1,
                     confidence: value["confidence"]?.double ?? 0, text: text, detector: value["detector"]?.string ?? "",
                     box: edges.count == 4 ? NormalizedBox(x: edges[0], y: edges[1], width: edges[2], height: edges[3]) : nil)
    }
}
