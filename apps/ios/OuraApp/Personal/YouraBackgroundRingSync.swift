import BackgroundTasks
import UIKit

/// iOS chooses the execution time. No keep-alive timer, notification permission,
/// server dependency, or weaker pairing-key protection is needed.
@MainActor final class YouraBackgroundRingSync {
    static let shared = YouraBackgroundRingSync()
    static let identifier = "com.goldsziggy.youra.ring-refresh"
    static let preferenceKey = "ring.background-sync.enabled"
    private var checkingRequests = false
    private var attempt: YouraBackgroundRingAttempt?
    var isEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.preferenceKey) == nil || UserDefaults.standard.bool(forKey: Self.preferenceKey)
    }
    private var isDemo: Bool { ProcessInfo.processInfo.arguments.contains("--demo-dashboard") }

    func register() {
        guard !isDemo else { return }
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: .main) { task in
            Task { @MainActor in Self.shared.handle(task) }
        }
        if !registered { dlog("background", "ring refresh registration unavailable") }
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.preferenceKey)
        if enabled { scheduleIfEligible() }
        else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
            attempt?.expire()
        }
    }

    func scheduleIfEligible() {
        guard !isDemo, isEnabled, RingGeneration.selected.permitsDirectSync,
              UserDefaults.standard.string(forKey: "ring.serial") != nil else { return }
        guard !checkingRequests else { return }
        checkingRequests = true
        let identifier = Self.identifier
        BGTaskScheduler.shared.getPendingTaskRequests { requests in
            let exists = requests.contains { $0.identifier == identifier }
            Task { @MainActor in
                self.checkingRequests = false
                guard self.isEnabled, !exists else { return }
                let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
                // This is an earliest opportunity, not a promised 15-minute interval.
                request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
                do { try BGTaskScheduler.shared.submit(request) }
                catch { dlog("background", "ring refresh not scheduled: \(error.localizedDescription)") }
            }
        }
    }

    private func handle(_ task: BGTask) {
        guard isEnabled, !isDemo, attempt == nil else { task.setTaskCompleted(success: false); return }
        scheduleIfEligible()
        let ring = RingSync.shared
        // A scheduler grant must never take ownership of an unrelated foreground sync.
        guard !ring.busy, UIApplication.shared.isProtectedDataAvailable else {
            task.setTaskCompleted(success: false)
            return
        }
        let attempt = YouraBackgroundRingAttempt()
        self.attempt = attempt
        task.expirationHandler = { [weak attempt] in Task { @MainActor in attempt?.expire() } }
        attempt.start(operation: { await ring.runInBackground() }, cancel: { ring.cancelBackgroundRefresh() }) { [weak self] success in
            task.setTaskCompleted(success: success)
            self?.attempt = nil
        }
    }
}

/// Cancellation and completion are owned once, even when expiration races a reply.
/// The shorter local deadline leaves time for Rust to checkpoint/cancel its drain.
@MainActor final class YouraBackgroundRingAttempt {
    private var worker: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var cleanupDeadline: Task<Void, Never>?
    private var cleanupTimeoutNanoseconds: UInt64 = 5_000_000_000
    private var cancel: (() -> Void)?
    private var completion: ((Bool) -> Void)?
    private var started = false
    private var finished = false
    private var expired = false

    func start(timeoutNanoseconds: UInt64 = 20_000_000_000,
               cleanupTimeoutNanoseconds: UInt64 = 5_000_000_000,
               operation: @escaping @MainActor () async -> Bool,
               cancel: @escaping () -> Void,
               completion: @escaping (Bool) -> Void) {
        guard !started else { return }
        started = true
        self.cleanupTimeoutNanoseconds = cleanupTimeoutNanoseconds
        self.cancel = cancel
        self.completion = completion
        worker = Task { [self] in
            guard !Task.isCancelled, !finished else { finish(false); return }
            let success = await operation()
            finish(success && !Task.isCancelled && !expired)
        }
        deadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: timeoutNanoseconds) }
            catch { return }
            self?.expire()
        }
    }

    func expire() {
        guard started, !finished, !expired else { return }
        expired = true
        worker?.cancel()
        cancel?()
        // Give the drain time to persist its checkpoint and release the DB gate.
        // A stuck worker must still not retain the system task indefinitely.
        cleanupDeadline = Task { [weak self, cleanupTimeoutNanoseconds] in
            do { try await Task.sleep(nanoseconds: cleanupTimeoutNanoseconds) }
            catch { return }
            self?.finish(false)
        }
    }

    private func finish(_ success: Bool) {
        guard !finished else { return }
        finished = true
        deadline?.cancel(); deadline = nil
        cleanupDeadline?.cancel(); cleanupDeadline = nil
        worker = nil; cancel = nil
        let callback = completion; completion = nil
        callback?(success)
    }
}

final class YouraAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        YouraBackgroundRingSync.shared.register()
        YouraBackgroundRingSync.shared.scheduleIfEligible()
        return true
    }
    func applicationDidEnterBackground(_ application: UIApplication) {
        YouraBackgroundRingSync.shared.scheduleIfEligible()
    }
}
