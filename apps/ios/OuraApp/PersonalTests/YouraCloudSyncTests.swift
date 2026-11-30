import XCTest
@testable import OuraApp

private final class CloudMockState {
    struct Captured { let method: String; let url: URL; let body: Data }
    private let lock = NSLock()
    private var stored: [Captured] = []
    var failUploads = 0
    var acceptedOverride: Int?
    var comparisonBody: Data?
    var comparisonStatus = 200
    var holdComparison = false
    var holdComparisonStarted: XCTestExpectation?
    var holdFirstUpload: XCTestExpectation?
    var releaseUpload: DispatchSemaphore?
    var requests: [Captured] { lock.lock(); defer { lock.unlock() }; return stored }

    func shouldDelayComparison() -> XCTestExpectation? {
        lock.lock()
        defer { lock.unlock() }
        guard holdComparison else { return nil }
        return holdComparisonStarted
    }

    func response(_ request: URLRequest, body: Data) -> (Int, Data) {
        let captured = Captured(method: request.httpMethod ?? "GET", url: request.url!, body: body)
        lock.lock()
        stored.append(captured)
        let firstUpload = captured.method == "POST" && stored.filter { $0.method == "POST" }.count == 1
        let started = firstUpload ? holdFirstUpload : nil
        let release = firstUpload ? releaseUpload : nil
        let fail = captured.method == "POST" && failUploads > 0
        if fail { failUploads -= 1 }
        let accepted = acceptedOverride
        let comparison = comparisonBody
        let comparisonStatus = comparisonStatus
        lock.unlock()
        started?.fulfill()
        if let release { _ = release.wait(timeout: .now() + 5) }
        if fail { return (503, Data("{}".utf8)) }
        if captured.method == "PUT" {
            let profile = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            return (200, try! JSONSerialization.data(withJSONObject: [
                "id": request.url!.lastPathComponent,
                "name": profile["name"] ?? "Test person", "time_zone": profile["time_zone"] ?? "UTC",
                "updated_at": "2026-11-29T14:30:00.123456Z"
            ]))
        }
        if captured.method == "POST" {
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            let count = (object?["days"] as? [Any])?.count ?? 0
            return (200, Data("{\"accepted\":\(accepted ?? count)}".utf8))
        }
        let date = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? ""
        return (comparisonStatus, comparison ?? Data("{\"date\":\"\(date)\",\"users\":[]}".utf8))
    }
}

private final class CloudMockProtocol: URLProtocol {
    static let lock = NSLock()
    static var state = CloudMockState()
    private var delayedWork: DispatchWorkItem?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let state = Self.state; Self.lock.unlock()
        if (request.httpMethod ?? "GET") == "GET", let started = state.shouldDelayComparison() {
            started.fulfill()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            }
            delayedWork = work
            DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: work)
            return
        }
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
            defer { stream.close(); buffer.deallocate() }
            while stream.hasBytesAvailable {
                let count = stream.read(buffer, maxLength: 4096)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
        }
        let result = state.response(request, body: body)
        let response = HTTPURLResponse(url: request.url!, statusCode: result.0, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.1)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        delayedWork?.cancel()
        delayedWork = nil
    }
}

@MainActor final class YouraCloudSyncTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var mock: CloudMockState!
    private var session: URLSession!

    override func setUp() async throws {
        suite = "YouraCloudSyncTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)!
        mock = CloudMockState()
        CloudMockProtocol.lock.withLock { CloudMockProtocol.state = mock }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudMockProtocol.self]
        session = URLSession(configuration: configuration)
    }
    override func tearDown() async throws {
        session.invalidateAndCancel()
        defaults.removePersistentDomain(forName: suite)
    }
    private func client(maxBatchBytes: Int = 18 * 1024 * 1024) throws -> YouraCloudSync {
        let cloud = YouraCloudSync(defaults: defaults, session: session, maxBatchBytes: maxBatchBytes)
        cloud.serverURL = "http://192.168.1.10:8080/youra/"
        cloud.displayName = "  Alex  "
        cloud.enabled = true
        try cloud.saveConfiguration()
        return cloud
    }
    private func day(_ offset: Int = 0) -> PersonalDay {
        let date = Calendar.current.date(byAdding: .day, value: offset,
                                         to: Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_796_000_000)))!
        let start = date.addingTimeInterval(-3600), end = date.addingTimeInterval(7 * 3600)
        let night = PersonalNight(start: start, end: end, source: .ring, identity: "direct-ring:test",
                                  hours: 8, restorativeHours: 2,
                                  stages: [.init(start: start, end: end, label: "Core")],
                                  heartRate: [.init(time: start, value: 52)], hrvSeries: [.init(time: start, value: 41)],
                                  hrvMethod: "RMSSD", bedStart: start, bedEnd: end)
        return PersonalDay(date: date,
                           values: ["hrv": .init(value: 41, source: .ring, identity: "direct-ring:test", method: "RMSSD")],
                           night: night)
    }
    private func sync(_ cloud: YouraCloudSync, days: [PersonalDay], isDemo: Bool = false) async {
        let goals = PersonalGoals(), preferences = PersonalPreferences()
        await cloud.sync(days: days, live: .build(days, preferences: preferences, goals: goals),
                         goals: goals, preferences: preferences, isDemo: isDemo)
    }
    private var uploads: [CloudMockState.Captured] { mock.requests.filter { $0.method == "POST" } }

    func testUploadsActualContractAndKeepsMissingMetricsMissing() async throws {
        let cloud = try client()
        let saved = day()
        await sync(cloud, days: [saved])
        XCTAssertNotNil(cloud.lastSync)
        XCTAssertEqual(mock.requests.count, 2)
        XCTAssertEqual(mock.requests[0].url.path, "/youra/v1/users/\(cloud.userID.uuidString.lowercased())")
        let profile = try XCTUnwrap(JSONSerialization.jsonObject(with: mock.requests[0].body) as? [String: Any])
        XCTAssertEqual(profile["name"] as? String, "Alex")
        XCTAssertNotNil(profile["time_zone"])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: uploads[0].body) as? [String: Any])
        let record = try XCTUnwrap((body["days"] as? [[String: Any]])?.first)
        XCTAssertEqual(record["date"] as? String, YouraCloudSync.dateKey(saved.date))
        XCTAssertEqual(record["sleep_score"] as? Int, 100)
        XCTAssertEqual(record["sleep_hours"] as? Double, 8)
        XCTAssertEqual(record["hrv_method"] as? String, "RMSSD")
        XCTAssertNil(record["activity_score"])
        XCTAssertNil(record["recovery_score"])
        XCTAssertNil(record["steps"])
        XCTAssertEqual(record["steps_goal"] as? Double, 8_000)
        XCTAssertEqual(record["active_energy_goal"] as? Double, 400)
        let payload = try XCTUnwrap(record["payload"] as? [String: Any])
        let archived = try XCTUnwrap(payload["day"] as? [String: Any])
        let night = try XCTUnwrap(archived["night"] as? [String: Any])
        XCTAssertEqual((night["stages"] as? [Any])?.count, 1)
        XCTAssertEqual((night["heartRate"] as? [Any])?.count, 1)
        XCTAssertNotNil(payload["goals"])
        XCTAssertNotNil(payload["preferences"])
    }

    func testMovementGoalSummaryDecodesOldDaysAndOmitsUnknownGoalsWhenEncoding() throws {
        let legacy = Data(#"{"date":"2026-11-29","sleep_goal_hours":8,"score_version":"youra-goals-v1"}"#.utf8)
        var summary = try JSONDecoder().decode(YouraCloudDay.self, from: legacy)
        XCTAssertNil(summary.stepsGoal)
        XCTAssertNil(summary.activeEnergyGoal)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(summary)) as? [String: Any])
        XCTAssertNil(encoded["steps_goal"])
        XCTAssertNil(encoded["active_energy_goal"])

        summary.stepsGoal = 9_500
        summary.activeEnergyGoal = 450
        let restored = try JSONDecoder().decode(YouraCloudDay.self, from: JSONEncoder().encode(summary))
        XCTAssertEqual(restored.stepsGoal, 9_500)
        XCTAssertEqual(restored.activeEnergyGoal, 450)
    }

    func testSharedMovementGoalsUseSavedValuesAndRejectOutOfBoundsTargets() {
        let saved = day(), preferences = PersonalPreferences()
        let live = PersonalLiveSnapshot.build([saved], preferences: preferences, goals: PersonalGoals())
        var goals = PersonalGoals()
        for (steps, energy) in [(1_000.0, 100.0), (9_500.0, 450.0), (30_000.0, 1_500.0)] {
            goals.steps = steps
            goals.activeEnergy = energy
            let summary = YouraCloudDay.make(day: saved, live: live, goals: goals, preferences: preferences)
            XCTAssertEqual(summary.stepsGoal, steps)
            XCTAssertEqual(summary.activeEnergyGoal, energy)
        }
        for (steps, energy) in [(999.0, 99.0), (30_001.0, 1_501.0), (.nan, .infinity)] {
            goals.steps = steps
            goals.activeEnergy = energy
            let summary = YouraCloudDay.make(day: saved, live: live, goals: goals, preferences: preferences)
            XCTAssertNil(summary.stepsGoal)
            XCTAssertNil(summary.activeEnergyGoal)
        }
    }

    func testSuccessfulDaysAreNotUploadedAgainIncludingAfterRestart() async throws {
        let first = try client()
        await sync(first, days: [day()])
        await sync(first, days: [day()])
        let restarted = YouraCloudSync(defaults: defaults, session: session)
        await sync(restarted, days: [day()])
        XCTAssertEqual(first.userID, restarted.userID)
        XCTAssertEqual(uploads.count, 1)
        XCTAssertEqual(restarted.status, "Up to date.")
    }

    func testFailedUploadAndIncompleteAcknowledgementAreRetried() async throws {
        let cloud = try client()
        mock.failUploads = 1
        await sync(cloud, days: [day()])
        XCTAssertNil(cloud.lastSync)
        XCTAssertTrue(cloud.status.contains("503"))
        mock.acceptedOverride = 0
        await sync(cloud, days: [day()])
        XCTAssertNil(cloud.lastSync)
        mock.acceptedOverride = nil
        await sync(cloud, days: [day()])
        XCTAssertEqual(uploads.count, 3)
        XCTAssertNotNil(cloud.lastSync)
    }

    func testRenamingKeepsUserIdentityAndChangingHostReplaysHistory() async throws {
        let cloud = try client()
        let id = cloud.userID
        await sync(cloud, days: [day()])
        cloud.displayName = "Taylor"
        try cloud.saveConfiguration()
        await sync(cloud, days: [day()])
        XCTAssertEqual(uploads.count, 1)
        cloud.serverURL = "https://second.example.test/household"
        try cloud.saveConfiguration()
        XCTAssertNil(cloud.lastSync)
        await sync(cloud, days: [day()])
        XCTAssertEqual(cloud.userID, id)
        XCTAssertEqual(uploads.count, 2)
        XCTAssertEqual(uploads.last?.url.host, "second.example.test")
        XCTAssertTrue(uploads.last!.url.path.hasPrefix("/household/v1/users/"))
    }

    func testUnsavedHostDoesNotReceiveDataAndDisabledOrDemoNeverUploads() async throws {
        let cloud = try client()
        cloud.serverURL = "https://unsaved.example.test"
        await sync(cloud, days: [day()], isDemo: true)
        XCTAssertTrue(mock.requests.isEmpty)
        await sync(cloud, days: [day()])
        XCTAssertEqual(uploads.first?.url.host, "192.168.1.10")
        cloud.enabled = false
        cloud.serverURL = "invalid host"
        cloud.displayName = ""
        XCTAssertNoThrow(try cloud.saveConfiguration())
        await sync(cloud, days: [day(1)])
        XCTAssertEqual(uploads.count, 1)
    }

    func testURLValidationAndLocalCalendarDate() throws {
        for invalid in ["example.com", "ftp://example.com", "https://name:password@example.com", "http://host/?token=a",
                        "http://host/#fragment", "http://host:99999", "http://", "http://bad host"] {
            XCTAssertThrowsError(try YouraCloudSync.validatedBaseURL(invalid), invalid)
        }
        XCTAssertEqual(try YouraCloudSync.validatedBaseURL(" https://EXAMPLE.com/youra/// ").absoluteString,
                       "https://example.com/youra")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: -6 * 3600)!
        let date = ISO8601DateFormatter().date(from: "2026-11-29T02:00:00Z")!
        XCTAssertEqual(YouraCloudSync.dateKey(date, calendar: calendar), "2026-11-28")
    }

    func testLargeHistoryUsesBoundedBatchesAndOnlyChangedDayIsResent() async throws {
        let cloud = try client()
        var days = (0..<65).map(day)
        await sync(cloud, days: days)
        let sizes = try uploads.map { request -> Int in
            let object = try JSONSerialization.jsonObject(with: request.body) as! [String: Any]
            return (object["days"] as! [Any]).count
        }
        XCTAssertEqual(sizes, [31, 31, 3])
        days[1].values["steps"] = .init(value: 1234, source: .watch, identity: "watch:test", method: nil)
        await sync(cloud, days: days)
        XCTAssertEqual(uploads.count, 4)
        let changed = try JSONSerialization.jsonObject(with: uploads.last!.body) as! [String: Any]
        XCTAssertEqual((changed["days"] as! [Any]).count, 1)
    }

    func testStoredWakeDateAndUploadBytesRemainStableAcrossTimeZones() throws {
        var saved = day()
        saved.wakeDateKey = "2026-11-28"
        let goals = PersonalGoals(), preferences = PersonalPreferences()
        let live = PersonalLiveSnapshot.build([saved], preferences: preferences, goals: goals)
        var west = Calendar(identifier: .gregorian), east = west
        west.timeZone = TimeZone(secondsFromGMT: -12 * 3600)!
        east.timeZone = TimeZone(secondsFromGMT: 14 * 3600)!
        let first = YouraCloudDay.make(day: saved, live: live, goals: goals, preferences: preferences, calendar: west)
        let second = YouraCloudDay.make(day: saved, live: live, goals: goals, preferences: preferences, calendar: east)
        XCTAssertEqual(first.date, "2026-11-28")
        XCTAssertEqual(second.date, first.date)
        XCTAssertEqual(try YouraCloudSync.encoder().encode(first), try YouraCloudSync.encoder().encode(second))
    }

    func testBatchByteBudgetSplitsRecordsBeforeServerLimit() async throws {
        let days = (0..<3).map(day)
        let goals = PersonalGoals(), preferences = PersonalPreferences()
        let live = PersonalLiveSnapshot.build(days, preferences: preferences, goals: goals)
        let sizes = try days.map {
            try YouraCloudSync.encoder().encode(YouraCloudDay.make(day: $0, live: live, goals: goals, preferences: preferences)).count
        }
        let budget = sizes.max()! + 256
        let cloud = try client(maxBatchBytes: budget)
        await sync(cloud, days: days)
        XCTAssertEqual(uploads.count, 3)
        XCTAssertTrue(uploads.allSatisfy { $0.body.count < budget })
        XCTAssertNotNil(cloud.lastSync)
    }

    func testComparisonIncludesPeopleWithoutDataAndClearsAfterFailure() async throws {
        let cloud = try client()
        let date = day().date, key = YouraCloudSync.dateKey(date)
        mock.comparisonBody = Data("""
        {"date":"\(key)","users":[{"user":{"id":"\(UUID().uuidString)","name":"Morgan","time_zone":"America/Chicago","updated_at":"2026-11-29T12:00:00.123456+00:00"},"day":null},{"user":{"id":"\(UUID().uuidString)","name":"Sam","time_zone":"America/Chicago","updated_at":"2026-11-29T12:00:00Z"},"day":{"date":"\(key)","sleep_score":88,"sleep_hours":7.5,"sleep_goal_hours":8,"score_version":"youra-goals-v1"}}]}
        """.utf8)
        await cloud.loadComparison(date: date)
        XCTAssertEqual(cloud.comparison?.users.first?.user.name, "Morgan")
        XCTAssertNil(cloud.comparison?.users.first?.day)
        XCTAssertEqual(cloud.comparison?.users.last?.day?.sleepScore, 88)
        XCTAssertNil(cloud.comparison?.users.last?.day?.payload)
        XCTAssertNil(cloud.comparisonError)
        mock.comparisonStatus = 503
        await cloud.loadComparison(date: date)
        XCTAssertNil(cloud.comparison)
        XCTAssertNotNil(cloud.comparisonError)
        XCTAssertFalse(cloud.loadingComparison)
    }

    func testRefreshDuringUploadQueuesNewestSnapshot() async throws {
        let cloud = try client()
        let started = expectation(description: "First upload starts")
        let release = DispatchSemaphore(value: 0)
        mock.holdFirstUpload = started
        mock.releaseUpload = release
        let original = day()
        let task = Task { await self.sync(cloud, days: [original]) }
        await fulfillment(of: [started], timeout: 10)
        await sync(cloud, days: [original, day(1)])
        release.signal()
        await task.value
        XCTAssertEqual(uploads.count, 2)
        XCTAssertNotNil(cloud.lastSync)
    }

    func testHostChangeWhileUploadPendingCannotAcknowledgeOldDestination() async throws {
        let cloud = try client()
        let started = expectation(description: "Old host upload starts")
        let release = DispatchSemaphore(value: 0)
        mock.holdFirstUpload = started
        mock.releaseUpload = release
        let task = Task { await self.sync(cloud, days: [self.day()]) }
        await fulfillment(of: [started], timeout: 10)
        cloud.serverURL = "https://new.example.test"
        try cloud.saveConfiguration()
        await sync(cloud, days: [day()])
        release.signal()
        await task.value
        XCTAssertEqual(uploads.count, 2)
        XCTAssertEqual(uploads.last?.url.host, "new.example.test")
        // Return to the old destination: its in-flight acknowledgement was discarded.
        cloud.serverURL = "http://192.168.1.10:8080/youra"
        try cloud.saveConfiguration()
        await sync(cloud, days: [day()])
        XCTAssertEqual(uploads.count, 3)
    }

    func testEmptyAssemblerDaysAreNotUploadedAndArchiveOnlySummaryStaysEmpty() async throws {
        let cloud = try client()
        let emptyDays = PersonalAssembler.build(ring: nil, health: PersonalHealthSnapshot(), preferences: PersonalPreferences())
        XCTAssertEqual(emptyDays.count, 120)
        await sync(cloud, days: emptyDays)
        XCTAssertTrue(uploads.isEmpty)
        XCTAssertEqual(cloud.status, "Connected. No saved days to upload yet.")

        let populated = day()
        await sync(cloud, days: emptyDays + [populated])
        XCTAssertEqual(uploads.count, 1)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: uploads[0].body) as? [String: Any])
        XCTAssertEqual((body["days"] as? [Any])?.count, 1)

        var archiveOnly = PersonalDay(date: populated.date, wakeDateKey: "2026-11-28")
        archiveOnly.archiveRecords = [PersonalArchiveRecord(table: "dailysleep", day: "2026-11-28", fields: ["score": "90"])]
        let goals = PersonalGoals(), preferences = PersonalPreferences()
        let live = PersonalLiveSnapshot.build([archiveOnly], preferences: preferences, goals: goals)
        let cloudArchiveDay = YouraCloudDay.make(day: archiveOnly, live: live, goals: goals, preferences: preferences)
        XCTAssertFalse(cloudArchiveDay.hasSharedSummary)

        var noHRV = populated
        noHRV.values.removeValue(forKey: PersonalMetric.hrv.rawValue)
        noHRV.night?.hours = 30
        let liveNoHRV = PersonalLiveSnapshot.build([noHRV], preferences: preferences, goals: goals)
        let sanitized = YouraCloudDay.make(day: noHRV, live: liveNoHRV, goals: goals, preferences: preferences)
        XCTAssertNil(sanitized.hrv)
        XCTAssertNil(sanitized.hrvMethod)
        XCTAssertNil(sanitized.sleepHours)
        XCTAssertTrue(sanitized.hasSharedSummary)
    }

    func testDisablingSyncPreservesSavedHostAndNameDespiteUnsavedEdits() throws {
        let cloud = try client()
        cloud.serverURL = "not a valid host"
        cloud.displayName = ""
        try cloud.setEnabled(false)
        XCTAssertFalse(cloud.enabled)
        XCTAssertFalse(cloud.isSyncEnabled)
        XCTAssertTrue(cloud.isConfigured)

        let reloaded = YouraCloudSync(defaults: defaults, session: session)
        XCTAssertFalse(reloaded.enabled)
        XCTAssertEqual(reloaded.serverURL, "http://192.168.1.10:8080/youra")
        XCTAssertEqual(reloaded.displayName, "Alex")
        XCTAssertTrue(reloaded.isConfigured)
    }

    func testReceiptsRemainStableWhenLocalMidnightShiftsAcrossTimeZones() async throws {
        let cloud = try client()
        let chicagoMidnight = ISO8601DateFormatter().date(from: "2026-11-28T06:00:00Z")!
        let tokyoMidnight = ISO8601DateFormatter().date(from: "2026-11-27T15:00:00Z")!
        var beforeTravel = day()
        beforeTravel.date = chicagoMidnight
        beforeTravel.wakeDateKey = "2026-11-28"
        var afterTravel = beforeTravel
        afterTravel.date = tokyoMidnight

        await sync(cloud, days: [beforeTravel])
        await sync(cloud, days: [afterTravel])
        XCTAssertEqual(uploads.count, 1)
        XCTAssertEqual(cloud.status, "Up to date.")
    }

    func testSameDateComparisonRefreshPreservesDataAndIgnoresCancellation() async throws {
        let cloud = try client()
        let date = day().date, key = YouraCloudSync.dateKey(date)
        mock.comparisonBody = Data("""
        {"date":"\(key)","users":[{"user":{"id":"\(UUID().uuidString)","name":"Sam","time_zone":"America/Chicago","updated_at":"2026-11-29T12:00:00Z"},"day":{"date":"\(key)","sleep_score":88,"sleep_hours":7.5,"sleep_goal_hours":8,"score_version":"youra-goals-v1"}}]}
        """.utf8)
        await cloud.loadComparison(date: date)
        XCTAssertEqual(cloud.comparison?.users.first?.user.name, "Sam")

        let started = expectation(description: "Comparison refresh started")
        mock.holdComparison = true
        mock.holdComparisonStarted = started
        let task = Task { await cloud.loadComparison(date: date) }
        await fulfillment(of: [started], timeout: 10)
        XCTAssertEqual(cloud.comparison?.users.first?.user.name, "Sam")
        task.cancel()
        await task.value
        XCTAssertEqual(cloud.comparison?.users.first?.user.name, "Sam")
        XCTAssertNil(cloud.comparisonError)
        XCTAssertFalse(cloud.loadingComparison)
    }
}
