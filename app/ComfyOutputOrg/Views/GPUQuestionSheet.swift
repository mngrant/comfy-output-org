import SwiftUI

/// The question before anything goes to a rented GPU, and before more of them are rented.
struct GPUQuestionSheet: View {
    @Environment(AppModel.self) private var model
    let question: RentedGPU.Question
    @State var position = 0.0

    private var plan: RentedGPU.Plan? { question.plans.indices.contains(Int(position)) ? question.plans[Int(position)] : question.plans.first }
    private var isMore: Bool { (plan?.new ?? 0) > 0 && (plan?.gpus ?? 1) > 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: "network").font(.title3.weight(.semibold))
            Text(RentedGPUQuestion.what(question, model)).fixedSize(horizontal: false, vertical: true)
            if let first = question.plans.first, let last = question.plans.last {
                if question.plans.count > 1 {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Slower")
                            Slider(value: $position, in: 0...Double(question.plans.count - 1), step: 1) { Text("Rented GPUs") }
                                .labelsHidden()
                                .accessibilityValue(AppModel.count(plan?.gpus ?? 1, "GPU"))
                            Text("Faster")
                        }
                        .foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline) {
                            fact("GPUs", (plan ?? first).gpus.formatted())
                            fact("Queue done in about", RentedGPU.time((plan ?? first).seconds))
                            fact("Likely cost", RentedGPU.money((plan ?? first).cost))
                        }
                        .padding(.top, 4)
                        if let limit = question.limit, plan == last { Text(limit).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    }
                    .padding(12)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
                } else if let limit = question.limit, first.seconds > 1800 {
                    Text(limit).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(RentedGPUQuestion.price(question, model, isMore ? plan : nil)).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 8) {
                if isMore, let plan {
                    button(question.isAdding || question.isRunning ? "Rent \(plan.new) More (at Most \(RentedGPU.money(plan.most)))" : "Rent \(plan.gpus) GPUs (at Most \(RentedGPU.money(plan.most)) in All)", isMain: true) {
                        model.rented.answer(question, useGPU: true, plan: plan)
                    }
                } else if let enough = question.enough {
                    button("Rent for up to \(enough.text(at: question.offer.price))", isMain: true) { model.rented.answer(question, useGPU: true, longer: true) }
                    button("Keep My Limits: \(question.terms.text(at: question.offer.price))") { model.rented.answer(question, useGPU: true) }
                } else {
                    button(question.isRunning ? "Use Rented GPU" : question.isForRunning ? "Rent GPU for the Queue" : "Rent GPU and Analyze", isMain: true) { model.rented.answer(question, useGPU: true) }
                }
                if question.isAdding {
                    button("Cancel", role: .cancel) { model.rented.question = nil }
                } else if question.isForRunning {
                    button("Keep Them on This Mac", role: .cancel) { model.rented.answer(question, useGPU: false) }
                } else {
                    button("Analyze on This Mac Only") { model.rented.answer(question, useGPU: false) }
                    button("Cancel", role: .cancel) { model.rented.question = nil }
                }
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private var title: String {
        if question.isAdding { return "Rent more GPUs for this queue?" }
        return model.rented.sendsWholeImages ? "Send whole images to a rented GPU?" : "Send close-ups to a rented GPU?"
    }

    private func fact(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title3.weight(.medium)).monospacedDigit()
            Text(name).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func button(_ title: String, role: ButtonRole? = nil, isMain: Bool = false, _ action: @escaping () -> Void) -> some View {
        let button = Button(role: role, action: action) { Text(title).frame(maxWidth: .infinity) }.controlSize(.large)
        if isMain { button.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction) }
        else if role == .cancel { button.keyboardShortcut(.cancelAction) }
        else { button }
    }
}
