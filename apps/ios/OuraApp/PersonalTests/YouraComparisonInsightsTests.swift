import XCTest
@testable import OuraApp

final class YouraComparisonInsightsTests: XCTestCase {
    private let alexID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let jordanID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    func testLeaderboardUsesOnlyMatchedNightsAndRetainsMissingData() throws {
        let snapshot = insights([
            entry(alexID, "Alex", [day("2026-11-24"), day("2026-11-25"), day("2026-11-26"), day("2026-11-27"), day("2026-11-28", sleep: 6)]),
            entry(jordanID, "Jordan", [day("2026-11-26"), day("2026-11-27", sleep: 6), day("2026-11-28", sleep: 6)])
        ])
        XCTAssertEqual(snapshot.matchedDateKeys, ["2026-11-26", "2026-11-27", "2026-11-28"])
        XCTAssertTrue(snapshot.leaderboardAvailable)
        XCTAssertEqual(snapshot.leaderboard.map(\.goalNights), [2, 1])
        XCTAssertEqual(snapshot.leaderboard.map(\.matchedNights), [3, 3])
        XCTAssertEqual(snapshot.users[0].goalNights, 4, "Individual stars can include additional nights, but standings cannot.")
        XCTAssertEqual(snapshot.users[1].recordedNights, 3)
        XCTAssertEqual(snapshot.users[1].average(.sleepHours)!, 20.0 / 3, accuracy: 0.0001)
        XCTAssertEqual(snapshot.teamGoalNights, 1)
    }

    func testEqualResultsShareRankWithoutInventingAWinner() {
        let first = [day("2026-11-26"), day("2026-11-27"), day("2026-11-28", sleep: 7)]
        let second = [day("2026-11-26", sleep: 6, goal: 6), day("2026-11-27", sleep: 6, goal: 6), day("2026-11-28", sleep: 5, goal: 6)]
        let snapshot = insights([entry(alexID, "Alex", first), entry(jordanID, "Jordan", second)])
        XCTAssertEqual(snapshot.leaderboard.map(\.rank), [1, 1])
        XCTAssertEqual(snapshot.leaderIDs, [alexID, jordanID])
        XCTAssertEqual(snapshot.leaderboard[0].goalHitRate, snapshot.leaderboard[1].goalHitRate)
    }

    func testInsufficientCommonNightsAndEmptyProfilesHaveNoLeaderboard() {
        let first = entry(alexID, "Alex", [day("2026-11-27"), day("2026-11-28")])
        let second = entry(jordanID, "Jordan", [day("2026-11-27"), day("2026-11-28")])
        XCTAssertFalse(insights([first, second]).leaderboardAvailable)
        let empty = entry(jordanID, "Jordan", [])
        let snapshot = insights([first, empty])
        XCTAssertEqual(snapshot.users.count, 2)
        XCTAssertTrue(snapshot.matchedDateKeys.isEmpty)
        XCTAssertFalse(snapshot.leaderboardAvailable)
        XCTAssertNil(snapshot.users[1].goalHitRate)
        XCTAssertNil(snapshot.users[1].average(.sleepHours))
        XCTAssertEqual(snapshot.users[1].longestGoalRun, 0)
    }

    func testGoalRewardsCapAtOneStarPerDateAndUseRecordedGoals() {
        let snapshot = insights([entry(alexID, "Alex", [
            day("2026-11-25", sleep: 7, goal: 7),
            day("2026-11-26", sleep: 12, goal: 8),
            day("2026-11-27", sleep: 6, goal: 8),
            day("2026-11-28", sleep: nil)
        ])])
        let person = snapshot.users[0]
        XCTAssertEqual(person.goalNights, 2)
        XCTAssertEqual(person.eligibleGoalNights, 3)
        XCTAssertEqual(person.goalHitRate!, 200.0 / 3, accuracy: 0.0001)
        XCTAssertEqual(YouraComparisonMetric.goalProgress.value(in: person.days[1]), 100)
        XCTAssertEqual(person.milestones.filter(\.unlocked).map(\.target), [1])
        XCTAssertEqual(person.milestones[1].progress, 2.0 / 3, accuracy: 0.0001)
        XCTAssertFalse(snapshot.leaderboardAvailable, "A solo user has no competitive ranking.")
    }

    func testDuplicatesAndOutOfRangeRecordsCannotEarnExtraStars() {
        let snapshot = insights([entry(alexID, "Alex", [
            day("2026-11-29", sleep: 7), day("2026-11-29", sleep: 9),
            day("2026-11-30"), day("2026-11-22"), day("2026-02-30"), day("bad-date")
        ])])
        let person = snapshot.users[0]
        XCTAssertEqual(person.days.map(\.date), ["2026-11-29"])
        XCTAssertEqual(person.days.first?.sleepHours, 9)
        XCTAssertEqual(person.goalNights, 1)
        XCTAssertEqual(person.previousDays.map(\.date), ["2026-11-22"])
        XCTAssertEqual(person.delta(.sleepHours), 1)
    }

    func testRecordedRunsRespectGapsWithoutResettingForUnsyncedToday() {
        let snapshot = insights([entry(alexID, "Alex", [
            day("2026-11-23"), day("2026-11-24"),
            day("2026-11-26"), day("2026-11-27"), day("2026-11-28")
        ])])
        XCTAssertEqual(snapshot.users[0].longestGoalRun, 3)
        XCTAssertEqual(snapshot.users[0].goalNights, 5)
        XCTAssertEqual(snapshot.users[0].milestones.filter(\.unlocked).map(\.target), [1, 3, 5])
    }

    func testWakeDateWindowsCrossDSTAndLeapDayWithoutLocalTimeConversion() {
        let dst = YouraComparisonInsights(history: history([
            entry(alexID, "Alex", [day("2026-11-01"), day("2026-11-02")], zone: "America/Chicago"),
            entry(jordanID, "Jordan", [day("2026-11-01"), day("2026-11-02")], zone: "Pacific/Kiritimati")
        ]), endDate: "2026-11-02", dayCount: 7)
        XCTAssertEqual(dst.fromDate, "2026-10-27")
        XCTAssertEqual(dst.dateKeys.count, 7)
        XCTAssertEqual(dst.matchedDateKeys, ["2026-11-01", "2026-11-02"])
        XCTAssertEqual(dst.users.map(\.longestGoalRun), [2, 2])

        let leap = YouraComparisonInsights(history: history([]), endDate: "2024-03-01", dayCount: 3)
        XCTAssertEqual(leap.dateKeys, ["2024-02-28", "2024-02-29", "2024-03-01"])
        let invalid = YouraComparisonInsights(history: history([]), endDate: "2026-02-29", dayCount: 7)
        XCTAssertTrue(invalid.dateKeys.isEmpty)
    }

    func testSupportedWindowsKeepCurrentAndPreviousPeriodsSeparateAcrossNewYear() {
        let ranges = [
            (count: 7, start: "2025-12-30", previousStart: "2025-12-23", previousEnd: "2025-12-29", outside: "2025-12-22"),
            (count: 14, start: "2025-12-23", previousStart: "2025-12-09", previousEnd: "2025-12-22", outside: "2025-12-08"),
            (count: 30, start: "2025-12-07", previousStart: "2025-11-07", previousEnd: "2025-12-06", outside: "2025-11-06")
        ]
        for range in ranges {
            let days = [day(range.outside), day(range.previousStart, sleep: 6), day(range.previousEnd, sleep: 6),
                        day(range.start), day("2026-01-05"), day("2026-01-06")]
            let snapshot = YouraComparisonInsights(history: history([entry(alexID, "Alex", days)]),
                                                     endDate: "2026-01-05", dayCount: range.count)
            XCTAssertEqual(snapshot.fromDate, range.start)
            XCTAssertEqual(snapshot.dateKeys.count, range.count)
            XCTAssertEqual(snapshot.users[0].days.map(\.date), [range.start, "2026-01-05"])
            XCTAssertEqual(snapshot.users[0].previousDays.map(\.date), [range.previousStart, range.previousEnd])
            XCTAssertEqual(snapshot.users[0].delta(.sleepHours), 2)
        }
    }

    func testUserFilteringChangesSharedNightsButNeverMergesEqualNames() {
        let entries = [
            entry(alexID, "Same name", [day("2026-11-26"), day("2026-11-27"), day("2026-11-28")]),
            entry(jordanID, "Same name", [])
        ]
        let everyone = insights(entries)
        XCTAssertEqual(everyone.users.count, 2)
        XCTAssertTrue(everyone.matchedDateKeys.isEmpty)
        let selected = YouraComparisonInsights(history: history(entries), endDate: "2026-11-29", dayCount: 7, selectedUserIDs: [alexID])
        XCTAssertEqual(selected.users.map(\.id), [alexID])
        XCTAssertEqual(selected.matchedDateKeys.count, 3)
        XCTAssertFalse(selected.leaderboardAvailable)
        let nobody = YouraComparisonInsights(history: history(entries), endDate: "2026-11-29", dayCount: 7, selectedUserIDs: [])
        XCTAssertTrue(nobody.users.isEmpty)
        XCTAssertEqual(nobody.teamGoalNights, 0)
    }

    func testMixedOrUnknownHRVMethodsAreNotAveragedOrCompared() {
        let mixed = insights([entry(alexID, "Alex", [
            day("2026-11-27", hrv: 40, method: "RMSSD"),
            day("2026-11-28", hrv: 80, method: "SDNN")
        ])])
        XCTAssertTrue(mixed.users[0].hasMixedHRVMethods)
        XCTAssertNil(mixed.users[0].average(.hrv))
        XCTAssertEqual(mixed.users[0].metricCount(.hrv), 0)
        XCTAssertFalse(mixed.hrvComparisonAvailable)

        for method in [nil, "", "unknown", "unspecified"] as [String?] {
            let unknown = insights([entry(alexID, "Alex", [day("2026-11-28", hrv: 40, method: method)])])
            XCTAssertNil(unknown.users[0].average(.hrv))
            XCTAssertFalse(unknown.hrvComparisonAvailable)
        }

        let differentPeople = insights([
            entry(alexID, "Alex", [day("2026-11-28", hrv: 40, method: "RMSSD")]),
            entry(jordanID, "Jordan", [day("2026-11-28", hrv: 80, method: "SDNN")])
        ])
        XCTAssertFalse(differentPeople.hrvComparisonAvailable)
        XCTAssertEqual(differentPeople.users[0].average(.hrv), 40)
    }

    func testHRVTrendNeedsSameMethodAcrossPeriods() {
        let same = insights([entry(alexID, "Alex", [
            day("2026-11-20", hrv: 40, method: "rmssd "),
            day("2026-11-28", hrv: 50, method: "RMSSD")
        ])])
        XCTAssertEqual(same.users[0].hrvMethod, "RMSSD")
        XCTAssertEqual(same.users[0].delta(.hrv), 10)
        XCTAssertTrue(same.hrvComparisonAvailable)

        let changed = insights([entry(alexID, "Alex", [
            day("2026-11-20", hrv: 40, method: "SDNN"),
            day("2026-11-28", hrv: 50, method: "RMSSD")
        ])])
        XCTAssertNil(changed.users[0].delta(.hrv))
    }

    func testInvalidMeasurementsAreExcludedWithoutReplacingThemWithZero() {
        let invalid = day("2026-11-28", sleep: .nan, goal: .infinity, score: 101, hrv: -.infinity, steps: -1)
        for metric in [YouraComparisonMetric.sleepHours, .goalProgress, .sleepScore, .hrv, .steps] {
            XCTAssertNil(metric.value(in: invalid))
        }
        let snapshot = insights([entry(alexID, "Alex", [invalid, day("2026-11-27", sleep: 8)])])
        XCTAssertEqual(snapshot.users[0].recordedNights, 1)
        XCTAssertEqual(snapshot.users[0].goalNights, 1)
        XCTAssertEqual(snapshot.users[0].average(.sleepHours), 8)
        XCTAssertEqual(YouraComparisonMetric.sleepHours.formatted(nil), "—")
    }

    func testWindowClippingHonorsTheHistoryResponseBounds() {
        let limited = YouraCloudHistory(fromDate: "2026-11-27", toDate: "2026-11-28", users: [
            entry(alexID, "Alex", [day("2026-11-26"), day("2026-11-27"), day("2026-11-28"), day("2026-11-29")])
        ])
        let snapshot = YouraComparisonInsights(history: limited, endDate: "2026-11-29", dayCount: 7)
        XCTAssertEqual(snapshot.users[0].days.map(\.date), ["2026-11-27", "2026-11-28"])
    }

    func testThreeTracksCapProgressAndEarnAtMostThreeStarsPerDate() {
        let complete = day("2026-11-27", sleep: 10, steps: 20_000, stepsGoal: 10_000, energy: 800, energyGoal: 400)
        let partial = day("2026-11-28", sleep: 6, steps: 5_000, stepsGoal: 10_000, energy: 100, energyGoal: 400)
        let person = insights([entry(alexID, "Alex", [complete, partial])]).users[0]
        XCTAssertEqual(person.totalStars, 3)
        XCTAssertEqual(person.goalObservationCount, 6)
        XCTAssertEqual(person.goalScore, 75)
        XCTAssertEqual(person.tracks.map(\.goalDays), [1, 1, 1])
        XCTAssertEqual(person.tracks.map(\.eligibleDays), [2, 2, 2])
        XCTAssertEqual(person.tracks.compactMap(\.averageProgress), [87.5, 75, 62.5])
        XCTAssertEqual(person.tracks.flatMap { $0.milestones.filter(\.unlocked) }.count, 3)
        for track in YouraComparisonGoalTrack.allCases {
            XCTAssertEqual(track.progress(in: complete), 100)
            XCTAssertEqual(person.track(track).goalHitRate, 50)
        }
    }

    func testHistoricMovementGoalsStayUnknownAndRecordedZeroRemainsValid() {
        let old = day("2026-11-26", steps: 20_000, energy: 800)
        let noMeasurements = day("2026-11-27", sleep: nil, stepsGoal: 10_000, energyGoal: 400)
        let recordedZero = day("2026-11-28", sleep: nil, steps: 0, stepsGoal: 10_000)
        let person = insights([entry(alexID, "Alex", [old, noMeasurements, recordedZero])]).users[0]
        XCTAssertNil(YouraComparisonGoalTrack.steps.progress(in: old))
        XCTAssertNil(YouraComparisonGoalTrack.energy.progress(in: old))
        XCTAssertNil(YouraComparisonGoalTrack.steps.progress(in: noMeasurements))
        XCTAssertNil(YouraComparisonMetric.goalScore.value(in: noMeasurements))
        XCTAssertEqual(YouraComparisonMetric.goalScore.value(in: recordedZero), 0)
        XCTAssertEqual(person.totalStars, 1)
        XCTAssertEqual(person.goalObservationCount, 2)
        XCTAssertEqual(person.goalScore, 50)
        XCTAssertEqual(person.track(.steps).eligibleDays, 1)
        XCTAssertEqual(person.track(.steps).averageProgress, 0)
        XCTAssertNil(person.track(.energy).averageProgress)
        XCTAssertNil(person.track(.energy).goalHitRate)
    }

    func testInvalidMovementGoalsAndValuesDoNotCreateEligibleObservations() {
        for goal in [Double.nan, .infinity, -1, 0, 999, 30_001] {
            XCTAssertNil(YouraComparisonGoalTrack.steps.progress(in: day("2026-11-28", steps: 10_000, stepsGoal: goal)))
        }
        for goal in [Double.nan, .infinity, -1, 0, 99, 1_501] {
            XCTAssertNil(YouraComparisonGoalTrack.energy.progress(in: day("2026-11-28", energy: 400, energyGoal: goal)))
        }
        for value in [Double.nan, .infinity, -1] {
            let invalid = day("2026-11-28", steps: value, stepsGoal: 10_000, energy: value, energyGoal: 400)
            XCTAssertNil(YouraComparisonGoalTrack.steps.progress(in: invalid))
            XCTAssertNil(YouraComparisonGoalTrack.energy.progress(in: invalid))
        }
        let finiteExtreme = day("2026-11-28", steps: .greatestFiniteMagnitude, stepsGoal: 30_000,
                               energy: .greatestFiniteMagnitude, energyGoal: 1_500)
        XCTAssertEqual(YouraComparisonGoalTrack.steps.progress(in: finiteExtreme), 100)
        XCTAssertEqual(YouraComparisonGoalTrack.energy.progress(in: finiteExtreme), 100)
    }

    func testTrackRunsAndMilestonesUseDistinctRecordedDates() {
        let keys = ["2026-11-23", "2026-11-24", "2026-11-26", "2026-11-27", "2026-11-28"]
        var days = keys.enumerated().map { index, key in
            day(key, sleep: nil, steps: 1_000, stepsGoal: 1_000, energy: index < 2 ? 200 : nil, energyGoal: 100)
        }
        days.insert(day("2026-11-28", sleep: nil, steps: 0, stepsGoal: 1_000), at: 0)
        let person = insights([entry(alexID, "Alex", days)]).users[0]
        XCTAssertEqual(person.track(.steps).goalDays, 5)
        XCTAssertEqual(person.track(.steps).bestRun, 3)
        XCTAssertEqual(person.track(.energy).bestRun, 2)
        XCTAssertEqual(person.totalStars, 7)
        XCTAssertEqual(person.track(.steps).milestones.filter(\.unlocked).map(\.target), [1, 3, 5])
        XCTAssertEqual(person.track(.energy).milestones.filter(\.unlocked).map(\.target), [1])
        XCTAssertEqual(Set(person.tracks.flatMap(\.milestones).map(\.id)).count, 12)
    }

    func testMovementStandingsUseTheirOwnMatchedDatesAndPersonalGoals() {
        let alex = [
            day("2026-11-25", steps: 10_000, stepsGoal: 10_000),
            day("2026-11-26", steps: 10_000, stepsGoal: 10_000),
            day("2026-11-27", steps: 10_000, stepsGoal: 10_000, energy: 400, energyGoal: 400),
            day("2026-11-28", steps: 5_000, stepsGoal: 10_000, energy: 400, energyGoal: 400),
            day("2026-11-29", steps: 10_000, stepsGoal: 10_000)
        ]
        let jordan = [
            day("2026-11-27", sleep: 6, steps: 8_000, stepsGoal: 8_000, energy: 300, energyGoal: 300),
            day("2026-11-28", sleep: 6, steps: 8_000, stepsGoal: 8_000, energy: 300, energyGoal: 300),
            day("2026-11-29", sleep: 6, steps: 8_000, stepsGoal: 8_000)
        ]
        let snapshot = insights([entry(alexID, "Alex", alex), entry(jordanID, "Jordan", jordan)])
        let steps = snapshot.leaderboard(for: .steps)
        XCTAssertEqual(steps.map(\.id), [jordanID, alexID])
        XCTAssertEqual(steps.map(\.goalDays), [3, 2])
        XCTAssertEqual(steps.map(\.matchedDays), [3, 3])
        XCTAssertTrue(steps.allSatisfy { $0.track == .steps })
        XCTAssertEqual(snapshot.leaderboard.first?.id, alexID, "Sleep standings remain independent.")
        XCTAssertEqual(snapshot.teamGoalDays(for: .steps), 2)
        XCTAssertEqual(snapshot.teamGoalDays(for: .energy), 2)
        XCTAssertEqual(snapshot.matchedDateKeys(for: .energy), ["2026-11-27", "2026-11-28"])
        XCTAssertTrue(snapshot.leaderboard(for: .energy).isEmpty, "Every track requires three matched dates before ranking.")
    }

    func testGoalScoreWeightsAvailableObservationsAndDoesNotRewardMissingTracks() {
        let days = [
            day("2026-11-20", sleep: 4, steps: 10_000, stepsGoal: 10_000),
            day("2026-11-27", steps: 0, stepsGoal: 10_000, energy: 0, energyGoal: 400),
            day("2026-11-28")
        ]
        let person = insights([entry(alexID, "Alex", days)]).users[0]
        XCTAssertEqual(YouraComparisonMetric.goalScore.value(in: days[1])!, 100.0 / 3, accuracy: 0.0001)
        XCTAssertEqual(person.goalScore, 50, "Each available track/date observation gets equal weight.")
        XCTAssertEqual(person.average(.goalScore), 50)
        XCTAssertEqual(person.previousAverage(.goalScore), 75)
        XCTAssertEqual(person.delta(.goalScore), -25)
        XCTAssertEqual(person.goalObservationCount, 4)
        let empty = insights([entry(alexID, "Alex", [day("2026-11-28", sleep: nil)])]).users[0]
        XCTAssertNil(empty.goalScore)
        XCTAssertEqual(empty.totalStars, 0)
    }

    private func insights(_ entries: [YouraCloudHistoryEntry]) -> YouraComparisonInsights {
        YouraComparisonInsights(history: history(entries), endDate: "2026-11-29", dayCount: 7)
    }

    private func history(_ entries: [YouraCloudHistoryEntry]) -> YouraCloudHistory {
        YouraCloudHistory(fromDate: "2024-01-01", toDate: "2026-12-31", users: entries)
    }

    private func entry(_ id: UUID, _ name: String, _ days: [YouraCloudDay], zone: String = "UTC") -> YouraCloudHistoryEntry {
        YouraCloudHistoryEntry(user: YouraCloudUser(id: id, name: name, timeZone: zone,
                                                   updatedAt: Date(timeIntervalSince1970: 0)), days: days)
    }

    private func day(_ date: String, sleep: Double? = 8, goal: Double = 8, score: Int? = 80,
                     hrv: Double? = nil, method: String? = nil, steps: Double? = nil,
                     stepsGoal: Double? = nil, energy: Double? = nil, energyGoal: Double? = nil) -> YouraCloudDay {
        YouraCloudDay(date: date, sleepScore: score, activityScore: nil, recoveryScore: nil,
                      sleepHours: sleep, sleepGoalHours: goal, efficiency: nil, restingHR: nil,
                      hrv: hrv, hrvMethod: method, steps: steps, activeEnergy: energy,
                      sleepSource: "Synthetic test", scoreVersion: "youra-goals-v1", payload: nil,
                      stepsGoal: stepsGoal, activeEnergyGoal: energyGoal)
    }
}
