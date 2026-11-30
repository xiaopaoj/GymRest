import SwiftUI

struct TrainingExerciseEditView: View {
    let exercise: ExerciseSpec
    let apply: @MainActor (ExerciseAlternative, Bool, Bool) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var replaceMain = true
    @State private var updatePlan = false
    @State private var selected: CatalogExercise?
    @State private var showingCatalog = false
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section(exercise.name) {
                    Picker("操作", selection: $replaceMain) {
                        Text("替换主动作").tag(true)
                        Text("添加替代动作").tag(false)
                    }
                    Toggle("同时更新原计划", isOn: $updatePlan)
                    Text(replaceMain ? "从下一组起使用新动作，已完成组保留原动作与记录。" : "添加后可从训练页的替代动作列表切换。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Button { showingCatalog = true } label: {
                        if let selected { CatalogExerciseRow(item: selected) }
                        else { Label("从动作库选择", systemImage: "figure.strengthtraining.traditional") }
                    }
                    if let error { Text(error).foregroundStyle(.red) }
                    Button("保存修改") { save() }.disabled(selected == nil || saving)
                }
            }
            .navigationTitle("编辑当前动作").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() }.disabled(saving) } }
            .interactiveDismissDisabled(saving)
            .sheet(isPresented: $showingCatalog) {
                NavigationStack {
                    ExerciseCatalogView { item, _ in
                        selected = item
                        showingCatalog = false
                    }
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { showingCatalog = false } } }
                }
                .presentationDragIndicator(.visible)
            }
        }
    }

    private func save() {
        guard let selected, !saving else { return }
        let selection = ExerciseAlternative(name: selected.name, restSeconds: selected.restSeconds,
                                            catalogID: selected.id, prescription: selected.prescription)
        let replace = replaceMain
        let persistInPlan = updatePlan
        saving = true
        Task {
            let message = await apply(selection, replace, persistInPlan)
            saving = false
            if let message { error = message } else { dismiss() }
        }
    }
}
