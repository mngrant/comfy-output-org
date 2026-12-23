import SwiftUI

/// Settings > Rented GPU.
struct RemoteSettings: View {
    @Environment(AppModel.self) private var model
    @State private var newKey = ""
    @State private var keyProblem: String?
    @State private var isWarning = false
    @State private var isWarningAboutFaces = false

    private var rented: RentedGPU { model.rented }

    var body: some View {
        Form {
            Section {
                Toggle("Check close-ups on a rented GPU", isOn: Binding(
                    get: { rented.isOn }, set: { if $0 { isWarning = true } else { model.setSetting("remote_enabled", "0") } }))
                LabeledContent("Status") { status }
            } footer: {
                note("Speeds up large analyses. Close-ups of hands (two of each) and mouths go to a computer you rent by the second from Runpod. Whole images, prompts and file names stay on this Mac. A GPU is rented only for runs of \(model.setting("remote_min_images")) images or more. The app asks before each of them, and deletes the rented computer afterwards.")
            }
            Section {
                SecureField(rented.hasKey ? "Replace key" : "Runpod key", text: $newKey, prompt: Text("Paste it here"))
                if let keyProblem { Text(keyProblem).foregroundStyle(.red) }
                HStack {
                    Button("Test Connection") { Task { await rented.testConnection() } }
                        .disabled(!rented.hasKey || rented.connection == .testing)
                        .help("Asks Runpod for a price. Nothing is rented or sent.")
                    Spacer()
                    if rented.hasKey { Button("Remove Key") { change { try rented.removeKey() } } }
                    Button("Save Key") { change { try rented.saveKey(newKey); newKey = "" } }
                        .disabled(newKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text("Your Runpod account")
            } footer: {
                note("In Runpod, open Settings > API Keys and create a Restricted key that can only read the GPU catalog and read and write Pods. Don’t use one with all permissions. The key is kept in this Mac’s Keychain.")
            }
            Section {
                Toggle("Send faces too", isOn: Binding(
                    get: { model.setting("remote_faces") == "1" }, set: { if $0 { isWarningAboutFaces = true } else { model.setSetting("remote_faces", "0") } }))
            } header: {
                Text("What may be sent")
            } footer: {
                note("Hands and mouths are sent when this is off. A cropped face still shows who someone is, so faces stay here unless you turn this on. A hand close-up that clearly shows a face the app found stays here too.")
            }
            Section {
                stepper("Highest price per hour", "remote_max_price", 0.1...5, 0.1) { RentedGPU.money($0) }
                stepper("Most to spend per run", "remote_spend_limit", 0.25...50, 0.25) { RentedGPU.money($0) }
                stepper("Longest time", "remote_max_minutes", 10...720, 10) { "\(Int($0)) minutes" }
                stepper("Delete when unused for", "remote_idle_minutes", 1...30, 1) { AppModel.count(Int($0), "minute") }
                stepper("Only offer it from", "remote_min_images", 1...500, 5) { AppModel.count(Int($0), "image") }
            } header: {
                Text("Limits")
            } footer: {
                note("The rented computer needs several minutes to start, so small runs are quicker on this Mac.")
            }
            Section {
                DisclosureGroup("Advanced") {
                    field("Model on Hugging Face", "remote_model")
                    field("Model version", "remote_model_revision")
                    field("GPU types, best first", "remote_gpus")
                    field("Network volume ID", "remote_volume", prompt: "None")
                    field("Data center of the volume", "remote_data_center", prompt: "None")
                }
            } footer: {
                note("The standard model needs a GPU with 48 GB. A network volume keeps the model between runs for a monthly fee.")
            }
        }
        .formStyle(.grouped)
        .disabled(model.phase != .ready || rented.status != nil)
        .task { rented.lookForKey() }
        .confirmationDialog("Let close-ups leave this Mac?", isPresented: $isWarning, titleVisibility: .visible) {
            Button("Turn On") { model.setSetting("remote_enabled", "1") }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Until now, your images never left this Mac. With this on, close-ups of hands and mouths are sent over the internet to a computer rented from Runpod, and you pay Runpod for its time. You’re asked before every run.")
        }
        .confirmationDialog("Send faces to the rented GPU?", isPresented: $isWarningAboutFaces, titleVisibility: .visible) {
            Button("Send Faces Too") { model.setSetting("remote_faces", "1") }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A cropped face still shows who someone is. Only turn this on if everyone in your images would be fine with that.")
        }
    }

    @ViewBuilder private var status: some View {
        if !rented.hasKey {
            Text("Not connected yet")
        } else {
            switch rented.connection {
            case .untested: Text("Key saved, not tested")
            case .testing: ProgressView().controlSize(.small)
            case .works(let offer): Text("Connected. \(offer.gpu) is available for \(RentedGPU.money(offer.price)) an hour. Nothing is rented yet.")
            case .failed(let problem): Text(problem).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    private func note(_ text: String) -> some View { Text(text).foregroundStyle(.secondary) }

    private func change(_ action: () throws -> Void) {
        do {
            try action()
            keyProblem = nil
        } catch {
            keyProblem = AppModel.plain(error)
        }
    }

    private func stepper(_ title: String, _ key: String, _ range: ClosedRange<Double>, _ step: Double, _ text: (Double) -> String) -> some View {
        let current = Double(model.setting(key)) ?? range.lowerBound
        return Stepper(value: Binding(get: { current }, set: { model.setSetting(key, step < 1 ? String(format: "%.2f", $0) : String(Int($0))) }), in: range, step: step) {
            LabeledContent(title) { Text(text(current)).monospacedDigit() }
        }
    }

    private func field(_ title: String, _ key: String, prompt: String = "") -> some View {
        TextField(title, text: Binding(get: { model.setting(key) }, set: { model.setSetting(key, $0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
                  prompt: Text(prompt))
    }
}

/// Stays up for as long as a pod exists or close-ups may be sent.
struct RentedGPUBadge: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let status = model.rented.status {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 12) {
                    Image(systemName: "network").foregroundStyle(.orange).accessibilityHidden(true)
                    TimelineView(.periodic(from: status.since, by: 1)) { context in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title(status)).fontWeight(.medium)
                            Text("\(Duration.seconds(max(0, context.date.timeIntervalSince(status.since))).formatted(.time(pattern: .minuteSecond))), about \(RentedGPU.money(status.cost(at: context.date))) of at most \(RentedGPU.money(status.limit))")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                    Spacer()
                    Button("Stop and Delete Pod") { model.rented.stop() }
                        .disabled(status.state == .ending)
                        .help("Ends the rental now. The analysis goes on with the model on this Mac.")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .background(.orange.opacity(0.12))
            .background(.bar)
        } else if model.rented.isPreparing {
            VStack(spacing: 0) {
                Divider()
                HStack { ProgressView().controlSize(.small); Text("Asking Runpod for a price…"); Spacer() }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }
            .background(.bar)
        }
    }

    private func title(_ status: RentedGPU.Status) -> String {
        switch status.state {
        case .starting: "Rented GPU (\(status.gpu)) is starting. \(status.step.number): \(status.step.text)."
        case .ready: "Close-ups are being sent to a rented GPU (\(status.gpu))"
        case .ending: "Deleting the rented GPU…"
        }
    }
}

/// In the live view: which pod is in use and what went there, or why none is.
struct RentedGPUPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let rented = model.rented
        if rented.isOn || rented.status != nil {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(title, systemImage: "network").font(.headline)
                        .foregroundStyle(rented.status == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                    Spacer()
                    SettingsLink { Text("Settings…") }.controlSize(.small)
                }
                if let status = rented.status {
                    if status.state == .starting {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(status.step.number): \(status.step.text)").foregroundStyle(.primary)
                                Text("\(Duration.seconds(max(0, context.date.timeIntervalSince(status.since))).formatted(.time(pattern: .minuteSecond))) so far. Starting usually takes 4 to 10 minutes. Until then, close-ups are checked on this Mac.")
                                    .monospacedDigit()
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text("\(status.gpu) on Runpod, \(RentedGPU.money(status.price)) an hour")
                    if let pod = status.pod {
                        HStack(spacing: 6) {
                            Text("Pod \(pod)").monospaced().textSelection(.enabled)
                            if let console = URL(string: "https://console.runpod.io/pods") { Link("Open Runpod", destination: console) }
                        }
                    }
                } else if let explanation = rented.explanation {
                    Text(explanation).fixedSize(horizontal: false, vertical: true)
                }
                if rented.status != nil || rented.tally.sentCount > 0 {
                    Text(Self.counts(rented.tally)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Nothing was sent.")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            Divider()
        }
    }

    private var title: String {
        switch model.rented.status?.state {
        case nil: "Rented GPU: not in use"
        case .starting: "Rented GPU: starting"
        case .ready: "Rented GPU: ready"
        case .ending: "Rented GPU: being deleted"
        }
    }

    static func counts(_ tally: RentedGPU.Tally) -> String {
        let kinds = [("hand", "view of hands", "views of hands"), ("mouth", "mouth", "mouths"), ("face", "face", "faces")].compactMap { kind, one, many in
            tally.sent[kind].map { AppModel.count($0, one, plural: many) }
        }
        let sent = kinds.isEmpty ? "Nothing was sent yet." : "Sent: \(kinds.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))). Answered: \(tally.answered.formatted())."
        return tally.here == 0 ? sent : "\(sent) Checked on this Mac: \(tally.here.formatted())."
    }
}

/// The question before each run.
struct RentedGPUQuestion: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.confirmationDialog("Send close-ups to a rented GPU?", isPresented: Binding(
            get: { model.rented.question != nil }, set: { if !$0 { model.rented.question = nil } }),
            titleVisibility: .visible, presenting: model.rented.question) { question in
            Button("Rent GPU and Analyze") { model.rented.answer(question, useGPU: true) }
            Button("Analyze on This Mac Only") { model.rented.answer(question, useGPU: false) }
            Button("Cancel", role: .cancel) {}
        } message: { Text(Self.text($0, model)) }
    }

    static func text(_ question: RentedGPU.Question, _ model: AppModel) -> String {
        let faces = model.setting("remote_faces") == "1", limit = Double(model.setting("remote_spend_limit")) ?? 0
        let each = RentedGPU.closeUpsPerImage(withFaces: faces), images = question.images.count
        let cost = RentedGPU.estimate(images: images, withFaces: faces, price: question.offer.price, limit: limit)
        let low = RentedGPU.money(cost.lowerBound), high = RentedGPU.money(cost.upperBound)
        return """
            \(AppModel.count(images, "image")) may send close-ups of \(faces ? "faces, hands and mouths" : "hands and mouths") to Runpod. \
            Each hand is sent twice, the second time from closer. That is at most \(each) close-ups per image, \((each * images).formatted()) in total.

            The GPU (\(question.offer.gpu)) costs \(RentedGPU.money(question.offer.price)) an hour. A rough guess for this run is \(low == high ? low : "\(low) to \(high)"). \
            It is never used beyond \(RentedGPU.money(limit)), and it is deleted when the run ends.
            """
    }
}
