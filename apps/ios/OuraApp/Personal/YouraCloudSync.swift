import Foundation
import Combine
import CryptoKit

struct YouraCloudUser: Codable, Identifiable {
    let id: UUID
    let name: String
    let timeZone: String
    let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case id, name
        case timeZone = "time_zone", updatedAt = "updated_at"
    }
}

/// The original normalized day is retained alongside the comparison fields.
/// Pairing keys and the raw ring database never enter this payload.
struct YouraCloudPayload: Codable {
    let day: PersonalDay
    let goals: PersonalGoals
    let preferences: PersonalPreferences
}

struct YouraCloudDay: Codable {
    let date: String
    let sleepScore: Int?
    let activityScore: Int?
    let recoveryScore: Int?
    let sleepHours: Double?
    let sleepGoalHours: Double
    let efficiency: Double?
    let restingHR: Double?
    let hrv: Double?
    let hrvMethod: String?
    let steps: Double?
    let activeEnergy: Double?
    let sleepSource: String?
    let scoreVersion: String
    var payload: YouraCloudPayload?
    // Older summaries did not share movement goals. Missing remains unknown.
    var stepsGoal: Double? = nil
    var activeEnergyGoal: Double? = nil

    enum CodingKeys: String, CodingKey {
        case date, efficiency, hrv, steps, payload
        case sleepScore = "sleep_score", activityScore = "activity_score", recoveryScore = "recovery_score"
        case sleepHours = "sleep_hours", sleepGoalHours = "sleep_goal_hours", restingHR = "resting_hr"
        case hrvMethod = "hrv_method", activeEnergy = "active_energy", sleepSource = "sleep_source", scoreVersion = "score_version"
        case stepsGoal = "steps_goal", activeEnergyGoal = "active_energy_goal"
    }

    var hasSharedSummary: Bool {
        sleepScore != nil || activityScore != nil || recoveryScore != nil ||
        sleepHours != nil || efficiency != nil || restingHR != nil ||
        hrv != nil || steps != nil || activeEnergy != nil || sleepSource != nil
    }

    static func make(day: PersonalDay, live: PersonalLiveSnapshot, goals: PersonalGoals,
                     preferences: PersonalPreferences, calendar: Calendar = .current) -> Self {
        let selected = live.byDate[day.date]
        let scores = live.scores[day.date]
        let night = selected?.night
        let dateKey = day.wakeDateKey ?? YouraCloudSync.dateKey(day.date, calendar: calendar)
        var archivedDay = day
        archivedDay.wakeDateKey = dateKey
        // Keep the archived payload invariant across local time-zone changes.
        if let canonicalDate = YouraCloudSync.utcDate(dateKey) {
            archivedDay.date = canonicalDate
        }
        func bounded(_ value: Double?, in range: ClosedRange<Double>) -> Double? {
            value.flatMap { $0.isFinite && range.contains($0) ? $0 : nil }
        }
        func nonnegative(_ value: Double?) -> Double? {
            value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        }
        let hrvValue = selected?.value(.hrv)
        let hrv = nonnegative(hrvValue?.value)
        return Self(date: dateKey,
                    sleepScore: scores?.sleep.score, activityScore: scores?.activity.score,
                    recoveryScore: scores?.recovery.score,
                    sleepHours: bounded(night?.hours ?? selected?.value(.sleep)?.value, in: 0...24),
                    sleepGoalHours: bounded(goals.sleepHours, in: 4...12) ?? 8,
                    efficiency: bounded(night?.value(.efficiency), in: 0...100),
                    restingHR: nonnegative(selected?.value(.restingHR)?.value),
                    hrv: hrv,
                    hrvMethod: hrv != nil ? (hrvValue?.method ?? night?.hrvMethod) : nil,
                    steps: nonnegative(selected?.value(.steps)?.value),
                    activeEnergy: nonnegative(selected?.value(.energy)?.value),
                    sleepSource: night?.sleepSourceTitle,
                    scoreVersion: "youra-goals-v1",
                    payload: YouraCloudPayload(day: archivedDay, goals: goals, preferences: preferences),
                    stepsGoal: bounded(goals.steps, in: 1_000...30_000),
                    activeEnergyGoal: bounded(goals.activeEnergy, in: 100...1_500))
    }
}

struct YouraCloudComparisonEntry: Decodable, Identifiable {
    let user: YouraCloudUser
    let day: YouraCloudDay?
    var id: UUID { user.id }
}

struct YouraCloudComparison: Decodable {
    let date: String
    let users: [YouraCloudComparisonEntry]
}

/// Bounded daily summaries for charts. The server excludes archived payloads.
struct YouraCloudHistoryEntry: Decodable, Identifiable {
    let user: YouraCloudUser
    let days: [YouraCloudDay]
    var id: UUID { user.id }
}

struct YouraCloudHistory: Decodable {
    let fromDate: String
    let toDate: String
    let users: [YouraCloudHistoryEntry]

    enum CodingKeys: String, CodingKey {
        case fromDate = "from", toDate = "to", users
    }
}

enum YouraCloudError: LocalizedError {
    case invalidHost, invalidName, notConfigured, badResponse, rejected(Int), incompleteAcknowledgement, oversizedDay(String)
    case invalidHistoryRange, historyUnavailable
    var errorDescription: String? {
        switch self {
        case .invalidHost: return "Enter a full HTTP or HTTPS host URL, without a username, password, query or fragment."
        case .invalidName: return "Enter a name between 1 and 80 characters."
        case .notConfigured: return "Save a host URL and your name in Settings first."
        case .badResponse: return "The host did not return a valid Youra server response."
        case .rejected(let code): return "Youra server returned HTTP \(code). Check the host URL and server status."
        case .incompleteAcknowledgement: return "The server did not confirm every day. Your data will be retried on the next sync."
        case .oversizedDay(let date): return "The saved record for \(date) is too large to upload in one request."
        case .invalidHistoryRange: return "Choose a history range of 1 to 90 days, with the start date before or on the end date."
        case .historyUnavailable: return "This server does not support comparison history yet. Update your Youra server image, then try again."
        }
    }
}

private final class CloudNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor final class YouraCloudSync: ObservableObject {
    @Published var enabled: Bool
    @Published var serverURL: String
    @Published var displayName: String
    @Published private(set) var syncing = false
    @Published private(set) var status = "Sync is off."
    @Published private(set) var lastSync: Date?
    @Published private(set) var comparison: YouraCloudComparison?
    @Published private(set) var loadingComparison = false
    @Published private(set) var comparisonError: String?
    @Published private(set) var history: YouraCloudHistory?
    @Published private(set) var loadingHistory = false
    @Published private(set) var historyError: String?
    let userID: UUID

    private struct Configuration: Codable, Equatable {
        var enabled: Bool
        var host: String
        var name: String
    }
    private struct Work {
        let days: [PersonalDay]
        let live: PersonalLiveSnapshot
        let goals: PersonalGoals
        let preferences: PersonalPreferences
    }
    private struct Profile: Encodable {
        let name: String
        let time_zone: String
    }
    private struct Batch: Encodable { let days: [YouraCloudDay] }
    private struct Acknowledgement: Decodable { let accepted: Int }
    private let defaults: UserDefaults
    private let session: URLSession
    private let ownsSession: Bool
    private let maxBatchBytes: Int
    private var configuration: Configuration
    @Published private(set) var configurationRevision = 0
    private var comparisonRevision = 0
    private var historyRevision = 0
    private var pending: Work?
    private var activeUpload: Task<Void, Error>?
    private static let prefix = "youra.cloud."

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: CloudNoRedirect(), delegateQueue: nil)
    }

    init(defaults: UserDefaults = .standard, session: URLSession? = nil,
         maxBatchBytes: Int = 18 * 1024 * 1024) {
        self.defaults = defaults
        self.ownsSession = session == nil
        self.session = session ?? Self.makeSession()
        self.maxBatchBytes = min(maxBatchBytes, 18 * 1024 * 1024)
        let config = defaults.data(forKey: Self.prefix + "configuration")
            .flatMap { try? JSONDecoder().decode(Configuration.self, from: $0) }
            ?? Configuration(enabled: false, host: "", name: "")
        configuration = config
        enabled = config.enabled
        serverURL = config.host
        displayName = config.name
        if let existing = defaults.string(forKey: Self.prefix + "userID").flatMap(UUID.init(uuidString:)) {
            userID = existing
        } else {
            let id = UUID()
            userID = id
            defaults.set(id.uuidString, forKey: Self.prefix + "userID")
        }
        lastSync = defaults.object(forKey: Self.prefix + "lastSync") as? Date
        if config.enabled { status = "Ready to sync when this iPhone refreshes." }
    }

    deinit {
        if ownsSession { session.invalidateAndCancel() }
    }

    /// Uses saved settings, so editing a host never silently sends data there.
    var isConfigured: Bool {
        (try? Self.validatedBaseURL(configuration.host)) != nil && !configuration.name.isEmpty
    }

    var isSyncEnabled: Bool { configuration.enabled && isConfigured }

    func setEnabled(_ enabled: Bool) throws {
        if enabled {
            self.enabled = true
            do {
                try saveConfiguration()
            } catch {
                self.enabled = configuration.enabled
                throw error
            }
            return
        }
        self.enabled = false
        let next = Configuration(enabled: false, host: configuration.host, name: configuration.name)
        let encoded = try JSONEncoder().encode(next)
        if next != configuration {
            configurationRevision += 1
            activeUpload?.cancel()
        }
        configuration = next
        defaults.set(encoded, forKey: Self.prefix + "configuration")
        pending = nil
        status = "Sync is off."
    }

    func saveConfiguration() throws {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        var host = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if enabled {
            guard (1...80).contains(name.count) else { throw YouraCloudError.invalidName }
            host = try Self.validatedBaseURL(host).absoluteString
        } else if let normalized = try? Self.validatedBaseURL(host) {
            host = normalized.absoluteString
        }
        let next = Configuration(enabled: enabled, host: host, name: name)
        let encoded = try JSONEncoder().encode(next)
        if next != configuration {
            configurationRevision += 1
            comparisonRevision += 1
            comparison = nil
            comparisonError = nil
            loadingComparison = false
            historyRevision += 1
            history = nil
            historyError = nil
            loadingHistory = false
            activeUpload?.cancel()
            if next.host != configuration.host {
                // A newly selected destination receives a full history on first sync.
                defaults.removeObject(forKey: receiptKey(host: host))
                defaults.removeObject(forKey: Self.prefix + "lastSync")
                lastSync = nil
            }
        }
        configuration = next
        serverURL = host
        displayName = name
        defaults.set(encoded, forKey: Self.prefix + "configuration")
        if !enabled { pending = nil }
        status = enabled ? "Settings saved. Ready to sync." : "Sync is off."
    }

    /// Uploads changed days in bounded, idempotent batches. If a local refresh
    /// arrives during an upload, the newest snapshot is processed afterward.
    func sync(days: [PersonalDay], live: PersonalLiveSnapshot, goals: PersonalGoals,
              preferences: PersonalPreferences, isDemo: Bool = false) async {
        guard !isDemo, configuration.enabled else { return }
        pending = Work(days: days, live: live, goals: goals, preferences: preferences)
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        while let work = pending {
            pending = nil
            let config = configuration, revision = configurationRevision
            let task = Task { try await self.upload(work, configuration: config, revision: revision) }
            activeUpload = task
            do {
                try await task.value
                if activeUpload == task { activeUpload = nil }
            } catch {
                if activeUpload == task { activeUpload = nil }
                guard revision == configurationRevision else { continue }
                if error is CancellationError || (error as? URLError)?.code == .cancelled { continue }
                status = "Sync failed. \(error.localizedDescription) Saved data remains on this iPhone."
                // Nothing is acknowledged after a failure. A future refresh retries.
                pending = nil
            }
        }
    }

    private func upload(_ work: Work, configuration config: Configuration, revision: Int) async throws {
        let base = try Self.validatedBaseURL(config.host)
        guard (1...80).contains(config.name.count) else { throw YouraCloudError.invalidName }
        let userPath = ["v1", "users", userID.uuidString.lowercased()]
        status = "Connecting to your instance…"
        let profileRequest = try request(base: base, path: userPath, method: "PUT",
                                         body: Self.encoder().encode(Profile(name: config.name, time_zone: TimeZone.current.identifier)))
        let profile: YouraCloudUser = try await send(profileRequest)
        guard revision == configurationRevision, configuration.enabled else { return }
        guard profile.id == userID else { throw YouraCloudError.badResponse }

        let key = receiptKey(host: config.host)
        var receipts = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        let priorReceipts = receipts
        let calendar = Calendar.current
        let prepared = try await Task.detached(priority: .utility) {
            let records = work.days.filter(Self.hasSyncableData).sorted { $0.date < $1.date }.map {
                YouraCloudDay.make(day: $0, live: work.live, goals: work.goals,
                                   preferences: work.preferences, calendar: calendar)
            }
            let encoder = Self.encoder()
            let changed = try records.compactMap { record -> (record: YouraCloudDay, hash: String, bytes: Int)? in
                let data = try encoder.encode(record)
                let hash = Self.digest(data)
                return priorReceipts[record.date] == hash ? nil : (record, hash, data.count)
            }
            return (count: records.count, changed: changed)
        }.value
        guard revision == configurationRevision, configuration.enabled else { return }
        let changed = prepared.changed
        var start = 0
        while start < changed.count {
            guard revision == configurationRevision, configuration.enabled else { return }
            // Leave room for the envelope under the server's 20 MiB limit.
            let byteLimit = maxBatchBytes
            var end = start, bytes = 128
            while end < changed.count, end - start < 31,
                  bytes + changed[end].bytes < byteLimit {
                bytes += changed[end].bytes
                end += 1
            }
            guard end > start else { throw YouraCloudError.oversizedDay(changed[start].record.date) }
            let batch = Array(changed[start..<end])
            status = "Syncing days \(start + 1)–\(start + batch.count) of \(changed.count)…"
            let body = try await Task.detached(priority: .utility) {
                try Self.encoder().encode(Batch(days: batch.map(\.record)))
            }.value
            guard revision == configurationRevision, configuration.enabled else { return }
            let req = try request(base: base, path: userPath + ["days"], method: "POST",
                                  body: body)
            let acknowledgement: Acknowledgement = try await send(req)
            guard revision == configurationRevision, configuration.enabled else { return }
            guard acknowledgement.accepted == batch.count else { throw YouraCloudError.incompleteAcknowledgement }
            for item in batch { receipts[item.record.date] = item.hash }
            defaults.set(receipts, forKey: key)
            start = end
        }
        guard revision == configurationRevision, configuration.enabled else { return }
        lastSync = Date()
        defaults.set(lastSync, forKey: Self.prefix + "lastSync")
        status = prepared.count == 0 ? "Connected. No saved days to upload yet." :
            (changed.isEmpty ? "Up to date." : "Synced \(changed.count) day\(changed.count == 1 ? "" : "s").")
    }

    func loadComparison(date: Date) async {
        comparisonRevision += 1
        let revision = comparisonRevision, configRevision = configurationRevision
        let key = Self.dateKey(date)
        if comparison?.date != key { comparison = nil }
        comparisonError = nil
        loadingComparison = true
        defer { if revision == comparisonRevision { loadingComparison = false } }
        do {
            guard isConfigured else { throw YouraCloudError.notConfigured }
            let base = try Self.validatedBaseURL(configuration.host)
            var req = try request(base: base, path: ["v1", "comparison"], method: "GET", body: nil)
            var parts = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!
            parts.queryItems = [URLQueryItem(name: "date", value: key)]
            req.url = parts.url
            let value: YouraCloudComparison = try await send(req)
            guard revision == comparisonRevision, configRevision == configurationRevision else { return }
            guard value.date == key else { throw YouraCloudError.badResponse }
            comparison = value
        } catch {
            guard revision == comparisonRevision, configRevision == configurationRevision else { return }
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            comparison = nil
            comparisonError = error.localizedDescription
        }
    }

    /// Refreshes only saved-host summaries. An older request cannot replace a
    /// newer date range or repopulate data after the destination changes.
    func loadHistory(from start: Date, to end: Date) async {
        historyRevision += 1
        let revision = historyRevision, configRevision = configurationRevision
        let fromKey = Self.dateKey(start), toKey = Self.dateKey(end)
        if history?.fromDate != fromKey || history?.toDate != toKey { history = nil }
        historyError = nil
        loadingHistory = true
        defer { if revision == historyRevision { loadingHistory = false } }
        do {
            guard isConfigured else { throw YouraCloudError.notConfigured }
            guard let first = Self.utcDate(fromKey), let last = Self.utcDate(toKey),
                  last >= first, last.timeIntervalSince(first) < 90 * 86_400 else {
                throw YouraCloudError.invalidHistoryRange
            }
            let base = try Self.validatedBaseURL(configuration.host)
            var req = try request(base: base, path: ["v1", "comparison", "history"], method: "GET", body: nil)
            var parts = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!
            parts.queryItems = [URLQueryItem(name: "from", value: fromKey), URLQueryItem(name: "to", value: toKey)]
            req.url = parts.url
            let value: YouraCloudHistory = try await send(req)
            guard revision == historyRevision, configRevision == configurationRevision else { return }
            guard value.fromDate == fromKey, value.toDate == toKey,
                  Set(value.users.map(\.id)).count == value.users.count,
                  value.users.allSatisfy({ entry in
                      Set(entry.days.map(\.date)).count == entry.days.count && entry.days.allSatisfy { day in
                          Self.utcDate(day.date) != nil && day.date >= fromKey && day.date <= toKey
                      }
                  }) else { throw YouraCloudError.badResponse }
            history = value
        } catch {
            guard revision == historyRevision, configRevision == configurationRevision else { return }
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            if case YouraCloudError.rejected(404) = error {
                history = nil
                historyError = YouraCloudError.historyUnavailable.localizedDescription
            } else {
                // Retain an already loaded snapshot of this exact range, so a
                // failed refresh does not erase useful data or invent new data.
                historyError = error.localizedDescription
            }
        }
    }

    nonisolated static func validatedBaseURL(_ raw: String) throws -> URL {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: { $0.isWhitespace }),
              var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true else {
            throw YouraCloudError.invalidHost
        }
        components.scheme = scheme
        components.host = host.lowercased()
        while components.path.hasSuffix("/") { components.path.removeLast() }
        guard let url = components.url else { throw YouraCloudError.invalidHost }
        return url
    }

    nonisolated static func dateKey(_ date: Date, calendar inputCalendar: Calendar = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = inputCalendar.timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    nonisolated static func utcDate(_ key: String) -> Date? {
        let parts = key.split(separator: "-")
        guard key.count == 10, parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        return date
    }

    nonisolated static func hasSyncableData(_ day: PersonalDay) -> Bool {
        !day.values.isEmpty || day.night != nil || day.liveNight != nil ||
        day.directRingNight != nil || !day.workouts.isEmpty || !(day.archiveRecords ?? []).isEmpty
    }

    private func request(base: URL, path: [String], method: String, body: Data?) throws -> URLRequest {
        let url = path.reduce(base) { $0.appendingPathComponent($1) }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.httpMethod = method
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return req
    }

    private func send<Response: Decodable>(_ request: URLRequest) async throws -> Response {
        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse else { throw YouraCloudError.badResponse }
        guard (200...299).contains(response.statusCode) else { throw YouraCloudError.rejected(response.statusCode) }
        do { return try Self.decoder().decode(Response.self, from: data) }
        catch { throw YouraCloudError.badResponse }
    }

    private func receiptKey(host: String) -> String {
        Self.prefix + "receipts." + Self.digest(Data((host + "|" + userID.uuidString).utf8))
    }
    nonisolated private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    nonisolated static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
    nonisolated static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: value) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            if let date = formatter.date(from: value) { return date }
            throw DecodingError.dataCorruptedError(in: try decoder.singleValueContainer(), debugDescription: "Invalid ISO 8601 date")
        }
        return decoder
    }
}
