import Foundation

/// Shared chart vocabulary. Missing or invalid observations never become zeroes.
enum YouraComparisonMetric: String, CaseIterable, Identifiable {
    case sleepScore, sleepHours, goalProgress, efficiency, restingHR, hrv, steps
    case activityScore, recoveryScore, energy, goalScore

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sleepScore: return "Sleep score"
        case .sleepHours: return "Sleep duration"
        case .goalProgress: return "Sleep goal"
        case .efficiency: return "Sleep efficiency"
        case .restingHR: return "Resting heart rate"
        case .hrv: return "HRV"
        case .steps: return "Steps"
        case .activityScore: return "Activity score"
        case .recoveryScore: return "Recovery score"
        case .energy: return "Active energy"
        case .goalScore: return "Goal score"
        }
    }

    var unit: String {
        switch self {
        case .sleepScore, .activityScore, .recoveryScore, .goalScore: return "pts"
        case .sleepHours: return "h"
        case .goalProgress, .efficiency: return "%"
        case .restingHR: return "bpm"
        case .hrv: return "ms"
        case .steps: return "steps"
        case .energy: return "kcal"
        }
    }

    func value(in day: YouraCloudDay) -> Double? {
        func bounded(_ value: Double?, _ range: ClosedRange<Double>) -> Double? {
            value.flatMap { $0.isFinite && range.contains($0) ? $0 : nil }
        }
        func positive(_ value: Double?) -> Double? {
            value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        }
        switch self {
        case .sleepScore: return bounded(day.sleepScore.map(Double.init), 0...100)
        case .activityScore: return bounded(day.activityScore.map(Double.init), 0...100)
        case .recoveryScore: return bounded(day.recoveryScore.map(Double.init), 0...100)
        case .sleepHours: return bounded(day.sleepHours, 0...24)
        case .goalProgress: return YouraComparisonGoalTrack.sleep.progress(in: day)
        case .goalScore:
            let observations = YouraComparisonGoalTrack.allCases.compactMap { $0.progress(in: day) }
            guard !observations.isEmpty else { return nil }
            return observations.reduce(0, +) / Double(observations.count)
        case .efficiency: return bounded(day.efficiency, 0...100)
        case .restingHR: return positive(day.restingHR).flatMap { $0 > 0 ? $0 : nil }
        case .hrv: return positive(day.hrv)
        case .steps: return positive(day.steps)
        case .energy: return positive(day.activeEnergy)
        }
    }

    func formatted(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        switch self {
        case .sleepHours:
            return String(format: "%.1f h", locale: Locale(identifier: "en_US_POSIX"), value)
        case .goalProgress, .efficiency:
            return "\(value.formatted(.number.precision(.fractionLength(0))))%"
        case .sleepScore, .activityScore, .recoveryScore, .goalScore:
            return "\(value.formatted(.number.precision(.fractionLength(0)))) / 100"
        case .steps:
            return value.formatted(.number.precision(.fractionLength(0)))
        case .restingHR, .hrv, .energy:
            return "\(value.formatted(.number.precision(.fractionLength(0)))) \(unit)"
        }
    }
}

/// Each recorded goal can earn one star per date. Historic goals are never invented.
enum YouraComparisonGoalTrack: String, CaseIterable, Identifiable {
    case sleep, steps, energy
    var id: String { rawValue }
    var title: String {
        switch self {
        case .sleep: return "Sleep"
        case .steps: return "Steps"
        case .energy: return "Active energy"
        }
    }
    var symbolName: String {
        switch self {
        case .sleep: return "moon.stars.fill"
        case .steps: return "figure.walk"
        case .energy: return "flame.fill"
        }
    }
    var metric: YouraComparisonMetric {
        switch self {
        case .sleep: return .sleepHours
        case .steps: return .steps
        case .energy: return .energy
        }
    }
    func goal(in day: YouraCloudDay) -> Double? {
        let value: Double?
        let range: ClosedRange<Double>
        switch self {
        case .sleep: value = day.sleepGoalHours; range = 4...12
        case .steps: value = day.stepsGoal; range = 1_000...30_000
        case .energy: value = day.activeEnergyGoal; range = 100...1_500
        }
        return value.flatMap { $0.isFinite && range.contains($0) ? $0 : nil }
    }
    func progress(in day: YouraCloudDay) -> Double? {
        guard let value = metric.value(in: day), let goal = goal(in: day) else { return nil }
        // Capping before division also prevents overflow from extreme finite inputs.
        return min(value, goal) / goal * 100
    }
    func metGoal(in day: YouraCloudDay) -> Bool { progress(in: day).map { $0 >= 100 } ?? false }
}

struct YouraComparisonTrackMilestone: Identifiable {
    let track: YouraComparisonGoalTrack
    let target: Int
    let goalDays: Int
    var id: String { "\(track.rawValue)-\(target)" }
    var title: String { target == 1 ? "First \(track.title.lowercased()) goal" : "\(target) \(track.title.lowercased()) goals" }
    var unlocked: Bool { goalDays >= target }
    var progress: Double { min(1, Double(goalDays) / Double(target)) }
}

struct YouraComparisonTrackProgress: Identifiable {
    let track: YouraComparisonGoalTrack
    let days: [YouraCloudDay]
    var id: YouraComparisonGoalTrack { track }
    var goalDays: Int { days.filter { track.metGoal(in: $0) }.count }
    var eligibleDays: Int { days.compactMap { track.progress(in: $0) }.count }
    var averageProgress: Double? {
        let values = days.compactMap { track.progress(in: $0) }
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }
    var goalHitRate: Double? { eligibleDays == 0 ? nil : Double(goalDays) / Double(eligibleDays) * 100 }
    var milestones: [YouraComparisonTrackMilestone] {
        [1, 3, 5, 7].map { YouraComparisonTrackMilestone(track: track, target: $0, goalDays: goalDays) }
    }
    /// Gaps break a run; an unsynced last date does not remove an already recorded best run.
    var bestRun: Int {
        var longest = 0, run = 0
        var priorGoalDate: String?
        for day in days {
            guard track.metGoal(in: day) else { run = 0; priorGoalDate = nil; continue }
            run = priorGoalDate.flatMap { ComparisonWakeDates.shift($0, by: 1) } == day.date ? run + 1 : 1
            longest = max(longest, run)
            priorGoalDate = day.date
        }
        return longest
    }
}

struct YouraComparisonMilestone: Identifiable {
    let target: Int
    let goalNights: Int
    var id: Int { target }
    var title: String { target == 1 ? "First goal night" : "\(target) goal nights" }
    var unlocked: Bool { goalNights >= target }
    var progress: Double { min(1, Double(goalNights) / Double(target)) }
}

struct YouraComparisonPerson: Identifiable {
    let user: YouraCloudUser
    let days: [YouraCloudDay]
    let previousDays: [YouraCloudDay]
    let dayCount: Int
    var id: UUID { user.id }

    func track(_ track: YouraComparisonGoalTrack) -> YouraComparisonTrackProgress {
        YouraComparisonTrackProgress(track: track, days: days)
    }
    var tracks: [YouraComparisonTrackProgress] { YouraComparisonGoalTrack.allCases.map(track) }
    var totalStars: Int { tracks.reduce(0) { $0 + $1.goalDays } }
    var goalObservationCount: Int { tracks.reduce(0) { $0 + $1.eligibleDays } }
    /// Each available track/date observation has equal weight; missing observations have none.
    var goalScore: Double? { average(.goalScore) }

    var recordedNights: Int { days.filter { YouraComparisonMetric.sleepHours.value(in: $0) != nil }.count }
    var eligibleGoalNights: Int { days.filter { YouraComparisonMetric.goalProgress.value(in: $0) != nil }.count }
    var goalNights: Int { days.filter(Self.metGoal).count }
    var goalHitRate: Double? {
        guard eligibleGoalNights > 0 else { return nil }
        return Double(goalNights) / Double(eligibleGoalNights) * 100
    }
    var milestones: [YouraComparisonMilestone] {
        [1, 3, 5, 7].map { YouraComparisonMilestone(target: $0, goalNights: goalNights) }
    }

    /// Best recorded run in this period, not a live streak that resets before today's sync.
    var longestGoalRun: Int { track(.sleep).bestRun }

    var hrvMethod: String? { Self.singleHRVMethod(in: days) }
    var hasMixedHRVMethods: Bool { Set(Self.hrvMethods(in: days)).count > 1 }

    func metricCount(_ metric: YouraComparisonMetric) -> Int {
        guard metric != .hrv || hrvMethod != nil else { return 0 }
        return days.compactMap { metric.value(in: $0) }.count
    }

    func average(_ metric: YouraComparisonMetric) -> Double? { Self.mean(metric, days: days) }
    func previousAverage(_ metric: YouraComparisonMetric) -> Double? { Self.mean(metric, days: previousDays) }

    func delta(_ metric: YouraComparisonMetric) -> Double? {
        if metric == .hrv {
            guard let current = hrvMethod, current == Self.singleHRVMethod(in: previousDays) else { return nil }
        }
        guard let current = average(metric), let previous = previousAverage(metric) else { return nil }
        return current - previous
    }

    static func metGoal(_ day: YouraCloudDay) -> Bool {
        YouraComparisonMetric.goalProgress.value(in: day).map { $0 >= 100 } ?? false
    }

    private static func mean(_ metric: YouraComparisonMetric, days: [YouraCloudDay]) -> Double? {
        guard metric != .hrv || singleHRVMethod(in: days) != nil else { return nil }
        let values = metric == .goalScore
            ? days.flatMap { day in YouraComparisonGoalTrack.allCases.compactMap { $0.progress(in: day) } }
            : days.compactMap { metric.value(in: $0) }
        guard !values.isEmpty else { return nil }
        // Divide before summing to keep a finite mean for large but finite inputs.
        let mean = values.reduce(0) { $0 + $1 / Double(values.count) }
        return mean.isFinite ? mean : nil
    }

    fileprivate static func normalizedHRVMethod(_ method: String?) -> String? {
        guard let method = method?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              ["RMSSD", "SDNN"].contains(method) else { return nil }
        return method
    }

    private static func hrvMethods(in days: [YouraCloudDay]) -> [String] {
        days.filter { YouraComparisonMetric.hrv.value(in: $0) != nil }
            .map { normalizedHRVMethod($0.hrvMethod) ?? "unknown" }
    }

    private static func singleHRVMethod(in days: [YouraCloudDay]) -> String? {
        let methods = Set(hrvMethods(in: days))
        guard methods.count == 1, let method = methods.first, method != "unknown" else { return nil }
        return method
    }
}

struct YouraComparisonStanding: Identifiable {
    let person: YouraComparisonPerson
    let rank: Int
    let goalNights: Int
    let matchedNights: Int
    var track: YouraComparisonGoalTrack = .sleep
    var id: UUID { person.id }
    var goalDays: Int { goalNights }
    var matchedDays: Int { matchedNights }
    var goalHitRate: Double { Double(goalNights) / Double(matchedNights) * 100 }
}

/// A view-derived snapshot, with no persisted XP or server-side competition state.
/// Calendar keys are each person's recorded wake-up date, never a converted timestamp.
struct YouraComparisonInsights {
    let fromDate: String
    let toDate: String
    let dateKeys: [String]
    let users: [YouraComparisonPerson]
    var matchedDateKeys: [String] { matchedDateKeys(for: .sleep) }
    var teamGoalNights: Int { teamGoalDays(for: .sleep) }
    var leaderboard: [YouraComparisonStanding] { leaderboard(for: .sleep) }

    var leaderboardAvailable: Bool { !leaderboard.isEmpty }
    var leaderIDs: Set<UUID> { Set(leaderboard.filter { $0.rank == 1 }.map(\.id)) }

    func matchedDateKeys(for track: YouraComparisonGoalTrack) -> [String] {
        let eligibleSets = users.map { person in
            Set(person.days.filter { track.progress(in: $0) != nil }.map(\.date))
        }
        return eligibleSets.dropFirst().reduce(eligibleSets.first ?? []) { $0.intersection($1) }.sorted()
    }

    func teamGoalDays(for track: YouraComparisonGoalTrack) -> Int {
        let goalsByUser = users.map { Set($0.days.filter { track.metGoal(in: $0) }.map(\.date)) }
        return matchedDateKeys(for: track).filter { key in goalsByUser.allSatisfy { $0.contains(key) } }.count
    }

    /// Ranking is scoped to one track on the exact same eligible dates for every selected user.
    func leaderboard(for track: YouraComparisonGoalTrack) -> [YouraComparisonStanding] {
        let matched = Set(matchedDateKeys(for: track))
        guard users.count >= 2, matched.count >= 3 else { return [] }
        let results = users.map { person in
            (person: person, goals: person.days.filter { matched.contains($0.date) && track.metGoal(in: $0) }.count)
        }.sorted {
            if $0.goals != $1.goals { return $0.goals > $1.goals }
            let lhs = $0.person.user.name.lowercased(), rhs = $1.person.user.name.lowercased()
            return lhs == rhs ? $0.person.id.uuidString < $1.person.id.uuidString : lhs < rhs
        }
        var previousGoals: Int?, rank = 0
        return results.enumerated().map { index, result in
            if previousGoals != result.goals { rank = index + 1 }
            previousGoals = result.goals
            return YouraComparisonStanding(person: result.person, rank: rank,
                                           goalNights: result.goals, matchedNights: matched.count, track: track)
        }
    }

    var hrvComparisonAvailable: Bool {
        let measured = users.filter { $0.days.contains { YouraComparisonMetric.hrv.value(in: $0) != nil } }
        guard !measured.isEmpty, measured.allSatisfy({ $0.hrvMethod != nil }) else { return false }
        return Set(measured.compactMap(\.hrvMethod)).count == 1
    }
    var hrvComparisonNote: String {
        if hrvComparisonAvailable, let method = users.compactMap(\.hrvMethod).first {
            return "\(method) measurements only. HRV is personal and does not earn stars."
        }
        return "HRV comparison needs the same known measurement method. Mixed or unknown methods are not averaged together."
    }

    init(history: YouraCloudHistory, endDate: String, dayCount: Int, selectedUserIDs: Set<UUID>? = nil) {
        let count = min(max(dayCount, 1), 90)
        guard ComparisonWakeDates.date(endDate) != nil,
              let start = ComparisonWakeDates.shift(endDate, by: 1 - count),
              let previousStart = ComparisonWakeDates.shift(start, by: -count) else {
            fromDate = endDate; toDate = endDate; dateKeys = []; users = []
            return
        }
        fromDate = start; toDate = endDate
        dateKeys = (0..<count).compactMap { ComparisonWakeDates.shift(start, by: $0) }

        var uniqueUsers: [UUID: YouraCloudHistoryEntry] = [:]
        for entry in history.users where selectedUserIDs?.contains(entry.id) ?? true {
            uniqueUsers[entry.id] = entry
        }
        let people = uniqueUsers.values.map { entry in
            var uniqueDays: [String: YouraCloudDay] = [:]
            for day in entry.days where ComparisonWakeDates.date(day.date) != nil &&
                day.date >= previousStart && day.date <= endDate &&
                day.date >= history.fromDate && day.date <= history.toDate {
                // Defensive normalization: the last value for a date is its latest revision.
                uniqueDays[day.date] = day
            }
            let allDays = uniqueDays.values.sorted { $0.date < $1.date }
            return YouraComparisonPerson(user: entry.user,
                                         days: allDays.filter { $0.date >= start },
                                         previousDays: allDays.filter { $0.date < start },
                                         dayCount: count)
        }.sorted {
            let lhs = $0.user.name.lowercased(), rhs = $1.user.name.lowercased()
            return lhs == rhs ? $0.id.uuidString < $1.id.uuidString : lhs < rhs
        }
        users = people
    }
}

private enum ComparisonWakeDates {
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    static func date(_ key: String) -> Date? {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard key.utf8.count == 10, parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let year = Int(parts[0]), year > 0, let month = Int(parts[1]), let day = Int(parts[2]),
              let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        return check.year == year && check.month == month && check.day == day ? date : nil
    }

    static func shift(_ key: String, by days: Int) -> String? {
        guard let date = date(key), let shifted = calendar.date(byAdding: .day, value: days, to: date) else { return nil }
        let parts = calendar.dateComponents([.era, .year, .month, .day], from: shifted)
        guard parts.era == 1, let year = parts.year, (1...9999).contains(year),
              let month = parts.month, let day = parts.day else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }
}
