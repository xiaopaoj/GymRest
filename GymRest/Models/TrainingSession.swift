import Foundation

enum TrainingPhase: String, Codable, Sendable { case idle, training, resting, paused, completed }

struct TrainingSession: Codable, Equatable, Sendable {
    var sessionID: UUID? = UUID()
    // Rotates on each durable state change; old Live Activity buttons cannot be replayed.
    var interactionID: UUID? = UUID()
    var startedAt: Date? = Date()
    let planID: UUID
    let planName: String
    var exercises: [ExerciseSpec]
    var originalExercises: [ExerciseSpec]?
    var performedNames: [[String]]?
    var performances: [[SetPerformance]]?
    var setValueOrigins: [String]?
    var setDrafts: [SetValues]?
    // Progress within a set is durable, but never contributes fractional completed sets.
    var completedSides: Int?
    var effortTimer: EffortTimer?
    let fallback: Bool
    var index = 0
    var completed: [Int]
    var phase: TrainingPhase = .training
    var allowsOpenEndedTraining: Bool?
    var timerID: UUID?
    var restEnd: Date?
    var remaining: TimeInterval = 0
    var originalRest = 0
    // A failed registration must never masquerade as an active system reminder.
    var reminderRegistered = false

    init(planID: UUID, planName: String, exercises: [ExerciseSpec], fallback: Bool) throws {
        for exercise in exercises { try exercise.validate() }
        let exercises = ExerciseNames.standardize(exercises)
        self.planID = planID; self.planName = planName; self.exercises = exercises; self.fallback = fallback
        completed = Array(repeating: 0, count: exercises.count)
        originalExercises = exercises
        performedNames = Array(repeating: [], count: exercises.count)
        if exercises.isEmpty {
            allowsOpenEndedTraining = true
            phase = .idle
        }
    }
    func validate() throws {
        guard (exercises.isEmpty ? index == 0 && phase == .idle : exercises.indices.contains(index)),
              completed.count == exercises.count,
              zip(completed, exercises).allSatisfy({ $0.0 >= 0 && $0.0 <= $0.1.sets }),
              remaining.isFinite, remaining >= 0, remaining <= 86400,
              phase == .training || phase == .resting || phase == .paused || phase == .idle,
              phase != .resting || (timerID != nil && restEnd != nil) else { throw TrainingError.invalidSession }
        guard !planName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, planName.count <= 100 else { throw TrainingError.invalidSession }
        if phase == .idle {
            guard allowsOpenEndedTraining == true, completedSets == totalSets, timerID == nil, restEnd == nil,
                  remaining == 0, !reminderRegistered, effortTimer == nil, sideProgress == 0 else {
                throw TrainingError.invalidSession
            }
        } else if phase == .training {
            guard completed[index] < current.sets, timerID == nil, restEnd == nil, !reminderRegistered else { throw TrainingError.invalidSession }
        } else {
            guard completed[index] > 0, (1...86400).contains(originalRest) else { throw TrainingError.invalidSession }
        }
        for exercise in exercises { try exercise.validate() }
        if let originalExercises {
            guard originalExercises.count == exercises.count,
                  zip(originalExercises, exercises).allSatisfy({ $0.0.id == $0.1.id && $0.0.sets == $0.1.sets && $0.0.restAfterLastSet == $0.1.restAfterLastSet && $0.0.transitionRestSeconds == $0.1.transitionRestSeconds }) else { throw TrainingError.invalidSession }
            for exercise in originalExercises { try exercise.validate() }
        }
        if let setDrafts {
            guard setDrafts.count == exercises.count else { throw TrainingError.invalidSession }
            for values in setDrafts { try values.validate() }
        }
        if phase != .idle { try validateEffort() }
        if let performances {
            guard performances.count == exercises.count, zip(performances, completed).allSatisfy({ $0.0.count == $0.1 }) else { throw TrainingError.invalidSession }
            for values in performances { for set in values { try set.validate() } }
        }
        if let performedNames {
            guard performedNames.count == exercises.count,
                  zip(performedNames, completed).allSatisfy({ $0.0.count == $0.1 }) else { throw TrainingError.invalidSession }
        }
    }
    var current: ExerciseSpec { exercises[index] }
    var currentExerciseName: String? { exercises.indices.contains(index) ? exercises[index].name : nil }
    var currentSetValues: SetValues { ExerciseTiming.resolve(setDrafts?[index] ?? current.prescription ?? SetValues()) }
    mutating func preparePerformanceStorage() {
        if setDrafts == nil { setDrafts = exercises.map { $0.prescription ?? SetValues() } }
        if performances == nil {
            performances = exercises.enumerated().map { i, exercise in
                (0..<completed[i]).map { set in
                    let name = performedNames?[i][set] ?? exercise.name
                    return SetPerformance(exerciseName: name, catalogID: nil, values: nil, profileKey: nil, completedAt: nil)
                }
            }
        }
    }
    var isTransitionRest: Bool {
        (phase == .resting || phase == .paused) && completed[index] == current.sets && nextExerciseIndex != nil
    }
    func restDuration(afterSet set: Int) -> Int? {
        if set < current.sets { return current.rest(afterSet: set) }
        if nextExerciseIndex != nil, let seconds = current.transitionRestSeconds {
            return seconds > 0 ? seconds : nil
        }
        return current.restAfterLastSet ? current.rest(afterSet: set) : nil
    }
    var restContext: RestContext {
        let next: String
        if completed[index] < current.sets { next = "下一组：第 \(completed[index] + 1) / \(current.sets) 组" }
        else if let nextExerciseIndex { next = "下一动作：" + exercises[nextExerciseIndex].name }
        else { next = "本次训练即将完成" }
        return RestContext(planName: planName, exerciseName: current.name, completedSet: completed[index], totalSets: current.sets, nextStep: next,
                           kind: isTransitionRest ? "transition" : "set")
    }
    var totalSets: Int { exercises.reduce(0) { $0 + $1.sets } }
    var completedSets: Int { completed.reduce(0, +) }
    var nextExerciseIndex: Int? {
        exercises.indices.dropFirst(index + 1).first { completed[$0] < exercises[$0].sets }
            ?? exercises.indices.prefix(index).first { completed[$0] < exercises[$0].sets }
    }
    var nextName: String { nextExerciseIndex.map { exercises[$0].name } ?? "无其他待做动作" }
    func secondsLeft(at now: Date) -> TimeInterval {
        if phase == .paused { return max(0, remaining) }
        return max(0, restEnd?.timeIntervalSince(now) ?? 0)
    }
    mutating func appendExercise(_ exercise: ExerciseSpec, draft: SetValues) {
        preparePerformanceStorage()
        exercises.append(exercise)
        originalExercises?.append(exercise)
        completed.append(0)
        performedNames?.append([])
        performances?.append([])
        setDrafts?.append(draft)
        setValueOrigins?.append("新动作的预设或匹配历史")
        if phase == .idle {
            index = exercises.count - 1
            phase = .training
        }
    }
    mutating func clearTimersForMove() {
        timerID = nil; restEnd = nil; remaining = 0; reminderRegistered = false
        completedSides = nil; effortTimer = nil; originalRest = 0
    }
    mutating func advanceAfterSet() {
        clearTimersForMove()
        if completed[index] >= current.sets {
            if let nextExerciseIndex { index = nextExerciseIndex; phase = .training }
            else { phase = allowsOpenEndedTraining == true ? .idle : .completed }
        } else { phase = .training }
    }
}

struct EffortTimer: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable { case running, paused, ready }
    var status: Status
    var id: UUID?
    var end: Date?
    var remaining: TimeInterval
    var registered = false
    func secondsLeft(at now: Date) -> TimeInterval {
        status == .running ? max(0, end?.timeIntervalSince(now) ?? remaining) : max(0, remaining)
    }
}

extension TrainingSession {
    var sideProgress: Int { completedSides ?? 0 }
    var partTitle: String { currentSetValues.sideCount == 2 ? "第 \(sideProgress + 1) 侧（共2侧）" : "本组" }
    var completionTitle: String {
        currentSetValues.sideCount == 2 ? (sideProgress == 0 ? "完成第1侧 · 换侧" : "完成第2侧 · 计为一组") : "完成本组"
    }
    var effortContext: RestContext {
        RestContext(planName: planName, exerciseName: current.name, completedSet: completed[index], totalSets: current.sets,
                    nextStep: current.name + " · " + partTitle + " · 到时后请确认完成；不会自动计组。", kind: "effort")
    }
    func validateEffort() throws {
        try currentSetValues.validate()
        guard (0..<currentSetValues.sideCount).contains(sideProgress),
              phase == .training || (sideProgress == 0 && effortTimer == nil) else { throw TrainingError.invalidSession }
        if let timer = effortTimer {
            guard phase == .training, currentSetValues.durationSeconds != nil,
                  timer.remaining.isFinite, (0...86400).contains(timer.remaining),
                  timer.end.map({ $0.timeIntervalSince1970.isFinite }) ?? true else { throw TrainingError.invalidSession }
            switch timer.status {
            case .running: guard timer.id != nil, timer.end != nil else { throw TrainingError.invalidSession }
            case .paused: guard timer.end == nil, !timer.registered else { throw TrainingError.invalidSession }
            case .ready: guard timer.end == nil, timer.remaining == 0, (timer.id != nil) == timer.registered else { throw TrainingError.invalidSession }
            }
        }
    }
}
