import Foundation

/// Explicitly synthetic preview data. Never passed to the sync/upload pipeline.
enum YouraComparisonDemo {
    static func history(now: Date = Date()) -> YouraCloudHistory {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let end = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -59, to: end)!
        let ids = [UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, UUID(uuidString: "00000000-0000-0000-0000-000000000002")!]
        let users = ["Alex", "Jamie"].enumerated().map { personIndex, name in
            let user = YouraCloudUser(id: ids[personIndex], name: name, timeZone: "America/Chicago", updatedAt: now)
            let days: [YouraCloudDay] = (0..<60).compactMap { index in
                // Genuine chart gaps and missing targets exercise the presentation.
                if (index + personIndex * 3) % 19 == 0 { return nil }
                let date = calendar.date(byAdding: .day, value: index, to: start)!
                let wave = sin(Double(index + personIndex * 2) * 0.8)
                let goal = personIndex == 0 ? 7.5 : 8.0
                return YouraCloudDay(date: YouraCloudSync.dateKey(date),
                    sleepScore: Int(83 + wave * 9 + Double(personIndex * 3)),
                    activityScore: Int(76 + sin(Double(index) * 0.6 + Double(personIndex)) * 19),
                    recoveryScore: Int(78 + cos(Double(index) * 0.5 + Double(personIndex)) * 12),
                    sleepHours: goal + wave * 0.8 + 0.1, sleepGoalHours: goal,
                    efficiency: 89 + wave * 5, restingHR: 55 + Double(personIndex * 4) + wave * 3,
                    hrv: 43 + Double(personIndex * 8) + wave * 7, hrvMethod: "RMSSD",
                    steps: max(0, 8_000 + sin(Double(index) * 0.9 + Double(personIndex)) * 3_000),
                    activeEnergy: 420 + cos(Double(index) * 0.7 + Double(personIndex)) * 150,
                    sleepSource: "Synthetic preview", scoreVersion: "demo-goals-v1", payload: nil,
                    stepsGoal: index < 12 ? nil : personIndex == 0 ? 8_000 : 7_500,
                    activeEnergyGoal: index < 12 ? nil : personIndex == 0 ? 400 : 450)
            }
            return YouraCloudHistoryEntry(user: user, days: days)
        }
        return YouraCloudHistory(fromDate: YouraCloudSync.dateKey(start), toDate: YouraCloudSync.dateKey(end), users: users)
    }
}
