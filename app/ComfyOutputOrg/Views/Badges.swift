import SwiftUI

/// Letter and color together, so the grade never depends on color alone.
struct GradeBadge: View {
    private let letter: String?
    private let grade: Double?
    private let failed: Bool
    private let showsNumber: Bool

    init(item: ImageItem, showsNumber: Bool = true) {
        letter = item.isGraded ? item.letter : nil
        grade = item.isGraded ? item.grade : nil
        failed = item.analysisFailed
        self.showsNumber = showsNumber
    }

    init(letter: String?, grade: Double?) {
        self.letter = letter
        self.grade = grade
        failed = false
        showsNumber = true
    }

    var body: some View {
        if let text {
            Text(text)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .foregroundStyle(style.text)
                .background(style.fill, in: .rect(cornerRadius: 5))
                .accessibilityLabel("Grade \(text)")
        } else if failed {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .padding(4)
                .background(.regularMaterial, in: .rect(cornerRadius: 5))
                .accessibilityLabel("Couldn’t be analyzed")
        }
    }

    private var text: String? {
        let number = grade.map { String(Int($0.rounded())) }
        let parts = [letter, showsNumber || letter == nil ? number : nil].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private var style: (fill: Color, text: Color) {
        switch letter {
        case "A": (Color(red: 0.36, green: 0.80, blue: 0.46), .black)
        case "B": (Color(red: 0.62, green: 0.84, blue: 0.40), .black)
        case "C": (Color(red: 0.98, green: 0.82, blue: 0.30), .black)
        case "D": (Color(red: 0.98, green: 0.62, blue: 0.26), .black)
        case "F": (Color(red: 0.78, green: 0.16, blue: 0.16), .white)
        default: (Color(white: 0.35), .white)
        }
    }
}

struct LikenessMark: View {
    let item: ImageItem

    var body: some View {
        if let likeness = item.likeness, item.isGraded, likeness != .notGraded || item.hasLikenessTransfer {
            Image(systemName: Self.symbol(likeness))
                .foregroundStyle(Self.color(likeness))
                .accessibilityLabel(likeness.label)
                .help(likeness.label)
        }
    }

    static func symbol(_ verdict: LikenessVerdict) -> String {
        switch verdict {
        case .pass: "person.crop.circle.badge.checkmark"
        case .review: "person.crop.circle.badge.exclamationmark"
        case .fail: "person.crop.circle.badge.xmark"
        case .notGraded: "person.crop.circle.badge.questionmark"
        }
    }

    static func color(_ verdict: LikenessVerdict) -> Color {
        switch verdict {
        case .pass: .green
        case .review: .orange
        case .fail: .red
        case .notGraded: .secondary
        }
    }
}

struct DecisionMark: View {
    let decision: Decision

    var body: some View {
        switch decision {
        case .none: EmptyView()
        case .keep: mark("checkmark.circle.fill", .green)
        case .reject: mark("xmark.circle.fill", .red)
        }
    }

    private func mark(_ symbol: String, _ color: Color) -> some View {
        Image(systemName: symbol)
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, color)
            .font(.title3)
            .shadow(radius: 1)
            .accessibilityLabel(decision.label)
    }
}

/// Click a star to rate. Click the current rating to clear it.
struct RatingControl: View {
    let rating: Int?
    let set: (Int) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(1...5, id: \.self) { star in
                Button {
                    set(rating == star ? 0 : star)
                } label: {
                    Image(systemName: star <= (rating ?? 0) ? "star.fill" : "star")
                }
                .buttonStyle(.plain)
                .foregroundStyle(star <= (rating ?? 0) ? .yellow : .secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Rating")
        .accessibilityValue(rating.map { $0 == 0 ? "Not rated" : "\($0) of 5" } ?? "Different ratings")
        .accessibilityAdjustableAction { direction in
            let current = rating ?? 0
            set(direction == .increment ? min(current + 1, 5) : max(current - 1, 0))
        }
        .help("Rate from 1 to 5. The number keys work too, and 0 clears.")
    }
}

/// Keep, Reject and Clear.
struct DecisionButtons: View {
    let decision: Decision?
    var showsTitles = true
    let set: (Decision) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button { set(decision == .keep ? .none : .keep) } label: { Label("Keep", systemImage: "checkmark.circle") }
                .tint(decision == .keep ? .green : nil)
                .help("Keep (D or K)")
                .accessibilityLabel("Keep")
                .accessibilityAddTraits(decision == .keep ? .isSelected : [])
            Button { set(decision == .reject ? .none : .reject) } label: { Label("Reject", systemImage: "xmark.circle") }
                .tint(decision == .reject ? .red : nil)
                .help("Reject (X)")
                .accessibilityLabel("Reject")
                .accessibilityAddTraits(decision == .reject ? .isSelected : [])
        }
        .buttonStyle(.bordered)
        .labelStyle(DecisionLabelStyle(showsTitle: showsTitles))
    }

    private struct DecisionLabelStyle: LabelStyle {
        let showsTitle: Bool

        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 4) {
                configuration.icon
                if showsTitle { configuration.title.fixedSize() }
            }
        }
    }
}

extension ImageItem {
    /// One sentence for VoiceOver.
    var spokenDescription: String {
        var parts = [filename]
        if status == .cloudOnly { parts.append("in iCloud only") }
        if status == .missing { parts.append("missing") }
        if isGraded {
            parts.append("grade \([letter, grade.map { String(Int($0.rounded())) }].compactMap(\.self).joined(separator: ", "))")
            if isProvisional { parts.append("provisional") }
            if let likeness, likeness != .notGraded || hasLikenessTransfer { parts.append(likeness.label) }
            if issueCount > 0 { parts.append(AppModel.count(issueCount, "issue")) }
        } else {
            parts.append(analysisFailed ? "couldn’t be analyzed" : "not analyzed")
        }
        if review.decision != .none { parts.append(review.decision.label) }
        if review.rating > 0 { parts.append("rated \(review.rating) of 5") }
        return parts.joined(separator: ", ")
    }
}
