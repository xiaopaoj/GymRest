import XCTest
import SwiftData
@testable import GymRest

@MainActor
final class TrainingTests: XCTestCase {
    final class Clock {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(_ seconds: Double = 1) { date = date.addingTimeInterval(seconds) }
    }
    struct Fixture {
        let store: TrainingStore
        let controller: TrainingController
        let timer: MockTimerService
        let clock: Clock
        let plan: TrainingPlan
    }
    private func fixture(_ exercises: [ExerciseSpec]) throws -> Fixture {
        let container = try ModelContainer(for: TrainingProgram.self, TrainingPlan.self, LibraryPreferences.self, ActiveTraining.self, TrainingRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let store = try TrainingStore(container: container)
        let timer = MockTimerService()
        let clock = Clock()
        let controller = try TrainingController(store: store, alarm: timer, notification: timer, now: { clock.date })
        let plan = try TrainingPlan(name: "测试", position: 10, exercises: exercises)
        return Fixture(store: store, controller: controller, timer: timer, clock: clock, plan: plan)
    }
    func testFreshLibraryStaysEmptyAcrossReopen() throws {
        let f = try fixture([])
        let context = f.store.context
        XCTAssertTrue(try context.fetch(FetchDescriptor<TrainingPlan>()).isEmpty)
        for plan in try context.fetch(FetchDescriptor<TrainingPlan>()) { context.delete(plan) }
        try context.save()
        _ = try TrainingStore(container: context.container)
        XCTAssertTrue(try context.fetch(FetchDescriptor<TrainingPlan>()).isEmpty)
    }
    func testEmptyTrainingRestoresAndEndsWithoutAnEmptyRecord() async throws {
        let f = try fixture([])
        await f.controller.start(plan: f.plan)
        XCTAssertNil(f.controller.error)
        let empty = try XCTUnwrap(f.store.load())
        XCTAssertEqual(empty.phase, .idle)
        XCTAssertTrue(empty.exercises.isEmpty)
        let restored = try TrainingController(store: f.store, alarm: f.timer, notification: f.timer)
        XCTAssertEqual(restored.session, empty)
        await restored.handleQuickAction(.completeSet, interactionID: try XCTUnwrap(empty.interactionID).uuidString)
        XCTAssertEqual(restored.session?.completedSets, 0)
        await restored.end()
        XCTAssertNil(try f.store.load())
        XCTAssertTrue(try f.store.context.fetch(FetchDescriptor<TrainingRecord>()).isEmpty)
    }

    func testBlankTrainingCanKeepAddingAfterLastSetAndChoosePlanScope() async throws {
        let f = try fixture([])
        f.store.context.insert(f.plan)
        try f.store.context.save()
        await f.controller.start(plan: f.plan)
        let first = ExerciseSpec(name: "卧推", sets: 1)
        let second = ExerciseSpec(name: "飞鸟", sets: 2)
        let sessionID = f.controller.session?.sessionID
        try await f.controller.addExercise(first, updatePlan: false, sessionID: sessionID)
        XCTAssertTrue(try f.plan.exercises().isEmpty)
        await f.controller.completeSet()
        XCTAssertEqual(try f.store.load()?.phase, .idle)
        XCTAssertEqual(f.controller.session?.performances?.first?.first?.exerciseName, first.name)
        do {
            try await f.controller.addExercise(second, updatePlan: true, sessionID: UUID())
            XCTFail("Expected stale session to reject append")
        } catch {
            XCTAssertTrue(try f.plan.exercises().isEmpty)
        }
        try await f.controller.addExercise(second, updatePlan: true, sessionID: sessionID)
        let active = try XCTUnwrap(f.store.load())
        XCTAssertEqual(active.current.name, second.name)
        XCTAssertEqual(active.current.sets, 2)
        XCTAssertEqual(active.completed, [1, 0])
        XCTAssertEqual(try f.plan.exercises().map(\.id), [second.id])
        f.clock.advance()
        await f.controller.completeSet()
        await f.controller.skipRest()
        f.clock.advance()
        await f.controller.completeSet()
        XCTAssertEqual(try f.store.load()?.phase, .idle)
        await f.controller.end()
        let records = try f.store.context.fetch(FetchDescriptor<TrainingRecord>())
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.finished, true)
        XCTAssertEqual(try records.first?.completed(), [1, 2])
    }

    func testAddingDuringRestKeepsReminderAndCurrentProgress() async throws {
        let f = try fixture([ExerciseSpec(name: "卧推", sets: 2)])
        await f.controller.start(plan: f.plan)
        await f.controller.completeSet()
        let before = try XCTUnwrap(f.controller.session)
        try await f.controller.addExercise(ExerciseSpec(name: "飞鸟", sets: 3), updatePlan: false,
                                           sessionID: before.sessionID)
        let after = try XCTUnwrap(f.store.load())
        XCTAssertEqual(after.phase, .resting)
        XCTAssertEqual(after.timerID, before.timerID)
        XCTAssertEqual(after.index, 0)
        XCTAssertEqual(after.completed, [1, 0])
        XCTAssertEqual(after.nextName, "飞鸟")
        XCTAssertEqual(f.timer.starts, 1)
    }

    func testIndependentRestAndNoAutomaticSets() async throws {
        let f = try fixture([ExerciseSpec(name: "卧推", sets: 2, restSeconds: 45), ExerciseSpec(name: "飞鸟", sets: 2, restSeconds: 120)])
        await f.controller.start(plan: f.plan)
        await f.controller.completeSet()
        XCTAssertEqual(f.controller.session?.originalRest, 45)
        f.clock.advance(46)
        await f.controller.reconcile()
        XCTAssertEqual(f.controller.session?.phase, .training)
        XCTAssertEqual(f.controller.session?.completedSets, 1) // Expiry does not complete a set.
        await f.controller.completeSet()
        XCTAssertEqual(f.controller.session?.index, 1) // Last set skips rest by default.
        XCTAssertEqual(f.controller.session?.phase, .training)
        f.clock.advance()
        await f.controller.completeSet()
        XCTAssertEqual(f.controller.session?.originalRest, 120)
    }
    func testDuplicateTapAndCompletionClearsPersistentState() async throws {
        let f = try fixture([ExerciseSpec(name: "卧推", sets: 2, restSeconds: 30)])
        await f.controller.start(plan: f.plan)
        await f.controller.completeSet()
        await f.controller.completeSet()
        XCTAssertEqual(f.controller.session?.completedSets, 1)
        XCTAssertEqual(f.timer.starts, 1)
        await f.controller.skipRest()
        f.clock.advance()
        await f.controller.completeSet()
        XCTAssertEqual(f.controller.session?.phase, .completed)
        XCTAssertNil(try f.store.load())
        XCTAssertTrue(f.timer.ids.isEmpty)
    }
    func testPauseAdjustResumeAndPresetIsUnchanged() async throws {
        let f = try fixture([ExerciseSpec(name: "卧推", sets: 3, restSeconds: 60)])
        await f.controller.start(plan: f.plan)
        await f.controller.completeSet()
        f.clock.advance(10)
        await f.controller.pause()
        XCTAssertTrue(f.timer.ids.isEmpty)
        XCTAssertEqual(f.controller.session?.remaining, 50)
        f.clock.advance(300)
        await f.controller.adjust(by: 15)
        await f.controller.resume()
        XCTAssertEqual(f.controller.session?.remaining, 65)
        XCTAssertEqual(f.controller.session?.current.restSeconds, 60)
        XCTAssertEqual(f.timer.ids.count, 1)
        await f.controller.adjust(by: -1000)
        XCTAssertEqual(f.controller.session?.phase, .training)
        XCTAssertEqual(f.controller.session?.completedSets, 1)
        XCTAssertTrue(f.timer.ids.isEmpty)
    }
    func testLastSetOptInRest() async throws {
        let f = try fixture([ExerciseSpec(name: "卧推", sets: 1, restSeconds: 30, restAfterLastSet: true)])
        await f.controller.start(plan: f.plan)
        await f.controller.completeSet()
        XCTAssertEqual(f.controller.session?.phase, .resting)
        await f.controller.skipRest()
        XCTAssertEqual(f.controller.session?.phase, .completed)
        XCTAssertNil(try f.store.load())
    }
    func testFailedRegistrationRetainsCompletedSetForRetry() async throws {
        let f = try fixture([ExerciseSpec(name: "卧推", sets: 2, restSeconds: 30)])
        await f.controller.start(plan: f.plan)
        f.timer.failStart = true
        await f.controller.completeSet()
        XCTAssertEqual(f.controller.session?.completedSets, 1)
        XCTAssertEqual(f.controller.session?.reminderRegistered, false)
        XCTAssertNotNil(f.controller.error)
        f.timer.failStart = false
        await f.controller.restartRest()
        XCTAssertEqual(f.controller.session?.reminderRegistered, true)
        XCTAssertEqual(f.controller.session?.completedSets, 1)
    }
    func testCancellationFailureBlocksNavigationAndNewReminder() async throws {
        let f = try fixture([ExerciseSpec(name: "卧推", sets: 2), ExerciseSpec(name: "飞鸟")])
        await f.controller.start(plan: f.plan)
        await f.controller.completeSet()
        let before = f.controller.session
        f.timer.failCancel = true
        await f.controller.moveToExercise(try XCTUnwrap(before?.exercises[1].id), interactionID: f.controller.session?.interactionID)
        XCTAssertEqual(f.controller.session, before)
        await f.controller.adjust(by: 15)
        XCTAssertEqual(f.timer.starts, 1)
        XCTAssertNotNil(f.controller.error)
    }
    func testJumpToLastAndReturnToUnfinishedWithoutLosingSets() async throws {
        let f = try fixture([ExerciseSpec(name: "卧推", sets: 2), ExerciseSpec(name: "飞鸟", sets: 1)])
        await f.controller.start(plan: f.plan)
        await f.controller.completeSet()
        let before = try XCTUnwrap(f.controller.session)
        await f.controller.moveToExercise(before.exercises[1].id, interactionID: before.interactionID)
        let switched = try XCTUnwrap(f.store.load())
        XCTAssertEqual(switched.index, 1)
        XCTAssertEqual(switched.completed, [1, 0])
        XCTAssertTrue(f.timer.ids.isEmpty)
        XCTAssertNil(switched.restDuration(afterSet: 1))
        f.clock.advance()
        await f.controller.completeSet()
        XCTAssertEqual(f.controller.session?.index, 0)
        XCTAssertEqual(f.controller.session?.completed, [1, 1])
        f.clock.advance()
        await f.controller.completeSet()
        XCTAssertEqual(f.controller.session?.phase, .completed)
    }

    func testEditingTrainingExercisePersistsOnlyChosenScopeAndKeepsHistory() async throws {
        let f = try fixture([ExerciseSpec(name: "卧推", sets: 2)])
        f.store.context.insert(f.plan)
        try f.store.context.save()
        await f.controller.start(plan: f.plan)
        await f.controller.completeSet()
        await f.controller.skipRest()
        let selection = ExerciseAlternative(name: "飞鸟", restSeconds: 45)
        await f.controller.editCurrentExercise(selection, replaceMain: false, updatePlan: false,
                                               interactionID: f.controller.session?.interactionID)
        XCTAssertEqual(f.controller.session?.originalExercises?.first?.alternatives.first?.name, "飞鸟")
        XCTAssertTrue(try f.plan.exercises()[0].alternatives.isEmpty)
        await f.controller.editCurrentExercise(selection, replaceMain: true, updatePlan: true,
                                               interactionID: f.controller.session?.interactionID)
        let active = try XCTUnwrap(f.store.load())
        XCTAssertEqual(active.current.name, "飞鸟")
        XCTAssertEqual(active.completed, [1])
        XCTAssertEqual(active.performances?.first?.first?.exerciseName, "卧推")
        let saved = try f.store.planForTraining(id: f.plan.id)
        XCTAssertEqual(try saved?.exercises().first?.name, "飞鸟")
    }

    func testRestoreUsesSystemDeadlineAndNeverRegistersAgain() async throws {
        let f = try fixture([ExerciseSpec(name: "卧推", sets: 2)])
        await f.controller.start(plan: f.plan)
        await f.controller.completeSet()
        let restored = try TrainingController(store: f.store, alarm: f.timer, notification: f.timer, now: { f.clock.date })
        let calibrated = f.clock.date.addingTimeInterval(200)
        f.timer.inspection = .running(end: calibrated)
        await restored.reconcile()
        XCTAssertEqual(restored.session?.restEnd, calibrated)
        XCTAssertEqual(f.timer.starts, 1)
        XCTAssertEqual(restored.session?.completedSets, 1)
    }
    func testMissingEarlyReminderDoesNotPretendRestIsComplete() async throws {
        let f = try fixture([ExerciseSpec(name: "卧推", sets: 2)])
        await f.controller.start(plan: f.plan)
        await f.controller.completeSet()
        f.timer.ids.removeAll()
        await f.controller.reconcile()
        XCTAssertEqual(f.controller.session?.phase, .resting)
        XCTAssertNotNil(f.controller.error)
    }
    func testPlanEditsDoNotChangeRunningSnapshot() async throws {
        let f = try fixture([ExerciseSpec(name: "卧推", sets: 2, restSeconds: 30)])
        await f.controller.start(plan: f.plan)
        try f.plan.setExercises([ExerciseSpec(name: "已修改", sets: 8, restSeconds: 300)])
        await f.controller.completeSet()
        XCTAssertEqual(f.controller.session?.current.name, "卧推")
        XCTAssertEqual(f.controller.session?.originalRest, 30)
    }
}
