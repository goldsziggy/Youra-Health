import XCTest
@testable import OuraApp

private final class HistoryMockState {
    struct Reply {
        let status: Int
        let body: Data
    }
    struct Pending {
        let request: URLRequest
        let complete: (Reply) -> Void
    }
    private let lock = NSLock()
    private var pending: [Pending] = []
    private var storedReply: Reply?
    private var storedStarted: XCTestExpectation?
    var reply: Reply? {
        get { lock.withLock { storedReply } }
        set { lock.withLock { storedReply = newValue } }
    }
    var started: XCTestExpectation? {
        get { lock.withLock { storedStarted } }
        set { lock.withLock { storedStarted = newValue } }
    }

    var requests: [URLRequest] { lock.withLock { pending.map(\.request) } }

    func receive(_ request: URLRequest, complete: @escaping (Reply) -> Void) {
        let (reply, started) = lock.withLock {
            pending.append(Pending(request: request, complete: complete))
            return (storedReply, storedStarted)
        }
        started?.fulfill()
        if let reply { complete(reply) }
    }

    func complete(_ index: Int, with reply: Reply) {
        let completion = lock.withLock { pending[index].complete }
        completion(reply)
    }
}

private final class HistoryMockProtocol: URLProtocol {
    static let lock = NSLock()
    static var state = HistoryMockState()
    private let completionLock = NSLock()
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let state = Self.lock.withLock { Self.state }
        state.receive(request) { [weak self] reply in
            guard let self else { return }
            let shouldComplete = self.completionLock.withLock {
                guard !self.stopped else { return false }
                self.stopped = true
                return true
            }
            guard shouldComplete else { return }
            let response = HTTPURLResponse(url: self.request.url!, statusCode: reply.status,
                                           httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: reply.body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { completionLock.withLock { stopped = true } }
}

@MainActor final class YouraCloudHistoryTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var mock: HistoryMockState!
    private var session: URLSession!
    private let person = "10000000-0000-0000-0000-000000000001"

    override func setUp() async throws {
        suite = "YouraCloudHistoryTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)!
        mock = HistoryMockState()
        HistoryMockProtocol.lock.withLock { HistoryMockProtocol.state = mock }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HistoryMockProtocol.self]
        session = URLSession(configuration: config)
    }

    override func tearDown() async throws {
        session.invalidateAndCancel()
        defaults.removePersistentDomain(forName: suite)
    }

    private func client() throws -> YouraCloudSync {
        let cloud = YouraCloudSync(defaults: defaults, session: session)
        cloud.enabled = true
        cloud.displayName = "Test person"
        cloud.serverURL = "http://192.168.1.10:8080/private/"
        try cloud.saveConfiguration()
        return cloud
    }

    private func date(_ key: String) -> Date {
        let parts = key.split(separator: "-").map { Int($0)! }
        return Calendar(identifier: .gregorian).date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))!
    }

    private func summary(_ key: String) -> [String: Any] {
        ["date": key, "sleep_hours": 8.0, "sleep_goal_hours": 8.0, "sleep_score": 86,
         "score_version": "youra-goals-v1"]
    }

    private func user(_ id: String? = nil, days: [[String: Any]] = []) -> [String: Any] {
        ["user": ["id": id ?? person, "name": "Test person", "time_zone": "America/Chicago",
                  "updated_at": "2026-11-29T18:30:00.123456Z"], "days": days]
    }

    private func reply(from: String = "2026-11-01", to: String = "2026-11-07", users: [[String: Any]]? = nil,
                       status: Int = 200) -> HistoryMockState.Reply {
        let value: [String: Any] = ["from": from, "to": to,
                                   "users": users ?? [user(days: [summary(from)])]]
        return .init(status: status, body: try! JSONSerialization.data(withJSONObject: value))
    }

    func testLoadsSummaryContractAndUsesSavedHostAndDateQueries() async throws {
        let cloud = try client()
        // Unsaved text must never redirect shared-history reads.
        cloud.serverURL = "https://unsaved.example.com"
        mock.reply = reply(users: [user(days: [summary("2026-11-02")]),
                                  user("20000000-0000-0000-0000-000000000002")])
        await cloud.loadHistory(from: date("2026-11-01"), to: date("2026-11-07"))
        let loaded = try XCTUnwrap(cloud.history)
        XCTAssertEqual(loaded.fromDate, "2026-11-01")
        XCTAssertEqual(loaded.toDate, "2026-11-07")
        XCTAssertEqual(loaded.users.count, 2)
        XCTAssertEqual(loaded.users[0].days.first?.sleepScore, 86)
        XCTAssertNil(loaded.users[0].days.first?.hrv)
        XCTAssertNil(loaded.users[0].days.first?.payload)
        XCTAssertEqual(loaded.users[1].days.count, 0)
        let request = try XCTUnwrap(mock.requests.first)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.host, "192.168.1.10")
        XCTAssertEqual(request.url?.path, "/private/v1/comparison/history")
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value!) }),
                       ["from": "2026-11-01", "to": "2026-11-07"])
        XCTAssertFalse(cloud.loadingHistory)
        XCTAssertNil(cloud.historyError)
    }

    func testRejectsInvalidRangesWithoutMakingRequestsAndAllowsExactlyNinetyDays() async throws {
        let cloud = try client()
        await cloud.loadHistory(from: date("2026-11-07"), to: date("2026-11-01"))
        XCTAssertNotNil(cloud.historyError)
        await cloud.loadHistory(from: date("2026-01-01"), to: date("2026-04-01"))
        XCTAssertTrue(mock.requests.isEmpty)
        XCTAssertNil(cloud.history)
        mock.reply = reply(from: "2026-01-01", to: "2026-03-31")
        await cloud.loadHistory(from: date("2026-01-01"), to: date("2026-03-31"))
        XCTAssertNotNil(cloud.history)
        XCTAssertEqual(mock.requests.count, 1)
    }

    func testRejectsMismatchedRangeDuplicateUsersDuplicateDaysAndInvalidDates() async throws {
        let cloud = try client()
        let malformed = [
            reply(to: "2026-11-08"),
            reply(users: [user(), user()]),
            reply(users: [user(days: [summary("2026-11-02"), summary("2026-11-02")])]),
            reply(users: [user(days: [summary("2026-10-31")])]),
            reply(users: [user(days: [summary("2026-11-31")])]),
            HistoryMockState.Reply(status: 200, body: Data("{\"from\":\"2026-11-01\"}".utf8))
        ]
        for response in malformed {
            mock.reply = response
            await cloud.loadHistory(from: date("2026-11-01"), to: date("2026-11-07"))
            XCTAssertNil(cloud.history)
            XCTAssertNotNil(cloud.historyError)
        }
    }

    func testOlderServerShowsUpgradeMessageInsteadOfInventedHistory() async throws {
        let cloud = try client()
        mock.reply = reply(status: 404)
        await cloud.loadHistory(from: date("2026-11-01"), to: date("2026-11-07"))
        XCTAssertNil(cloud.history)
        XCTAssertTrue(cloud.historyError?.contains("Update your Youra server image") == true)
        XCTAssertFalse(cloud.loadingHistory)
    }

    func testRefreshKeepsSameRangeOnFailureAndClearsItWhenRangeChanges() async throws {
        let cloud = try client()
        mock.reply = reply()
        await cloud.loadHistory(from: date("2026-11-01"), to: date("2026-11-07"))
        mock.reply = reply(status: 503)
        await cloud.loadHistory(from: date("2026-11-01"), to: date("2026-11-07"))
        XCTAssertEqual(cloud.history?.fromDate, "2026-11-01")
        XCTAssertNotNil(cloud.historyError)
        await cloud.loadHistory(from: date("2026-11-02"), to: date("2026-11-08"))
        XCTAssertNil(cloud.history)
        XCTAssertNotNil(cloud.historyError)
    }

    func testSwitchingHostClearsSnapshotAndIgnoresInFlightOldHostResponse() async throws {
        let cloud = try client()
        mock.reply = reply()
        await cloud.loadHistory(from: date("2026-11-01"), to: date("2026-11-07"))
        mock.reply = nil
        let started = expectation(description: "Old host history started")
        mock.started = started
        let task = Task { await cloud.loadHistory(from: date("2026-11-01"), to: date("2026-11-07")) }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertNotNil(cloud.history)
        cloud.serverURL = "https://new.example.com"
        try cloud.saveConfiguration()
        XCTAssertNil(cloud.history)
        XCTAssertNil(cloud.historyError)
        XCTAssertFalse(cloud.loadingHistory)
        mock.complete(1, with: reply())
        await task.value
        XCTAssertNil(cloud.history)
        XCTAssertNil(cloud.historyError)
    }

    func testNewerRangeWinsWhenResponsesArriveOutOfOrder() async throws {
        let cloud = try client()
        let oldStarted = expectation(description: "First range started")
        mock.started = oldStarted
        let older = Task { await cloud.loadHistory(from: date("2026-11-01"), to: date("2026-11-07")) }
        await fulfillment(of: [oldStarted], timeout: 5)
        let newStarted = expectation(description: "Second range started")
        mock.started = newStarted
        let newer = Task { await cloud.loadHistory(from: date("2026-11-08"), to: date("2026-11-14")) }
        await fulfillment(of: [newStarted], timeout: 5)
        mock.complete(1, with: reply(from: "2026-11-08", to: "2026-11-14"))
        await newer.value
        XCTAssertEqual(cloud.history?.fromDate, "2026-11-08")
        mock.complete(0, with: reply())
        await older.value
        XCTAssertEqual(cloud.history?.fromDate, "2026-11-08")
        XCTAssertFalse(cloud.loadingHistory)
    }

    func testCancelledRefreshKeepsExistingSnapshotWithoutShowingAnError() async throws {
        let cloud = try client()
        mock.reply = reply()
        await cloud.loadHistory(from: date("2026-11-01"), to: date("2026-11-07"))
        mock.reply = nil
        let started = expectation(description: "Refresh started")
        mock.started = started
        let task = Task { await cloud.loadHistory(from: date("2026-11-01"), to: date("2026-11-07")) }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        await task.value
        XCTAssertNotNil(cloud.history)
        XCTAssertNil(cloud.historyError)
        XCTAssertFalse(cloud.loadingHistory)
    }
}
