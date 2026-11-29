import XCTest
@testable import OuraApp

final class YouraDateTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-11-29T18:00:00Z")!

    func testDayKeysUseGregorianYearAndLocalDate() {
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = TimeZone(identifier: "Asia/Bangkok")!
        let date = ISO8601DateFormatter().date(from: "2026-11-27T23:00:00Z")!
        XCTAssertEqual(PersonalAssembler.dayKey(date, calendar: buddhist), "2026-11-28")
        let days = PersonalAssembler.build(ring: nil, health: PersonalHealthSnapshot(), preferences: PersonalPreferences(), now: date, calendar: buddhist)
        XCTAssertEqual(days.last?.wakeDateKey, "2026-11-28")
        XCTAssertEqual(Set(days.compactMap(\.wakeDateKey)).count, 120)
    }

    func testRingNightKeepsRecordedDateAfterTravelAndUsesNewMeasurements() throws {
        let home = calendar("America/Chicago"), away = calendar("Pacific/Kiritimati")
        let original = try summary(serial: "test-ring", restingHR: 50, staging: "estimate")
        let saved = PersonalAssembler.build(ring: original, health: PersonalHealthSnapshot(), preferences: PersonalPreferences(), now: now, calendar: home)
        XCTAssertNotNil(saved.first { $0.wakeDateKey == "2026-11-27" }?.night)

        // New staging/physiology must still replace the old record, on its old date.
        let updated = try summary(serial: "test-ring", restingHR: 53, staging: "ring")
        let rebuilt = PersonalAssembler.build(ring: updated, health: PersonalHealthSnapshot(), preferences: PersonalPreferences(), now: now, existingDays: saved, calendar: away)
        let recorded = try XCTUnwrap(rebuilt.first { $0.wakeDateKey == "2026-11-27" })
        let nextDay = try XCTUnwrap(rebuilt.first { $0.wakeDateKey == "2026-11-28" })
        XCTAssertEqual(recorded.night?.end, saved.first { $0.wakeDateKey == "2026-11-27" }?.night?.end)
        XCTAssertEqual(recorded.night?.identity, "direct-ring|test-ring|ring")
        XCTAssertEqual(recorded.value(.restingHR)?.value, 53)
        XCTAssertNil(nextDay.night)
        XCTAssertEqual(recorded.value(.steps)?.value, 100)
        XCTAssertEqual(nextDay.value(.steps)?.value, 200)
        XCTAssertEqual(Set(rebuilt.compactMap(\.wakeDateKey)).count, rebuilt.count)
        XCTAssertEqual(rebuilt.filter { $0.night != nil }.count, 1)

        let again = PersonalAssembler.build(ring: updated, health: PersonalHealthSnapshot(), preferences: PersonalPreferences(), now: now, existingDays: rebuilt, calendar: home)
        XCTAssertNotNil(again.first { $0.wakeDateKey == "2026-11-27" }?.night)
        XCTAssertEqual(again.filter { $0.night != nil }.count, 1)
    }

    func testAnotherRingDoesNotInheritRecordedWakeDate() throws {
        let saved = PersonalAssembler.build(ring: try summary(serial: "first-ring"), health: PersonalHealthSnapshot(), preferences: PersonalPreferences(), now: now, calendar: calendar("America/Chicago"))
        let rebuilt = PersonalAssembler.build(ring: try summary(serial: "second-ring"), health: PersonalHealthSnapshot(), preferences: PersonalPreferences(), now: now, existingDays: saved, calendar: calendar("Pacific/Kiritimati"))
        XCTAssertNil(rebuilt.first { $0.wakeDateKey == "2026-11-27" }?.night)
        XCTAssertEqual(rebuilt.first { $0.wakeDateKey == "2026-11-28" }?.night?.identity, "direct-ring|second-ring|ring")
    }

    func testMissingStartStillSelectsLongestRingRowAndKeepsOvernightVitals() throws {
        var ring = try summary(serial: "test-ring", restingHR: 51)
        var longer = ring.nights[0]
        longer.start_unix = nil
        longer.in_bed_h = 10
        longer.rhr = 49
        ring.nights.append(longer)
        let days = PersonalAssembler.build(ring: ring, health: PersonalHealthSnapshot(), preferences: PersonalPreferences(), now: now, calendar: calendar("America/Chicago"))
        let day = try XCTUnwrap(days.first { $0.wakeDateKey == "2026-11-27" })
        XCTAssertNil(day.night)
        XCTAssertEqual(day.value(.restingHR)?.value, 49)
    }

    func testArchiveDateParsesStrictGregorianCalendar() throws {
        let date = try XCTUnwrap(PersonalArchive.date("2026-11-27"))
        XCTAssertEqual(PersonalAssembler.dayKey(date), "2026-11-27")
        XCTAssertNotNil(PersonalArchive.date("2024-02-29"))
        XCTAssertNil(PersonalArchive.date("2026-02-29"))
        XCTAssertNil(PersonalArchive.date("2026-2-09"))
    }

    private func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private func summary(serial: String, restingHR: Double = 50, staging: String = "ring") throws -> Summary {
        let start = Int64(ISO8601DateFormatter().date(from: "2026-11-27T05:00:00Z")!.timeIntervalSince1970)
        let end = Int64(ISO8601DateFormatter().date(from: "2026-11-27T13:00:00Z")!.timeIntervalSince1970)
        return try JSONDecoder().decode(Summary.self, from: Data("""
        {"device":{"serial":"\(serial)"},"nights":[{"start_unix":\(start),"end_unix":\(end),"staging_source":"\(staging)","rhr":\(restingHR)}],"activity_daily":{"2026-11-27":{"steps":100},"2026-11-28":{"steps":200}}}
        """.utf8))
    }
}
