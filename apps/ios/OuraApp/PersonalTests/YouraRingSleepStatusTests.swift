import XCTest
@testable import OuraApp

final class YouraRingSleepStatusTests: XCTestCase {
    private let wake = Date(timeIntervalSince1970: 1_800_000_000)

    func testHealthAndArchiveSleepDoNotImplyDirectRingSleep() {
        var watch = night(hours: 7)
        watch.source = .watch
        watch.identity = "apple-health:watch"
        var imported = night(hours: 8)
        imported.identity = "oura-account-export:test"
        let days = [PersonalDay(date: wake, night: watch),
                    PersonalDay(date: wake, night: imported, directRingNight: imported)]
        XCTAssertEqual(YouraRingSleepStatus.latest(in: days), .missing)
    }

    func testLatestIncompleteNightIsNotHiddenByOlderCompleteNight() {
        let previous = night(hours: 8, offset: -86_400)
        let latest = night(hours: nil)
        let days = [PersonalDay(date: previous.end, night: previous, directRingNight: previous),
                    PersonalDay(date: latest.end, night: latest, directRingNight: latest)]
        XCTAssertEqual(YouraRingSleepStatus.latest(in: days), .awaitingStages(wake: wake))
    }

    func testDirectNightRemainsVisibleWhenDashboardSelectsWatch() {
        let direct = night(hours: nil)
        var watch = night(hours: 8)
        watch.source = .watch
        watch.identity = "apple-health:watch"
        let day = PersonalDay(date: wake, night: watch, directRingNight: direct, sleepInput: .watch)
        XCTAssertEqual(YouraRingSleepStatus.latest(in: [day]), .awaitingStages(wake: wake))
    }

    func testCompleteDirectSleepAndLegacyCacheAreRecognized() {
        let direct = night(hours: 7.5)
        let legacy = PersonalDay(date: wake, night: direct)
        XCTAssertEqual(YouraRingSleepStatus.latest(in: [legacy]), .available(wake: wake, hours: 7.5))
        let live = PersonalDay(date: wake, night: nil, liveNight: direct)
        XCTAssertEqual(YouraRingSleepStatus.latest(in: [live]), .available(wake: wake, hours: 7.5))
    }

    func testInvalidDurationNeverBecomesAvailableSleep() {
        for hours in [Double.nan, .infinity, -1] {
            let direct = night(hours: hours)
            let day = PersonalDay(date: wake, night: direct, directRingNight: direct)
            XCTAssertEqual(YouraRingSleepStatus.latest(in: [day]), .awaitingStages(wake: wake))
        }
    }

    private func night(hours: Double?, offset: TimeInterval = 0) -> PersonalNight {
        let end = wake.addingTimeInterval(offset)
        return PersonalNight(start: end.addingTimeInterval(-8 * 3600), end: end,
                             source: .ring, identity: "direct-ring|synthetic-test|ring",
                             hours: hours, stages: [], heartRate: [])
    }
}
