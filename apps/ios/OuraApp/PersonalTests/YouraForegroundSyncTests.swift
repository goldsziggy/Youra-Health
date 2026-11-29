import XCTest
@testable import OuraApp

@MainActor final class YouraForegroundSyncTests: XCTestCase {
    func testActivationSyncsImmediatelyAndRepeatedActivationDoesNotDuplicateIt() async {
        let scheduler = YouraForegroundSync(intervalNanoseconds: 30_000_000_000)
        defer { scheduler.stop() }
        let started = expectation(description: "Sync starts without waiting for the interval")
        let duplicate = expectation(description: "Repeated active notifications do not start another loop")
        duplicate.isInverted = true
        var calls = 0
        let sync: @MainActor () async -> Void = {
            calls += 1
            if calls == 1 { started.fulfill() }
            else { duplicate.fulfill() }
        }

        scheduler.setActive(true, sync: sync)
        scheduler.setActive(true, sync: sync)
        await fulfillment(of: [started], timeout: 2)
        await fulfillment(of: [duplicate], timeout: 0.08)
        XCTAssertEqual(calls, 1)
    }

    func testPeriodicSyncsWaitForThePreviousSyncToFinish() async {
        let scheduler = YouraForegroundSync(intervalNanoseconds: 10_000_000)
        defer { scheduler.stop() }
        let completed = expectation(description: "Three periodic syncs finish")
        completed.expectedFulfillmentCount = 3
        var active = 0
        var maximumActive = 0
        var calls = 0
        let sync: @MainActor () async -> Void = {
            active += 1
            maximumActive = max(maximumActive, active)
            defer { active -= 1 }
            // A request slower than the interval must not overlap the next one.
            do { try await Task.sleep(nanoseconds: 30_000_000) }
            catch { return }
            calls += 1
            completed.fulfill()
            if calls == 3 { scheduler.stop() }
        }

        scheduler.setActive(true, sync: sync)
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(maximumActive, 1)
        XCTAssertEqual(active, 0)
    }

    func testInactivePausesPeriodicWorkAndReactivationSyncsImmediately() async {
        let scheduler = YouraForegroundSync(intervalNanoseconds: 20_000_000)
        defer { scheduler.stop() }
        let initial = expectation(description: "First active sync")
        let backgroundSync = expectation(description: "No sync while inactive")
        backgroundSync.isInverted = true
        let resumed = expectation(description: "Sync resumes on activation")
        var isInactive = false
        var isResuming = false
        var initialCalls = 0
        let sync: @MainActor () async -> Void = {
            if isInactive { backgroundSync.fulfill() }
            else if isResuming {
                resumed.fulfill()
                scheduler.stop()
            } else {
                initialCalls += 1
                if initialCalls == 1 { initial.fulfill() }
            }
        }

        scheduler.setActive(false, sync: sync)
        scheduler.setActive(true, sync: sync)
        await fulfillment(of: [initial], timeout: 2)
        isInactive = true
        scheduler.setActive(false, sync: sync)
        await fulfillment(of: [backgroundSync], timeout: 0.08)

        isInactive = false
        isResuming = true
        scheduler.setActive(true, sync: sync)
        await fulfillment(of: [resumed], timeout: 2)
    }

    func testStoppingLetsInFlightSyncFinishAndSuppressesFurtherSyncs() async {
        let scheduler = YouraForegroundSync(intervalNanoseconds: 10_000_000)
        defer { scheduler.stop() }
        let started = expectation(description: "Request has started")
        let finished = expectation(description: "Existing request finishes normally")
        let restarted = expectation(description: "No more syncs after becoming inactive")
        restarted.isInverted = true
        let resumed = expectation(description: "Reopening starts a new request")
        var finishSync: CheckedContinuation<Void, Never>?
        var isResuming = false
        var calls = 0
        let sync: @MainActor () async -> Void = {
            calls += 1
            if isResuming { resumed.fulfill(); scheduler.stop(); return }
            if calls != 1 { restarted.fulfill(); return }
            started.fulfill()
            await withCheckedContinuation { finishSync = $0 }
            XCTAssertFalse(Task.isCancelled, "Backgrounding should let an existing upload finish")
            finished.fulfill()
        }

        scheduler.setActive(true, sync: sync)
        await fulfillment(of: [started], timeout: 2)
        scheduler.stop()
        finishSync?.resume()
        await fulfillment(of: [finished], timeout: 2)
        await fulfillment(of: [restarted], timeout: 0.08)
        XCTAssertEqual(calls, 1)

        isResuming = true
        scheduler.setActive(true, sync: sync)
        await fulfillment(of: [resumed], timeout: 2)
        XCTAssertEqual(calls, 2)
    }

    func testReopeningDuringAnInFlightSyncDoesNotOverlapRequests() async {
        let scheduler = YouraForegroundSync(intervalNanoseconds: 10_000_000)
        defer { scheduler.stop() }
        let started = expectation(description: "First request is in flight")
        let finished = expectation(description: "First request finishes")
        let periodic = expectation(description: "Periodic sync resumes after the existing request")
        let overlapping = expectation(description: "Existing request covers reopening")
        overlapping.isInverted = true
        var finishSync: CheckedContinuation<Void, Never>?
        var firstFinished = false
        var calls = 0
        let sync: @MainActor () async -> Void = {
            calls += 1
            if calls != 1 {
                if firstFinished { periodic.fulfill(); scheduler.stop() }
                else { overlapping.fulfill() }
                return
            }
            started.fulfill()
            await withCheckedContinuation { finishSync = $0 }
            XCTAssertFalse(Task.isCancelled)
            firstFinished = true
            finished.fulfill()
        }

        scheduler.setActive(true, sync: sync)
        await fulfillment(of: [started], timeout: 2)
        scheduler.stop()
        scheduler.setActive(true, sync: sync)
        scheduler.setActive(true, sync: sync)
        await fulfillment(of: [overlapping], timeout: 0.08)
        XCTAssertEqual(calls, 1)
        finishSync?.resume()
        await fulfillment(of: [finished, periodic], timeout: 2)
        XCTAssertEqual(calls, 2)
    }
}
