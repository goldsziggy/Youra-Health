import Foundation
import Combine

/// Sync on activation, then every five minutes while the app stays active.
/// An upload already in progress may finish; backgrounding stops future ticks.
@MainActor final class YouraForegroundSync: ObservableObject {
    private let intervalNanoseconds: UInt64
    private var active = false
    private var inFlight = false
    private var action: (@MainActor () async -> Void)?
    private var timer: Task<Void, Never>?

    init(intervalNanoseconds: UInt64 = 300_000_000_000) {
        self.intervalNanoseconds = intervalNanoseconds
    }

    func setActive(_ active: Bool, sync: @escaping @MainActor () async -> Void) {
        action = sync
        guard active else { stop(); return }
        guard !self.active else { return }
        self.active = true
        run()
    }

    func stop() {
        active = false
        timer?.cancel()
        timer = nil
        action = nil
    }

    private func run() {
        guard active, !inFlight, let action else { return }
        inFlight = true
        Task { [weak self] in
            await action()
            guard let self else { return }
            self.inFlight = false
            self.scheduleNext()
        }
    }

    private func scheduleNext() {
        guard active else { return }
        let interval = intervalNanoseconds
        timer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: interval) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.timer = nil
            self?.run()
        }
    }

    deinit { timer?.cancel() }
}
