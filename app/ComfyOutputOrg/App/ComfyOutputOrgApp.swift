import SwiftUI

@main
struct ComfyOutputOrgApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: AppModel

    /// Unit tests run inside this app. They must never open the real library.
    nonisolated static let isTesting = NSClassFromString("XCTestCase") != nil
        || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    init() {
        let model = AppModel()
        _model = State(initialValue: model)
        AppDelegate.model = model
    }

    var body: some Scene {
        Window("Comfy Output Org", id: "main") {
            if Self.isTesting {
                Text("Running tests").frame(width: 300, height: 100)
            } else {
                RootView()
                    .environment(model)
                    .background(WindowReopener())
                    .task { if model.phase != .ready { await model.start() } }  // the window can close and open again
            }
        }
        .defaultSize(width: 1360, height: 860)
        .defaultLaunchBehavior(Self.isTesting ? .suppressed : .automatic)
        .commands { AppCommands(model: model) }

        Settings {
            if !Self.isTesting { SettingsView().environment(model) }
        }
    }
}

/// Lets the app delegate bring the main window back.
private struct WindowReopener: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear.onAppear { AppDelegate.reopen = { openWindow(id: "main") } }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var model: AppModel?
    static var reopen: () -> Void = {}

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Tests stay out of the way: no Dock icon, and the focus stays where it is.
        if ComfyOutputOrgApp.isTesting { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !ComfyOutputOrgApp.isTesting }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = Self.model, !ComfyOutputOrgApp.isTesting else { return .terminateNow }
        var deletesPod = false
        if let warning = model.quitWarning {
            let answer = ask(warning)
            guard answer != .alertFirstButtonReturn else {
                // Closing the last window also asks to quit, so the window may already be gone.
                Self.reopen()
                return .terminateCancel
            }
            deletesPod = answer == .alertThirdButtonReturn
        }
        Task {
            await model.prepareToQuit(deletingPod: deletesPod)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func ask(_ warning: AppModel.QuitWarning) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = warning.title
        alert.informativeText = warning.text
        alert.addButton(withTitle: "Keep Working")
        alert.addButton(withTitle: warning.leavesPodOn ? "Quit and Leave GPU On" : "Quit").hasDestructiveAction = !warning.leavesPodOn
        if warning.leavesPodOn { alert.addButton(withTitle: "Quit and Delete GPU").hasDestructiveAction = true }
        NSApp.activate()
        return alert.runModal()
    }
}

struct AppCommands: Commands {
    let model: AppModel

    private var targets: [Int64] { model.reviewTargets }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Add Image Folder…") { model.roots.isEmpty ? model.chooseSetupFolders() : model.addFolder() }
                .keyboardShortcut("o")
                .disabled(isBusy)
            Button("Add Source Photos Folder…") { model.chooseSourceFolders() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(isBusy)
            Button("Refresh Folders") { model.refreshIndex() }
                .keyboardShortcut("r")
                .disabled(isBusy || model.roots.isEmpty)
            Divider()
            Button("Undo Last File Move…") { model.isConfirmingFileUndo = true }
                .disabled(isBusy || model.latestBatch == nil)
        }
        CommandGroup(replacing: .undoRedo) {
            Button(model.undoTitle ?? "Undo") { Self.forward("undo:") ? () : model.undoReview() }
                .keyboardShortcut("z")
            Button(model.redoTitle ?? "Redo") { Self.forward("redo:") ? () : model.redoReview() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
        }
        CommandGroup(after: .sidebar) {
            Button(model.showInspector ? "Hide Inspector" : "Show Inspector") { model.showInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
            Button("Watch Analysis Live") { model.openLive() }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(model.live == nil || model.viewer == .live)
            Button("Show Queue") { model.closeViewer(); model.show(.queue) }
                .keyboardShortcut("j", modifiers: [.command, .option])
            Button("Collapse All Groups") { model.setAllCollapsed(true) }
            Button("Expand All Groups") { model.setAllCollapsed(false) }
            Divider()
        }
        CommandMenu("Images") {
            Button("Select All Images") { model.selectAll() }
            Button("Compare Selected Images") { model.openCompare() }
                .disabled(!model.canCompare)
            Divider()
            // D, X and Z work without a modifier too. They aren't menu shortcuts, because those would fire while typing.
            Button("Keep (D)") { model.decide(.keep) }.disabled(targets.isEmpty)
            Button("Reject (X)") { model.decide(.reject) }.disabled(targets.isEmpty)
            Button("Clear Decision (Z)") { model.decide(.none) }.disabled(targets.isEmpty)
            Button("Keep Largest Version, Reject the Others") { model.requestKeepLargest(model.versionSets(of: targets)) }
                .keyboardShortcut("k")
                .disabled(model.versionSets(of: targets).isEmpty)
            Button("Set Subject…") { model.sheet = .subject(targets) }.disabled(targets.isEmpty)
            Divider()
            RecipeCommands(model: model, ids: targets, showsKeys: true)
            PromptCommand(model: model, ids: targets, showsKey: true)
            Divider()
            Button(model.queueIsOpen ? "Add Selected Images to Analysis Queue" : "Analyze Selected Images") { model.analyze(targets) }
                .keyboardShortcut("l")
                .disabled(model.queueIsOpen ? model.queueable(targets).isEmpty : isBusy || targets.isEmpty)
            Button("Analyze Everything New") { model.analyzeNew() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(isBusy || model.items.isEmpty)
            Button("Analyze Selected Images Again") { model.analyze(targets, again: true) }
                .disabled(isBusy || targets.isEmpty)
            Divider()
            Button("Analyze Selected Images from iCloud") { model.requestCloudAnalysis(targets) }
                .disabled(isBusy || model.cloudToAnalyze(targets).isEmpty)
            Button("Download Selected Images from iCloud") { model.requestDownload(targets) }
                .disabled(isBusy || model.cloudOnly(targets).isEmpty)
            Divider()
            Button("Write Sidecar Files for Selection") { model.writeSidecars(targets) }
                .disabled(isBusy || targets.isEmpty)
            Button("Write Sidecar Files for All Images") { model.writeSidecars(nil) }
                .disabled(isBusy || model.items.isEmpty)
        }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { model.sheet = .shortcuts }
                .keyboardShortcut("/")
        }
    }

    private var isBusy: Bool { model.job != nil || model.phase != .ready }

    /// While someone types, Undo belongs to the text field.
    private static func forward(_ action: String) -> Bool {
        guard NSApp.keyWindow?.firstResponder is NSText else { return false }
        return NSApp.sendAction(Selector(action), to: nil, from: nil)
    }
}
