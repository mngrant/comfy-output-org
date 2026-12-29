import SwiftUI

/// Where the grades agree with the person's own decisions, and which checks are too strict.
struct AccuracyView: View {
    @Environment(AppModel.self) private var model
    @State private var choices: [Choice]?
    @State private var problem: String?
    @State private var period = Period.all

    enum Period: String, CaseIterable {
        case all = "Any Time", month = "Last 30 Days", week = "Last 7 Days"

        var start: Double {
            switch self {
            case .all: 0
            case .month: Date.now.timeIntervalSince1970 - 30 * 86400
            case .week: Date.now.timeIntervalSince1970 - 7 * 86400
            }
        }
    }

    var body: some View {
        Group {
            if let problem {
                ContentUnavailableView("The Decisions Couldn’t Be Read", systemImage: "exclamationmark.triangle", description: Text(problem))
            } else if let choices {
                if choices.isEmpty { empty } else { report(Accuracy(choices, since: period.start)) }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Counts of every list, so this follows each new grade and decision.
        .task(id: model.arrangement.smartCounts) {
            do { (choices, problem) = (try await model.choices(), nil) } catch { problem = AppModel.plain(error) }
        }
    }

    private var empty: some View {
        ContentUnavailableView {
            Label("Nothing to Compare Yet", systemImage: "checkmark.circle.badge.questionmark")
        } description: {
            Text("Mark graded images as Keep (D) or Reject (X). This view then shows where the grades agree with you, and which checks are too strict.")
        }
    }

    private func report(_ accuracy: Accuracy) -> some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Analyzed", selection: $period) { ForEach(Period.allCases, id: \.self) { Text($0.rawValue) } }.fixedSize()
                Spacer()
                Button("Copy Summary", systemImage: "doc.on.doc") {
                    model.copy(accuracy.summary(period: period.rawValue.lowercased(), passAt: model.setting("pass_at"), failBelow: model.setting("fail_below")))
                }
                .help("Copies these numbers as text. It holds no file names, folders or prompts.")
            }
            .controlSize(.small)
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            Divider()
            if accuracy.choices.isEmpty {
                ContentUnavailableView("No Decisions in This Period", systemImage: "calendar", description: Text("Choose a longer one above."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 30) {
                        headline(accuracy)
                        verdicts(accuracy)
                        flaws(accuracy)
                        levels(accuracy)
                    }
                    .frame(maxWidth: 680, alignment: .leading)
                    .padding(28)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
        }
    }

    private func headline(_ accuracy: Accuracy) -> some View {
        let judged = accuracy.judged, share = Double(accuracy.agreeing) / Double(max(1, judged))
        return VStack(alignment: .leading, spacing: 6) {
            Text(judged < Accuracy.fewestChoices ? "Too few decisions to judge the grades yet"
                 : "The grades agree with you on \(share.formatted(.percent.precision(.fractionLength(0)))) of images")
                .font(.title2.weight(.semibold))
            Text(note(accuracy)).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ accuracy: Accuracy) -> String {
        var text = "That is \(accuracy.agreeing.formatted()) of \(AppModel.count(accuracy.judged, "image")) that passed or failed and that you marked Keep or Reject."
        if accuracy.judged < Accuracy.fewestChoices { text = "\(AppModel.count(accuracy.judged, "image")) passed or failed and \(accuracy.judged == 1 ? "was" : "were") marked Keep or Reject. It takes \(Accuracy.fewestChoices)." }
        if accuracy.otherVersions > 0 {
            text += " \(AppModel.count(accuracy.otherVersions, "rejected image")) \(accuracy.otherVersions == 1 ? "isn’t" : "aren’t") counted, because you kept another version of the same picture."
        }
        return text
    }

    // MARK: Grades

    private func verdicts(_ accuracy: Accuracy) -> some View {
        section("What you did with the images", "Choose a number to see the images.") {
            Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 9) {
                GridRow {
                    Text("Grade")
                    Text("You kept").gridColumnAlignment(.trailing)
                    Text("You rejected").gridColumnAlignment(.trailing)
                    Text("")
                }
                .foregroundStyle(.secondary)
                Divider()
                ForEach([Verdict.pass, .review, .fail], id: \.self) { verdict in
                    let kept = accuracy.ids(verdict, kept: true), rejected = accuracy.ids(verdict, kept: false)
                    GridRow {
                        Text(verdict.label)
                        number(kept, accuracy, "\(verdict.label), but you kept them", isWrong: verdict == .fail)
                        number(rejected, accuracy, "\(verdict.label), but you rejected them", isWrong: verdict == .pass)
                        Text(verdict == .fail && !kept.isEmpty ? "\(kept.count.formatted()) graded too strictly" : verdict == .pass && !rejected.isEmpty ? "\(rejected.count.formatted()) graded too kindly" : "")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func number(_ ids: [Int64], _ accuracy: Accuracy, _ title: String, isWrong: Bool = false) -> some View {
        let here = Set(accuracy.choices.filter(\.isHere).map(\.id)).intersection(ids), gone = ids.count - here.count
        let text = Text(ids.count.formatted()).monospacedDigit().fontWeight(isWrong && !ids.isEmpty ? .semibold : .regular)
        return Group {
            if here.isEmpty { text } else { Button { model.show(here, titled: title) } label: { text }.buttonStyle(.link) }
        }
        .help(here.isEmpty ? (ids.isEmpty ? "No images" : "These images are no longer in the library")
              : "Show \(AppModel.count(here.count, "image"))" + (gone == 0 ? "" : ". \(gone.formatted()) more are no longer in the library"))
        .accessibilityLabel("\(title): \(ids.count)")
    }

    // MARK: Checks

    private func flaws(_ accuracy: Accuracy) -> some View {
        section("Which checks you agree with", "Images with a serious flaw of each kind, and how many of them you kept all the same. An image can count in several rows.") {
            if accuracy.kinds.isEmpty {
                Text("None of these images had a serious flaw.")
            } else {
                Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 9) {
                    GridRow {
                        Text("Flaw")
                        Text("Images").gridColumnAlignment(.trailing)
                        Text("You kept").gridColumnAlignment(.trailing)
                        Text("What that says")
                    }
                    .foregroundStyle(.secondary)
                    Divider()
                    ForEach(accuracy.kinds) { kind in
                        GridRow {
                            Text(kind.name)
                            number(kind.kept + kind.rejected, accuracy, "\(kind.name) flaws")
                            number(kind.kept, accuracy, "\(kind.name) flaws, but you kept them", isWrong: kind.opinion == .tooStrict)
                            opinion(kind.opinion)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func opinion(_ opinion: Accuracy.Opinion) -> some View {
        switch opinion {
        case .tooFew: Text("Too few to tell").foregroundStyle(.secondary)
        case .tooStrict: Label("Too strict: you keep most of these", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        case .mixed: Text("Mixed").foregroundStyle(.secondary)
        case .useful: Label("Useful: you reject most of these", systemImage: "checkmark").foregroundStyle(.green)
        }
    }

    // MARK: Levels

    private func levels(_ accuracy: Accuracy) -> some View {
        let now = (pass: Int(Double(model.setting("pass_at")) ?? 0), fail: Int(Double(model.setting("fail_below")) ?? 0))
        return section("Pass and fail levels", "Now: pass at \(now.pass), fail below \(now.fail).") {
            if let levels = accuracy.levels {
                if let pass = levels.passAt {
                    if (pass, levels.failBelow) == (now.pass, now.fail) {
                        Text("These already fit your decisions best.")
                    } else {
                        HStack(spacing: 14) {
                            Text("Your decisions suggest: pass at \(pass), fail below \(levels.failBelow).")
                            Button("Use Suggested Levels") {
                                model.setSetting("pass_at", String(pass))
                                model.setSetting("fail_below", String(levels.failBelow))
                            }
                            .help("Applies to images you already graded too, without analyzing them again")
                        }
                    }
                } else {
                    Text("The grades don’t separate what you keep from what you reject well enough to suggest levels.")
                }
            } else {
                Text("Suggestions need \(Accuracy.fewestChoices) decisions, with 5 or more of each kind.")
            }
        }
    }

    private func section(_ title: String, _ note: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(note).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            content()
        }
    }
}
