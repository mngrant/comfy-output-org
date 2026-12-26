import SwiftUI

/// In every list, the viewer, the queue and the recipes. All of them share one filter.
struct FilterButton: View {
    @Environment(AppModel.self) private var model
    var forRecipes = false
    var isCompact = false
    @State private var isOpen = false

    var body: some View {
        let filter = model.query.filter, isActive = forRecipes ? filter.isActiveForRecipes : filter.isActive
        HStack(spacing: 6) {
            Button { isOpen.toggle() } label: {
                Label { if !isCompact { Text("Filter") } } icon: { Image(systemName: isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle") }
                    .foregroundStyle(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            }
            .fixedSize()
            .accessibilityLabel("Filter")
            .help(isActive ? "Showing only: \(filter.summary(forRecipes: forRecipes))" : "Show only some of these, by grade, decision, issues and more")
            .accessibilityValue(isActive ? filter.summary(forRecipes: forRecipes) : "Off")
            .popover(isPresented: $isOpen, arrowEdge: .bottom) { FilterPanel(forRecipes: forRecipes) }
            if isActive {
                Button("Clear Filter", systemImage: "xmark.circle.fill") { model.query.filter = ImageFilter() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Clear the filter: \(filter.summary(forRecipes: forRecipes))")
            }
        }
        .onChange(of: isOpen) { if isOpen { model.log.count("filter.\(forRecipes ? "recipes" : model.viewer == .closed ? model.query.scope.logName : model.viewer.logName)") } }
    }
}

struct FilterPanel: View {
    @Environment(AppModel.self) private var model
    var forRecipes = false

    var body: some View {
        @Bindable var model = model
        let filter = model.query.filter
        VStack(alignment: .leading, spacing: 14) {
            group("Grade") {
                HStack(spacing: 6) {
                    ForEach(ImageFilter.letters, id: \.self) { chip($0, \.letters, $0) }
                    chip("None", \.letters, "")
                }
            }
            if !forRecipes {
                group("Decision") {
                    HStack(spacing: 6) { ForEach([Decision.keep, .reject, .none], id: \.self) { chip($0.label, \.decisions, $0) } }
                }
                group("Rating") {
                    Picker("Rating", selection: $model.query.filter.leastRating) {
                        Text("Any").tag(0)
                        ForEach(1...4, id: \.self) { Text("\($0)+").tag($0) }
                        Text("5").tag(5)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            if !model.arrangement.issueKinds.isEmpty {
                group("Issues with") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
                        ForEach(model.arrangement.issueKinds, id: \.self) { chip(Issue.kindLabel($0), \.issues, $0) }
                    }
                }
            }
            if !forRecipes {
                group("Likeness") {
                    HStack(spacing: 6) {
                        chip("Passed", \.likeness, .pass)
                        chip("Needs a look", \.likeness, .review)
                        chip("Failed", \.likeness, .fail)
                        chip("Not graded", \.likeness, .notGraded)
                    }
                }
                if model.arrangement.families.count > 1 {
                    group("Model family") {
                        Menu(filter.families.isEmpty ? "Every family" : AppModel.count(filter.families.count, "family", plural: "families")) {
                            ForEach(model.arrangement.families, id: \.self) { family in
                                Toggle(family.isEmpty ? "Unknown" : family, isOn: binding(\.families, family))
                            }
                        }
                        .fixedSize()
                    }
                }
                group("Where") {
                    HStack(spacing: 6) {
                        chip("On this Mac", \.places, .present)
                        chip("In iCloud only", \.places, .cloudOnly)
                    }
                }
                Toggle("Only provisional grades", isOn: $model.query.filter.onlyProvisional)
                    .help("Grades that still miss a check, because this Mac was kept free")
            }
            Divider()
            HStack {
                Text(forRecipes ? AppModel.count(model.recipes.shown(search: model.query.search, filter: filter).count, "recipe") : AppModel.count(model.arrangement.count, "image"))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button("Clear") { model.query.filter = ImageFilter() }.disabled(!filter.isActive)
            }
        }
        .controlSize(.small)
        .padding(16)
        .frame(width: 380)
    }

    private func group(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).foregroundStyle(.secondary)
            content()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private func binding<Value: Hashable>(_ path: WritableKeyPath<ImageFilter, Set<Value>>, _ value: Value) -> Binding<Bool> {
        Binding(get: { model.query.filter[keyPath: path].contains(value) },
                set: { if $0 { model.query.filter[keyPath: path].insert(value) } else { model.query.filter[keyPath: path].remove(value) } })
    }

    private func chip<Value: Hashable>(_ title: String, _ path: WritableKeyPath<ImageFilter, Set<Value>>, _ value: Value) -> some View {
        Toggle(title, isOn: binding(path, value)).toggleStyle(.button).fixedSize()
    }
}
