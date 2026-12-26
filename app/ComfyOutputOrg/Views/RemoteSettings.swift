import SwiftUI

/// Settings > Rented GPU.
struct RemoteSettings: View {
    @Environment(AppModel.self) private var model
    @State private var newKey = ""
    @State private var keyProblem: String?
    @State private var isWarning = false
    @State private var isWarningAboutFaces = false
    @State private var isWarningAboutWholeImages = false

    private var rented: RentedGPU { model.rented }
    /// What a pod was made with can't change while it exists.
    private var hasPod: Bool { rented.status != nil || rented.isBusy }

    var body: some View {
        Form {
            if let pod = rented.status {
                Section {
                    LabeledContent(rented.pods.count > 1 ? "\(rented.pods.count) GPUs are rented" : "A GPU (\(pod.gpu)) is rented") {
                        Button(rented.pods.count > 1 ? "Stop and Delete All" : "Stop and Delete Pod") { rented.stop() }.disabled(pod.state == .ending)
                    }
                } footer: {
                    note("What is grayed out below can be changed once the pod is deleted.")
                }
            }
            Section {
                Toggle("Check close-ups on a rented GPU", isOn: Binding(
                    get: { rented.isOn }, set: { if $0 { isWarning = true } else { model.setSetting("remote_enabled", "0") } }))
                LabeledContent("Status") { status }
            } footer: {
                note("Speeds up large analyses. Close-ups of hands (two of each) and mouths go to a computer you rent by the second from Runpod. Prompts and file names always stay on this Mac, and so do whole images unless you choose otherwise below. A GPU is rented only for runs of \(model.setting("remote_min_images")) images or more. The app asks before each of them, and says below how long the rented computer stays on afterwards.")
            }
            .disabled(hasPod)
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
            .disabled(hasPod)
            Section {
                Toggle("Send faces too", isOn: Binding(
                    get: { rented.sendsFaces }, set: { if $0 { isWarningAboutFaces = true } else { model.setSetting("remote_faces", "0") } }))
                    .disabled(rented.sendsWholeImages)
                Toggle("Send whole images too", isOn: Binding(
                    get: { rented.sendsWholeImages }, set: { if $0 { isWarningAboutWholeImages = true } else { model.setSetting("remote_whole", "0") } }))
            } header: {
                Text("What may be sent")
            } footer: {
                note("Hands and mouths are always sent. A cropped face still shows who someone is, so faces stay here unless you turn this on. A hand close-up that clearly shows a face the app found stays here too.\n\nWhole images are the biggest help: without them, the rented GPU mostly waits for this Mac. They are made smaller first, and include faces.")
            }
            .disabled(rented.isBusy)
            Section {
                Toggle("Keep this Mac free", isOn: Binding(get: { rented.wantsMacFree }, set: { rented.keepMacFree($0) }))
                    .disabled(!rented.isOn || rented.whyNotFree != nil)
                Toggle("Go on with this Mac when nobody uses it", isOn: Binding(get: { model.setting("app_mac_when_idle") == "1" }, set: { model.setSetting("app_mac_when_idle", $0 ? "1" : "0") }))
                    .disabled(!rented.wantsMacFree)
            } header: {
                Text("Working on this Mac meanwhile")
            } footer: {
                note("For when you need this Mac’s graphics power yourself. The rented GPU then does all the looking. While none is ready, the queue waits.\n\nTwo checks can only be done here: the hand checker, and whether your prompt asked for a look, because prompts are never sent. They wait, and grades without them are marked as provisional until you let this Mac catch up. Needs “Send whole images too”. You can also switch this in the live view.\n\nWhen the queue waits because no GPU is there, and nobody touched the keyboard or mouse for 15 minutes, this Mac goes on by itself. It stops again within moments when you are back. Turn that off if other programs work on this Mac while you are away.")
            }
            Section {
                stepper("Highest price per hour", "remote_max_price", 0.1...5, 0.1) { RentedGPU.money($0) }
                stepper("Most to spend per rental", "remote_spend_limit", 0.25...50, 0.25) { RentedGPU.money($0) }
                stepper("Longest time", "remote_max_minutes", 10...720, 10) { "\(Int($0)) minutes" }
                stepper("Delete when unused for", "remote_idle_minutes", 1...30, 1) { AppModel.count(Int($0), "minute") }
                Picker("When a run ends", selection: Binding(get: { model.setting("remote_keep_minutes") }, set: { model.setSetting("remote_keep_minutes", $0) })) {
                    Text("Delete the GPU").tag("0")
                    ForEach(keepChoices, id: \.self) { Text("Leave it on for \(AppModel.count($0, "minute"))").tag(String($0)) }
                }
                stepper("Only offer it from", "remote_min_images", 1...500, 5) { AppModel.count(Int($0), "image") }
            } header: {
                Text("Limits")
            } footer: {
                note("The rented computer needs several minutes to start, so small runs are quicker on this Mac.\n\nWhen a run needs longer than these limits allow, the question before it offers more time for that one rental, with the price. For a large queue it also offers several GPUs side by side, each with a limit of its own. These limits stay as they are.\n\nWhen a run ends, the computer stays on for the time you chose, even after you quit the app, and costs money while it waits. It is deleted when it stayed unused that long, or when a limit is reached. Stopping an analysis always asks what to do with it. Runs of any size can use it.")
            }
            .disabled(hasPod)
            Section {
                DisclosureGroup("Advanced") {
                    field("Model on Hugging Face", "remote_model")
                    field("Model version", "remote_model_revision")
                    field("GPU types, best first", "remote_gpus")
                    Picker("Server software", selection: Binding(get: { model.setting("remote_image") == Self.standardImage ? Self.standardImage : "" }, set: { model.setSetting("remote_image", $0) })) {
                        Text("Smaller download, 8 GB").tag("")
                        Text("Standard, 10 GB").tag(Self.standardImage)
                    }
                    field("Network volume ID", "remote_volume", prompt: "None")
                    field("Data center of the volume", "remote_data_center", prompt: "None")
                }
            } footer: {
                note("The standard model needs a GPU with 48 GB. A network volume keeps the model between runs for a monthly fee. Both kinds of server software do the same. The smaller one should start faster. If Runpod can’t start it within 10 minutes, the GPU is deleted and the app says so. Then choose the standard one.")
            }
            .disabled(hasPod)
        }
        .formStyle(.grouped)
        .disabled(model.phase != .ready)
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
        .confirmationDialog("Send whole images to the rented GPU?", isPresented: $isWarningAboutWholeImages, titleVisibility: .visible) {
            Button("Send Whole Images") { model.setSetting("remote_whole", "1") }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The complete picture then leaves this Mac, with every face and everything in the background. It goes to a computer rented from Runpod, and is deleted with it. Prompts, file names and metadata still stay here. Don’t turn this on for images that must not leave this Mac.")
        }
    }

    static let standardImage = "vllm/vllm-openai:v0.35.0"
    private var keepChoices: [Int] { Set([5, 10, 15, 20, 30, 60] + (rented.keepMinutes > 0 ? [rented.keepMinutes] : [])).sorted() }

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
                            if let trouble = model.rented.trouble {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Label(trouble, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                    Button("Dismiss", systemImage: "xmark") { model.rented.trouble = nil }.labelStyle(.iconOnly).buttonStyle(.borderless)
                                }
                            }
                            Text("\(Duration.seconds(max(0, context.date.timeIntervalSince(status.since))).formatted(.time(pattern: .minuteSecond))), about \(RentedGPU.money(model.rented.cost(at: context.date))) of at most \(RentedGPU.money(model.rented.limit))\(deletion(status, at: context.date))")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                    Spacer()
                    if model.rented.isPreparing { ProgressView().controlSize(.small); Text("Asking Runpod for a price…").fixedSize() }
                    AddGPUButton()
                    Button(model.rented.pods.count > 1 ? "Stop and Delete All" : "Stop and Delete Pod") { model.rented.stop() }
                        .disabled(!model.rented.pods.contains(where: \.isUsable))
                        .help(model.rented.keepsMacFree ? "Ends the rental now. The queue then waits, because this Mac is kept free." : "Ends the rental now. The analysis goes on with the model on this Mac.")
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

    private func deletion(_ status: RentedGPU.Status, at now: Date) -> String {
        guard model.rented.isWaiting, let end = status.unusedUntil else {
            return status.state == .ending ? "" : ", \(RentedGPU.time((model.rented.ends ?? status.ends).timeIntervalSince(now))) left"
        }
        return ". Deleted in \(Duration.seconds(max(0, end.timeIntervalSince(now))).formatted(.time(pattern: .minuteSecond))) if it stays unused"
    }

    private func title(_ status: RentedGPU.Status) -> String {
        if model.rented.pods.count > 1 {
            let states = RentedGPU.Status.State.allCases.compactMap { state in
                let count = model.rented.pods.count { $0.status.state == state }
                return count == 0 ? nil : "\(count) \(state.text)"
            }
            return "\(model.rented.pods.count) rented GPUs work side by side: \(states.formatted(.list(type: .and, width: .narrow).locale(Locale(identifier: "en_US"))))"
        }
        return switch status.state {
        case .starting: "Rented GPU (\(status.gpu)) is starting. \(status.step.number): \(status.step.text)."
        case .ready where model.rented.isWaiting: "A rented GPU (\(status.gpu)) is waiting for the next run"
        case .ready where model.rented.sendsWholeImages: "Whole images are being sent to a rented GPU (\(status.gpu))"
        case .ready: "Close-ups are being sent to a rented GPU (\(status.gpu))"
        case .ending: "Deleting the rented GPU…"
        }
    }
}

/// Under the pod's bar: the queue needs longer than the pod may stay, or the pod is gone already.
struct GPUTimeBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.queueIsOpen, model.rented.status != nil || model.rented.isTimeUp, !WaitingBar.isShown(model) {
            TimelineView(.periodic(from: .now, by: 5)) { context in
                if let outlook = model.rented.outlook(at: context.date) {
                    VStack(spacing: 0) {
                        Divider()
                        HStack(spacing: 12) {
                            Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.orange).accessibilityHidden(true)
                            Text(Self.text(outlook, model, at: context.date))
                                .frame(maxWidth: .infinity, alignment: .leading)  // never .fixedSize here: it makes the whole window's content taller than the window
                            button(outlook)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    }
                    .background(.bar)
                }
            }
        }
    }

    @ViewBuilder private func button(_ outlook: RentedGPU.Outlook) -> some View {
        switch outlook {
        case .short(_, let terms):
            Button("Rent Another Then (at Most \(RentedGPU.money(terms.spend)))") { model.rented.rentAnother(terms) }
                .help("Nothing is rented until this GPU’s time is up, and you can change your mind.")
        case .planned:
            Button("Don’t Rent Another") { model.rented.dontRentAnother() }
        case .timeUp:
            Button("Rent Another GPU…", systemImage: "network") { model.rented.offerToRunning() }
                .help("For the images that still wait in the queue. You see the price first.")
                .disabled(!model.rented.canJoin)
        }
    }

    static func text(_ outlook: RentedGPU.Outlook, _ model: AppModel, at now: Date = .now) -> String {
        let price = model.rented.status?.price ?? 0
        switch outlook {
        case .short(let images, let terms):
            let left = RentedGPU.time(model.rented.ends?.timeIntervalSince(now) ?? 0)
            return "The \(model.rented.pods.count > 1 ? "GPUs have" : "GPU has") \(left) left. About \(AppModel.count(images, "image")) won’t be done by then. Another GPU could take them, for up to \(RentedGPU.time(terms.seconds(at: price)))."
        case .planned(let terms):
            return "When this GPU’s time is up, another one is rented for up to \(terms.text(at: price)), if images are left."
        case .timeUp(let images):
            if model.rented.keepsMacFree {
                return "The rented GPU’s time is up, and \(AppModel.count(images, "image")) \(images == 1 ? "waits" : "wait") because this Mac is kept free.\(model.rented.explanation.map { " \($0)" } ?? "")"
            }
            let time = model.rented.timeLeft(at: now).map { " This Mac needs about \(RentedGPU.time($0)) for \(images == 1 ? "it" : "them")." } ?? ""
            let why = model.rented.explanation.map { $0.hasPrefix("No other GPU") ? " \($0)" : "" } ?? ""
            return "The rented GPU’s time is up, and \(AppModel.count(images, "image")) \(images == 1 ? "is" : "are") left.\(time)\(why)"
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
                                Text("\(Duration.seconds(max(0, context.date.timeIntervalSince(status.since))).formatted(.time(pattern: .minuteSecond))) so far. Starting usually takes 4 to 10 minutes. \(rented.keepsMacFree ? "Until then, the queue waits." : "Until then, close-ups are checked on this Mac.")")
                                    .monospacedDigit()
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text("\(status.gpu) on Runpod, \(RentedGPU.money(status.price)) an hour\(rented.pods.count > 1 ? " each" : "")")
                    if let left = rented.timeLeft(), rented.isUsedByRun {
                        Text("Queue: \(rented.uncovered().map { "\(AppModel.count($0, "image")) won’t be done in this time" } ?? (rented.isRoughGuess ? "roughly" : "about") + " " + RentedGPU.time(left)). \(rented.pods.count > 1 ? "GPUs" : "GPU"): \(RentedGPU.time((rented.ends ?? status.ends).timeIntervalSinceNow)) left.").monospacedDigit()
                    }
                    ForEach(rented.pods) { pod in
                        if let name = pod.status.pod {
                            HStack(spacing: 6) {
                                Text("Pod \(name)").monospaced().textSelection(.enabled)
                                if rented.pods.count > 1 {
                                    Text(pod.status.state.text)
                                    Button("Delete") { rented.stop(pod) }.controlSize(.small).disabled(!pod.isUsable).help("The others go on.")
                                }
                                if pod === rented.pods.first, let console = URL(string: "https://console.runpod.io/pods") { Link("Open Runpod", destination: console) }
                            }
                        }
                    }
                }
                if let explanation = rented.explanation { Text(explanation).fixedSize(horizontal: false, vertical: true) }
                if rented.status != nil || rented.tally.sentCount > 0 {
                    Text(Self.counts(rented.tally)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Nothing was sent.")
                }
                if rented.canJoin {
                    if rented.isUsedByRun {
                        Text("\(AppModel.count(rented.notAgreed.count, "waiting image")) \(rented.notAgreed.count == 1 ? "stays" : "stay") on this Mac, because you added \(rented.notAgreed.count == 1 ? "it" : "them") later.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    JoinGPUButton()
                }
                AddGPUButton()
                if rented.showsAdd, !rented.isPreparing, rented.question == nil, let why = rented.whyNotAdd { Text(why).fixedSize(horizontal: false, vertical: true) }
                KeepMacFreeToggle()
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            Divider()
        }
    }

    private var title: String {
        if model.rented.pods.count > 1 { return "\(model.rented.pods.count) rented GPUs" }
        return switch model.rented.status?.state {
        case nil: "Rented GPU: not in use"
        case .starting: "Rented GPU: starting"
        case .ready: "Rented GPU: ready"
        case .ending: "Rented GPU: being deleted"
        }
    }

    static func counts(_ tally: RentedGPU.Tally) -> String {
        let kinds = [("full", "whole image", "whole images"), ("scene", "whole image again to check its look", "whole images again to check their look"), ("hand", "view of hands", "views of hands"), ("mouth", "mouth", "mouths"), ("face", "face", "faces"), ("fit", "person", "people"), ("spot", "place checked again", "places checked again")].compactMap { kind, one, many in
            tally.sent[kind].map { AppModel.count($0, one, plural: many) }
        }
        let sent = kinds.isEmpty ? "Nothing was sent yet." : "Sent: \(kinds.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))). Answered: \(tally.answered.formatted())."
        return tally.here == 0 ? sent : "\(sent) Checked on this Mac: \(tally.here.formatted())."
    }
}

/// In the live view, so that this Mac can be had back at any time.
struct KeepMacFreeToggle: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let rented = model.rented
        VStack(alignment: .leading, spacing: 3) {
            Toggle(isOn: Binding(get: { rented.wantsMacFree && rented.whyNotFree == nil }, set: { rented.keepMacFree($0) })) {
                Text("Keep This Mac Free").foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(rented.whyNotFree != nil)
            Text(explanation).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 4)
    }

    private var explanation: String {
        let rented = model.rented
        if let why = rented.whyNotFree { return why }
        if rented.isFillingIn { return "Nobody is using this Mac, so it goes on with the queue. It is free again as soon as you are back or a GPU is ready." }
        guard rented.keepsMacFree else { return "Leaves this Mac’s models off, so you can use its graphics power yourself." }
        if rented.isHolding, rented.status == nil, model.queue.isEmpty { return "The last image waits for a GPU. Turn this off to finish it on this Mac." }
        if rented.isHolding, rented.status == nil { return "The queue waits. Rent another GPU, or turn this off to go on with this Mac." }
        if rented.isHolding, rented.readyCount > 0 { return "What is left waits, because you haven’t agreed to send it. Turn this off to check it on this Mac." }
        return "The hand checker and questions about your prompts wait until you turn this off. Until then, those grades are provisional."
    }
}

/// Moves what still waits in the running analysis to a rented GPU. Asks first.
struct JoinGPUButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.rented.canJoin {
            Button(model.rented.isUsedByRun ? "Send Those Too…" : "Use a Rented GPU…", systemImage: "network") { model.rented.offerToRunning() }
                .help("For the images that still wait in the queue. You see the price first.")
        }
    }
}

/// There for as long as a run uses a rented GPU. The question then says whether more would help.
struct AddGPUButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.rented.showsAdd {
            Button("Add GPUs…", systemImage: "plus") { model.rented.offerMore() }
                .disabled(!model.rented.canAdd)
                .help(model.rented.whyNotAdd ?? "Rents more GPUs that share the rest of the queue. You see time and cost first.")
        }
    }
}

/// The question before each run.
struct RentedGPUQuestion: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        @Bindable var rented = model.rented
        content.sheet(item: $rented.question) { GPUQuestionSheet(question: $0) }
        .background {
            @Bindable var model = model
            Color.clear.confirmationDialog("Leave the rented GPU on for another batch?", isPresented: $model.isAskingAboutPod, titleVisibility: .visible) {
                Button("Stop and Leave GPU On") { model.stopJob(keepingPod: true) }
                Button("Stop and Delete GPU", role: .destructive) { model.stopJob(keepingPod: false) }
                Button("Keep Analyzing", role: .cancel) {}
            } message: { Text(Self.stopText(model)) }
        }
    }

    static func stopText(_ model: AppModel) -> String {
        "Finished grades are saved. If you leave the GPU on, the next batch starts right away. It costs \(RentedGPU.money(model.rented.status?.price ?? 0)) an hour and deletes itself when it was unused for \(AppModel.count(model.rented.waitMinutes, "minute")).\(model.rented.pods.count > 1 ? " Only one GPU stays. The others are deleted now." : "")"
    }

    static func text(_ question: RentedGPU.Question, _ model: AppModel) -> String { "\(what(question, model))\n\n\(price(question, model))" }

    /// What leaves this Mac.
    static func what(_ question: RentedGPU.Question, _ model: AppModel) -> String {
        let faces = model.rented.sendsFaces, whole = model.rented.sendsWholeImages, images = question.images.count
        let each = RentedGPU.closeUpsPerImage(withFaces: faces, withWhole: whole)
        if question.isAdding { return "\(AppModel.count(images, "image")) \(images == 1 ? "waits" : "wait") that may already be sent. More GPUs would share them. Nothing else is sent, and each image is still sent only once unless a GPU fails." }
        return whole
            ? "\(AppModel.count(images, "whole image")) and close-ups from them will leave this Mac and go to Runpod. They show every face and everything in the background."
            : """
            \(AppModel.count(images, "image")) may send close-ups of \(faces ? "faces, hands and mouths" : "hands and mouths") to Runpod. \
            Each hand is sent twice, the second time from closer. That is at most \(each) close-ups per image, \((each * images).formatted()) in total.
            """
    }

    /// What it costs, and what happens to the pod afterwards. With `more`, about several side by side.
    static func price(_ question: RentedGPU.Question, _ model: AppModel, _ more: RentedGPU.Plan? = nil) -> String {
        let limit = question.terms.spend, images = question.images.count, hourly = RentedGPU.money(question.offer.price), keep = model.rented.keepMinutes
        let after = keep > 0 ? "it is deleted when it was unused for \(AppModel.count(model.rented.waitMinutes, "minute"))" : "it is deleted when the run ends"
        if let more {
            let each = "Each new one runs for at most \(more.terms.text(at: question.offer.price))"
            let guess = "Time and cost are \(model.rented.isSpeedMeasured ? "worked out from what was measured" : "rough guesses, because nothing was measured yet")."
            if question.isRunning {
                return "Another GPU (\(question.offer.gpu)) costs \(hourly) an hour. \(each). That comes on top of what you agreed to for the one\(more.gpus - more.new == 1 ? "" : "s") already there. The new ones are deleted as soon as nothing is left for them. \(guess)"
            }
            return "Each GPU (\(question.offer.gpu)) costs \(hourly) an hour. \(each), and together they never cost more than \(RentedGPU.money(more.most)). They are deleted as soon as nothing is left for them\(keep > 0 ? ", except one, which waits \(AppModel.count(model.rented.waitMinutes, "minute")) for the next run" : ""). \(guess)"
        }
        let pace = model.rented.gpuPace.seconds, needed = Double(images) * pace, allowed = question.terms.seconds(at: question.offer.price)
        if question.isRunning {
            let left = allowed - question.used * 3600
            let tooLong = needed > left ? "\n\nIt has about \(RentedGPU.time(left)) left and this needs about \(RentedGPU.time(needed)). The app will offer to rent another one for the rest." : ""
            return "The GPU (\(question.offer.gpu)) is already rented for \(hourly) an hour. It is never used beyond \(RentedGPU.money(limit)) in all, and \(after).\(tooLong)"
        }
        let cost = RentedGPU.estimate(images: images, withFaces: model.rented.sendsFaces, withWhole: model.rented.sendsWholeImages, checksScene: model.checksScene,
                                      pace: model.rented.gpuPace.isMeasured ? pace : nil, price: question.offer.price, limit: question.enough?.spend ?? limit)
        let low = RentedGPU.money(cost.lowerBound), high = RentedGPU.money(cost.upperBound)
        let price = "The GPU (\(question.offer.gpu)) costs \(hourly) an hour. A rough guess for this run is \(low == high ? low : "\(low) to \(high)")."
        if let enough = question.enough {
            let rest = enough.seconds(at: question.offer.price) < needed + RentedGPU.startTime ? " Even then, some images are left over." : ""
            return """
                \(price) It needs about \(RentedGPU.time(needed)) and a few minutes to start, but your limits allow \(RentedGPU.time(allowed)). \
                You can rent this one for longer. Your settings stay as they are.\(rest)

                With either choice \(after), and never costs more than the amount on the button.
                """
        }
        return "\(price) It is never used beyond \(RentedGPU.money(limit)), and \(after)."
    }
}
