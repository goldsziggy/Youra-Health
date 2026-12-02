import XCTest
@testable import OuraApp

@MainActor final class YouraRingLifecycleTests: XCTestCase {
    func testIdleLinkIsDifferentFromSetupInterruptedSyncAndConnectionFailure() {
        let lastSync = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(RingSync.summary(state: .disconnected, busy: false, interrupted: false,
                                        lastSync: nil, issue: nil, paired: false), "Set up ring")
        XCTAssertEqual(RingSync.summary(state: .disconnected, busy: false, interrupted: false,
                                        lastSync: nil, issue: nil, paired: true), "Ready to sync")
        XCTAssertEqual(RingSync.summary(state: .disconnected, busy: false, interrupted: false,
                                        lastSync: lastSync, issue: nil, paired: true), "Synced · idle")
        XCTAssertEqual(RingSync.summary(state: .disconnected, busy: false, interrupted: true,
                                        lastSync: lastSync, issue: nil, paired: true), "Sync incomplete")
        XCTAssertEqual(RingSync.summary(state: .disconnected, busy: false, interrupted: true,
                                        lastSync: lastSync, issue: "Synthetic connection error", paired: true), "Needs attention")
    }

    func testActiveConnectionAndTransferStatusTakePrecedenceOverOldResults() {
        let lastSync = Date(timeIntervalSince1970: 1_800_000_000)
        for state in [RingSync.ConnectionState.connecting, .authenticating] {
            XCTAssertEqual(RingSync.summary(state: state, busy: true, interrupted: true,
                                            lastSync: lastSync, issue: "Previous attempt failed", paired: true), state.rawValue)
        }
        XCTAssertEqual(RingSync.summary(state: .connected, busy: true, interrupted: true,
                                        lastSync: lastSync, issue: "Previous attempt failed", paired: true), "Syncing")
        XCTAssertEqual(RingSync.summary(state: .connected, busy: false, interrupted: false,
                                        lastSync: lastSync, issue: nil, paired: true), "Connected")
    }

    func testHistoryTransferAlwaysRequiresProtectedDataAndBackgroundRequiresAGrant() {
        for active in [false, true] {
            for granted in [false, true] {
                XCTAssertFalse(RingSync.mayTransferHistory(active: active, protectedData: false,
                                                          backgroundGranted: granted),
                               "A foreground app or background grant must not bypass locked storage")
            }
        }
        XCTAssertFalse(RingSync.mayTransferHistory(active: false, protectedData: true, backgroundGranted: false))
        XCTAssertTrue(RingSync.mayTransferHistory(active: false, protectedData: true, backgroundGranted: true))
        XCTAssertTrue(RingSync.mayTransferHistory(active: true, protectedData: true, backgroundGranted: false))
        XCTAssertTrue(RingSync.mayTransferHistory(active: true, protectedData: true, backgroundGranted: true))
    }

    func testBackgroundCancellationDoesNotPauseAnUnrelatedForegroundTransfer() {
        let ring = RingSync()
        ring.busy = true
        ring.status = "Synthetic foreground transfer"
        ring.connectionIssue = nil

        ring.cancelBackgroundRefresh()

        XCTAssertTrue(ring.busy)
        XCTAssertEqual(ring.status, "Synthetic foreground transfer")
        XCTAssertNil(ring.connectionIssue)
    }

    func testBackgroundWorkerReportsItsResultOnceWithoutCancellingCompletedWork() async {
        for result in [true, false] {
            let attempt = YouraBackgroundRingAttempt()
            let completed = expectation(description: "Worker reports \(result)")
            var results: [Bool] = []
            var cancellations = 0
            attempt.start(operation: { result }, cancel: { cancellations += 1 }) { success in
                results.append(success)
                completed.fulfill()
            }
            await fulfillment(of: [completed], timeout: 2)
            attempt.expire()
            attempt.expire()
            await Task.yield()
            XCTAssertEqual(results, [result])
            XCTAssertEqual(cancellations, 0)
        }
    }

    func testExpirationWaitsForWorkerToUnwindAndCompletesOnlyOnce() async {
        let attempt = YouraBackgroundRingAttempt()
        let started = expectation(description: "Worker entered its asynchronous transfer")
        let completed = expectation(description: "Completion follows worker cleanup")
        var resumeWorker: CheckedContinuation<Void, Never>?
        var unwound = false
        var cancellations = 0
        var results: [Bool] = []
        attempt.start(cleanupTimeoutNanoseconds: 1_000_000_000, operation: {
            await withCheckedContinuation { continuation in
                resumeWorker = continuation
                started.fulfill()
            }
            XCTAssertTrue(Task.isCancelled)
            unwound = true
            return true
        }, cancel: { cancellations += 1 }) { success in
            XCTAssertTrue(unwound, "Allow checkpoint and database cleanup before completing the system task")
            results.append(success)
            completed.fulfill()
        }
        await fulfillment(of: [started], timeout: 2)
        attempt.expire()
        attempt.expire()
        await Task.yield()
        XCTAssertEqual(cancellations, 1)
        XCTAssertTrue(results.isEmpty)

        resumeWorker?.resume()
        resumeWorker = nil
        await fulfillment(of: [completed], timeout: 2)
        attempt.expire()
        XCTAssertEqual(results, [false], "An expired operation cannot report success after finishing cleanup")
        XCTAssertEqual(cancellations, 1)
    }

    func testCleanupDeadlineFinishesAStuckWorkerAndLateReturnDoesNotCompleteAgain() async {
        let attempt = YouraBackgroundRingAttempt()
        let started = expectation(description: "Worker is suspended")
        let completed = expectation(description: "Cleanup deadline releases system task")
        let unwound = expectation(description: "Late worker is allowed to unwind")
        var resumeWorker: CheckedContinuation<Void, Never>?
        var workerReturned = false
        var cancellations = 0
        var results: [Bool] = []
        attempt.start(cleanupTimeoutNanoseconds: 20_000_000, operation: {
            await withCheckedContinuation { continuation in
                resumeWorker = continuation
                started.fulfill()
            }
            workerReturned = true
            unwound.fulfill()
            return true
        }, cancel: { cancellations += 1 }) { success in
            results.append(success)
            completed.fulfill()
        }
        await fulfillment(of: [started], timeout: 2)
        attempt.expire()
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertFalse(workerReturned)
        XCTAssertEqual(results, [false])
        XCTAssertEqual(cancellations, 1)

        resumeWorker?.resume()
        resumeWorker = nil
        await fulfillment(of: [unwound], timeout: 2)
        await Task.yield()
        attempt.expire()
        XCTAssertEqual(results, [false], "Late operation completion must not finish the background task twice")
        XCTAssertEqual(cancellations, 1)
    }

    func testExpirationBeforeWorkerStartsNeverRunsTheOperation() async {
        let attempt = YouraBackgroundRingAttempt()
        let completed = expectation(description: "Cancelled worker completes without starting transfer")
        var operations = 0
        var cancellations = 0
        var results: [Bool] = []
        attempt.start(operation: {
            operations += 1
            return true
        }, cancel: { cancellations += 1 }) { success in
            results.append(success)
            completed.fulfill()
        }
        // Both calls run on the main actor, before the newly created worker can run.
        attempt.expire()
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(operations, 0)
        XCTAssertEqual(cancellations, 1)
        XCTAssertEqual(results, [false])
    }

    func testDuplicateStartDoesNotReplaceWorkerOrCompletion() async {
        let attempt = YouraBackgroundRingAttempt()
        let completed = expectation(description: "Original worker finishes")
        var operations = 0
        var completions = 0
        var duplicateCalls = 0
        attempt.start(operation: {
            operations += 1
            return true
        }, cancel: { XCTFail("Completed worker should not be cancelled") }) { success in
            XCTAssertTrue(success)
            completions += 1
            completed.fulfill()
        }
        attempt.start(operation: {
            duplicateCalls += 1
            return false
        }, cancel: { duplicateCalls += 1 }, completion: { _ in duplicateCalls += 1 })
        await fulfillment(of: [completed], timeout: 2)
        attempt.start(operation: {
            duplicateCalls += 1
            return false
        }, cancel: { duplicateCalls += 1 }, completion: { _ in duplicateCalls += 1 })
        attempt.expire()
        await Task.yield()
        XCTAssertEqual(operations, 1)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(duplicateCalls, 0)
    }

    func testLocalDeadlineCancelsWorkerAndAllowsCleanupBeforeCompletion() async {
        let attempt = YouraBackgroundRingAttempt()
        let started = expectation(description: "Worker started before its local deadline")
        let cancelled = expectation(description: "Local deadline requests cancellation")
        let completed = expectation(description: "Cancelled worker finishes cleanup")
        var resumeWorker: CheckedContinuation<Void, Never>?
        var results: [Bool] = []
        var cancellations = 0
        attempt.start(timeoutNanoseconds: 20_000_000, cleanupTimeoutNanoseconds: 1_000_000_000,
                      operation: {
            await withCheckedContinuation { continuation in
                resumeWorker = continuation
                started.fulfill()
            }
            return true
        }, cancel: {
            cancellations += 1
            cancelled.fulfill()
        }) { success in
            results.append(success)
            completed.fulfill()
        }
        await fulfillment(of: [started, cancelled], timeout: 2, enforceOrder: true)
        XCTAssertTrue(results.isEmpty)
        resumeWorker?.resume()
        resumeWorker = nil
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(cancellations, 1)
        XCTAssertEqual(results, [false])
    }

    func testWorkGateTryAcquireNeverStealsAnExistingOwnerAndWorksAfterRelease() async {
        let gate = WorkGate()
        let initiallyAcquired = await gate.tryAcquire()
        XCTAssertTrue(initiallyAcquired)
        let acquiredWhileHeld = await gate.tryAcquire()
        XCTAssertFalse(acquiredWhileHeld)
        await gate.release()

        await gate.acquire()
        let acquiredWhileNormalWorkerHoldsGate = await gate.tryAcquire()
        XCTAssertFalse(acquiredWhileNormalWorkerHoldsGate)
        await gate.release()

        let acquiredAfterRelease = await gate.tryAcquire()
        XCTAssertTrue(acquiredAfterRelease)
        await gate.release()
    }
}
