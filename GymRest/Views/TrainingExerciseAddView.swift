import SwiftUI

struct TrainingExerciseAddView: View {
    let defaultRest: Int
    let save: @MainActor (ExerciseSpec, Bool) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sets: Int
    @State private var updatePlan: Bool
    @State private var showingCatalog = false
    @State private var selected: CatalogExercise?
    @State private var customName = ""
    @State private var saving = false
    @State private var error: String?

    init(defaultSets: Int, defaultRest: Int, updatePlan: Bool,
         save: @escaping @MainActor (ExerciseSpec, Bool) async throws -> Void) {
        _sets = State(initialValue: min(100, max(1, defaultSets)))
        _updatePlan = State(initialValue: updatePlan)
        self.defaultRest = defaultRest
        self.save = save
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("动作") {
                    Button { showingCatalog = true } label: {
                        if let selected { CatalogExerciseRow(item: selected) }
                        else { Label("从动作库选择", systemImage: "figure.strengthtraining.traditional") }
                    }
                    if selected == nil {
                        TextField("或输入自定义动作名称", text: $customName)
                    } else {
                        Button("改为自定义动作") { selected = nil }
                    }
                }
                Section("本次设置") {
                    Stepper("\(sets) 组", value: $sets, in: 1...100)
                    Toggle("同时更新原计划", isOn: $updatePlan)
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("添加训练动作").navigationBarTitleDisplayMode(.inline)
            .disabled(saving)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") { submit() }.disabled(saving || (selected == nil && trimmedName.isEmpty))
                }
            }
            .interactiveDismissDisabled(saving)
            .sheet(isPresented: $showingCatalog) {
                NavigationStack {
                    ExerciseCatalogView { item, _ in
                        selected = item
                        showingCatalog = false
                    }
                    .toolbar { ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { showingCatalog = false }
                    } }
                }
            }
        }
    }

    private var trimmedName: String { customName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func submit() {
        guard !saving else { return }
        var exercise = selected?.spec() ?? ExerciseSpec(name: trimmedName, restSeconds: defaultRest)
        exercise.sets = sets
        let candidate = exercise
        let persistInPlan = updatePlan
        saving = true
        Task {
            defer { saving = false }
            do {
                try await save(candidate, persistInPlan)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
