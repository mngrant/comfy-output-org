import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: Binding(get: { model.query.scope }, set: { select($0) })) {
            Section("Review") {
                ForEach([SmartList.all, .recentlyAnalyzed, .notReviewed, .versions, .keep, .reject]) { row($0) }
            }
            Section("Analysis") {
                Label("Queue", systemImage: "list.bullet")
                    .badge(model.queueIsOpen ? model.queue.count : model.stillWaiting.count)
                    .help("What is being analyzed, what comes next and what was just graded")
                    .tag(Scope.queue)
            }
            Section("Grades") {
                ForEach([SmartList.passed, .needsLook, .failed, .likenessFailed, .likenessNotGraded, .notAnalyzed]) { row($0) }
                Label("Accuracy", systemImage: "chart.bar")
                    .help("Where the grades agree with what you kept and rejected, and which checks are too strict")
                    .tag(Scope.accuracy)
            }
            Section("Try Again") {
                Label("Recipes", systemImage: "bookmark")
                    .badge(model.recipes.all.count { $0.state == .toTry })
                    .help("Workflows, prompts and settings you saved to try again. They stay when the images are deleted.")
                    .tag(Scope.recipes)
            }
            Section("Files") {
                ForEach([SmartList.cloudOnly, .missing]) { row($0) }
            }
            Section("Folders") {
                ForEach(model.roots) { root in
                    Label(root.name, systemImage: ICloud.contains(root.path) ? "icloud" : "folder")
                        .badge(model.arrangement.rootCounts[root.id] ?? 0)
                        .help(root.path)
                        .tag(Scope.root(root.id))
                        .contextMenu {
                            Button("Refresh This Folder") { Task { await model.index([root.path]) } }
                                .disabled(model.job != nil)
                            Button("Show in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: root.path)) }
                            Button("Copy Path") { model.copy(root.path) }
                            Divider()
                            Button("Remove Folder from Library…") { model.rootToRemove = root }
                                .disabled(model.job != nil)
                        }
                }
                Button("Add Image Folder…") { model.roots.isEmpty ? model.chooseSetupFolders() : model.addFolder() }
                    .buttonStyle(.link)
                    .disabled(model.job != nil)
            }
            Section("Source Photos") {
                ForEach(model.sourceDirs, id: \.self) { path in
                    Label((path as NSString).lastPathComponent, systemImage: ICloud.contains(path + "/") ? "icloud" : "person.crop.rectangle")
                        .help(path)
                        .contextMenu {
                            Button("Show in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                            Button("Stop Using This Folder") { Task { await model.removeSourceDir(path) } }
                                .disabled(model.job != nil)
                        }
                }
                Button("Add Source Photos…") { model.chooseSourceFolders() }
                    .buttonStyle(.link)
                    .disabled(model.job != nil)
            }
        }
        .listStyle(.sidebar)
    }

    private func row(_ list: SmartList) -> some View {
        Label(list.label, systemImage: list.symbol)
            .badge(model.arrangement.smartCounts[list] ?? 0)
            .tag(Scope.smart(list))
    }

    private func select(_ scope: Scope?) {
        guard let scope else { return }
        model.closeViewer()
        model.show(scope)
    }
}
