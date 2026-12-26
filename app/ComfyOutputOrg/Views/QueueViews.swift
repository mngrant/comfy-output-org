import SwiftUI

/// Above the list of the queue: how far it is, how fast it goes, and what does the work.
struct QueueHeader: View {
    @Environment(AppModel.self) private var model
    @State private var showsGPU = false

    var body: some View {
        VStack(spacing: 0) {
            TimelineView(.periodic(from: .now, by: 5)) { context in
                HStack(spacing: 26) {
                    ForEach(facts(at: context.date), id: \.0) { name, value in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(value).font(.title3.weight(.medium)).monospacedDigit()
                            Text(name).font(.callout).foregroundStyle(.secondary)
                        }
                        .fixedSize()
                        .accessibilityElement(children: .combine)
                    }
                    Spacer(minLength: 0)
                    if model.rented.isOn {
                        Button("Rented GPU", systemImage: "network") { showsGPU = true }
                            .popover(isPresented: $showsGPU, arrowEdge: .bottom) { RentedGPUPanel().frame(width: 340) }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
        }
    }

    private func facts(at now: Date) -> [(String, String)] {
        guard model.queueIsOpen else {
            let waiting = model.stillWaiting.count
            return [("waiting", waiting.formatted())] + (model.runDone.isEmpty ? [] : [("graded last time", model.runDone.count.formatted())])
        }
        var facts = [("graded", (model.job?.done ?? 0).formatted()), ("waiting", model.queue.count.formatted())]
        if model.rented.isHolding { return facts + [("since \((model.rented.holdingSince ?? now).formatted(date: .omitted, time: .shortened))", "Standing still")] }
        if let pace = model.rented.measuredPace(at: now) { facts.append(("per image", "\(Int(pace.rounded())) s")) }
        if let left = model.rented.timeLeft(at: now) {
            facts.append((model.rented.isRoughGuess ? "left, a rough guess" : "left, about", RentedGPU.time(left)))
        }
        return facts
    }
}

/// The queue stands still because this Mac is kept free and there is no GPU. In every view, because nothing happens until
/// the person decides.
struct WaitingBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if Self.isShown(model) {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 12) {
                    Image(systemName: "pause.circle.fill").foregroundStyle(.orange).imageScale(.large).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.title(model)).fontWeight(.medium)
                        Text(Self.text(model)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Use This Mac") { model.rented.keepMacFree(false) }
                        .help("Turns off Keep This Mac Free, and goes on right away")
                    Button("Rent a GPU…", systemImage: "network") { model.rented.offerToRunning() }
                        .buttonStyle(.borderedProminent)
                        .help("For the images that still wait in the queue. You see the price first.")
                        .disabled(!model.rented.canJoin)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .background(.orange.opacity(0.18))
            .background(.bar)
        }
    }

    static func isShown(_ model: AppModel) -> Bool { model.rented.isHolding && model.rented.status == nil && !model.rented.isPreparing }

    static func title(_ model: AppModel) -> String {
        let count = max(1, model.queue.count)
        return "Nothing is being analyzed. \(AppModel.count(count, "image")) \(count == 1 ? "waits" : "wait")\(model.rented.isTimeUp ? ", because the rented GPU’s time is up" : " for a rented GPU")."
    }

    static func text(_ model: AppModel) -> String {
        var parts = [model.rented.explanation ?? "", "This Mac is kept free."].filter { !$0.isEmpty }
        if model.rented.retry != nil { parts.append("The app tries again every few minutes.") }
        if model.setting("app_mac_when_idle") == "1" { parts.append("After 15 minutes without keyboard or mouse, this Mac goes on by itself.") }
        return parts.joined(separator: " ")
    }
}
