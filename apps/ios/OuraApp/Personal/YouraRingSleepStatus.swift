import SwiftUI

// Describes received sleep data, independently of the dashboard's chosen source.
// A completed Bluetooth transfer alone does not establish sleep availability.
enum YouraRingSleepStatus: Equatable {
    case missing
    case awaitingStages(wake: Date)
    case available(wake: Date, hours: Double)

    static func latest(in days: [PersonalDay]) -> Self {
        let nights = days.compactMap { day -> PersonalNight? in
            // Retain support for caches written before directRingNight existed.
            [day.directRingNight, day.liveNight, day.night]
                .compactMap { $0 }
                .first { $0.isDirectRing && $0.end > $0.start }
        }
        guard let night = nights.max(by: { $0.end < $1.end }) else { return .missing }
        // PersonalAssembler only supplies hours for validated, complete stages.
        guard let hours = night.hours, hours.isFinite, hours >= 0 else {
            return .awaitingStages(wake: night.end)
        }
        return .available(wake: night.end, hours: hours)
    }
}

struct YouraRingSleepStatusSection: View {
    let days: [PersonalDay]
    let sleepInput: PersonalSleepInput
    var lastSync: Date? = nil

    private var status: YouraRingSleepStatus { .latest(in: days) }

    var body: some View {
        Section("Sleep recording") {
            VStack(alignment: .leading, spacing: 8) {
                switch status {
                case .missing:
                    Label("No dated ring night received yet", systemImage: "moon.zzz")
                        .font(.subheadline.weight(.semibold))
                    Text("A successful sync can contain other measurements without a usable sleep record. Wear the ring overnight, then sync again after waking. Direct sleep support depends on the ring model and firmware.")
                        .font(.caption).foregroundStyle(.secondary)
                case .awaitingStages(let wake):
                    Label("Night received · stages incomplete", systemImage: "moon.dotted")
                        .font(.subheadline.weight(.semibold))
                    wakeDate(wake)
                    Text("An overnight window is available, but its sleep stages are missing or incomplete. Time in bed is not counted as sleep. Sync again later after waking; the ring may not yet provide complete stages.")
                        .font(.caption).foregroundStyle(.secondary)
                case .available(let wake, let hours):
                    Label("Direct ring sleep available", systemImage: "checkmark.circle")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.green)
                    wakeDate(wake)
                    Text("Recorded sleep: \(hours, format: .number.precision(.fractionLength(1))) h")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let lastSync {
                    Text("Last completed ring sync: \(lastSync, format: .dateTime.month(.abbreviated).day().hour().minute())")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(sourceHelp)
                .font(.caption).foregroundStyle(.secondary)
            Label {
                Text("Sensor lights can go dark between measurements. A dark light or an idle Bluetooth connection alone does not tell us whether overnight sleep was recorded.")
            } icon: {
                Image(systemName: "lightbulb")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func wakeDate(_ date: Date) -> some View {
        Text("Latest ring night ended: \(date, format: .dateTime.month(.abbreviated).day().hour().minute())")
            .font(.caption).foregroundStyle(.secondary)
    }

    private var sourceHelp: String {
        switch sleepInput {
        case .directRing:
            return "Sleep source is direct Oura Bluetooth. In Settings, Automatic fallback can use Apple Health sleep when it is available and direct ring stages are missing."
        case .watch:
            return "Your dashboard currently uses Apple Watch sleep from Apple Health. This section shows direct ring data separately."
        case .automatic:
            return "Automatic fallback can use Apple Health sleep when it is available and direct ring stages are missing. This section shows direct ring data separately."
        }
    }
}
