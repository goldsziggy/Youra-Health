import SwiftUI

/// Connection settings for a private, shared Youra instance.
struct YouraCloudSettingsSection: View {
    @ObservedObject var cloud: YouraCloudSync
    let syncNow: () async -> Void
    @State private var validationError: String?
    @State private var saving = false

    var body: some View {
        Section {
            TextField("Your name", text: $cloud.displayName)
                .textContentType(.name)
                .submitLabel(.next)
                .accessibilityIdentifier("cloud-display-name")
            TextField("https://youra.example.com", text: $cloud.serverURL)
                .textContentType(.URL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .accessibilityLabel("Sync host URL")
                .accessibilityIdentifier("cloud-host-url")
                .onSubmit { saveAndSync() }
            Toggle("Sync to my server", isOn: Binding(
                get: { cloud.enabled },
                set: { enabled in
                    let previous = cloud.enabled
                    cloud.enabled = enabled
                    do {
                        try cloud.saveConfiguration()
                        validationError = nil
                        if enabled { Task { await syncNow() } }
                    } catch {
                        cloud.enabled = previous
                        validationError = error.localizedDescription
                    }
                }
            ))
            .accessibilityIdentifier("cloud-enabled")
            .disabled(saving)

            Button(action: saveAndSync) {
                Label(cloud.enabled ? "Save & sync now" : "Save settings", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(saving || cloud.syncing)
            .accessibilityIdentifier("cloud-save-sync")

            if saving || cloud.syncing {
                ProgressView("Syncing your saved data…")
            }
            if let validationError {
                Label(validationError, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("cloud-validation-error")
            }
            if let lastSync = cloud.lastSync {
                LabeledContent("Last successful sync", value: lastSync.formatted(date: .abbreviated, time: .shortened))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !cloud.status.isEmpty {
                Text(cloud.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("cloud-sync-status")
            }
        } header: {
            Text("Instance sync")
        } footer: {
            Text("Use the same host on each phone and a name for each person. Everyone on this private instance can see synced measurements and scores. Save name or host changes to apply them. Saved data syncs on app open, every 5 minutes while active, and after a data refresh. Use Sync now in Compare whenever you need it.")
        }
        .id("cloud-sync-settings")
    }

    private func saveAndSync() {
        guard !saving, !cloud.syncing else { return }
        do {
            try cloud.saveConfiguration()
            validationError = nil
        } catch {
            validationError = error.localizedDescription
            return
        }
        guard cloud.enabled else { return }
        saving = true
        Task {
            await syncNow()
            saving = false
        }
    }
}

/// A date-aligned view of the people who have connected to the same instance.
struct YouraComparisonView: View {
    @ObservedObject var cloud: YouraCloudSync
    let syncNow: () async -> Void
    let openSettings: () -> Void
    @State private var selectedDate = Calendar.current.startOfDay(for: Date())
    @State private var isVisible = false
    @State private var syncRequested = false
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            Group {
                if !cloud.isConfigured {
                    ContentUnavailableView {
                        Label("Compare your nights", systemImage: "person.2")
                    } description: {
                        Text("Set your name and server URL in Settings. Connect each person’s phone to the same host to see their shared nights here.")
                    } actions: {
                        Button("Set up private server", action: openSettings)
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    comparisonList
                }
            }
            .navigationTitle("Compare")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Server settings", systemImage: "gearshape", action: openSettings)
                }
            }
            .task(id: requestIdentity) { await refresh() }
            .onChange(of: cloud.lastSync) { _, _ in
                // Manual sync refreshes once after the upload finishes. Date and
                // host changes still load independently while that request runs.
                if isVisible, !syncRequested { Task { await refresh() } }
            }
            .onAppear { isVisible = true }
            .onDisappear { isVisible = false }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active, isVisible, !cloud.loadingComparison, !syncRequested {
                    Task { await refresh() }
                }
            }
        }
        .tint(YouraStyle.tint)
    }

    private var comparisonList: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Button { moveDate(by: -1) } label: {
                        Image(systemName: "chevron.left")
                            .frame(minWidth: 32, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Previous day")
                    DatePicker("Wake-up date", selection: $selectedDate, in: ...Date(), displayedComponents: .date)
                        .datePickerStyle(.compact)
                        .accessibilityIdentifier("comparison-date")
                    Button { moveDate(by: 1) } label: {
                        Image(systemName: "chevron.right")
                            .frame(minWidth: 32, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .disabled(Calendar.current.isDateInToday(selectedDate))
                    .accessibilityLabel("Next day")
                }
                if !Calendar.current.isDateInToday(selectedDate) {
                    Button("Today") { selectedDate = Calendar.current.startOfDay(for: Date()) }
                }
            } footer: {
                Text("Each night belongs to the date that person woke up, in their own time zone.")
            }

            Section("Server sync") {
                Button(action: syncSavedData) {
                    HStack(spacing: 10) {
                        if syncRequested || cloud.syncing {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        Text(syncRequested || cloud.syncing ? "Syncing…" : "Sync now")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .disabled(syncRequested || cloud.syncing || !cloud.isSyncEnabled)
                .accessibilityLabel("Sync now")
                .accessibilityHint("Upload saved phone data to your server, then refresh shared nights.")
                .accessibilityIdentifier("comparison-sync-now")

                if !cloud.isSyncEnabled {
                    Label("Sync is off", systemImage: "pause.circle")
                        .foregroundStyle(.secondary)
                } else if syncRequested || cloud.syncing {
                    ProgressView("Syncing saved phone data…")
                } else if !cloud.status.isEmpty {
                    Text(cloud.status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let lastSync = cloud.lastSync {
                    LabeledContent("Last successful sync", value: lastSync.formatted(date: .abbreviated, time: .shortened))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("comparison-sync-status")

            if cloud.loadingComparison {
                Section { ProgressView("Loading shared nights…").frame(maxWidth: .infinity, alignment: .center) }
            }

            if let error = cloud.comparisonError {
                Section {
                    Label("Couldn’t load this instance", systemImage: "wifi.exclamationmark")
                        .font(.headline)
                    Text(error).font(.subheadline).foregroundStyle(.secondary)
                    Button("Try again") { Task { await refresh() } }
                        .disabled(cloud.loadingComparison)
                }
            } else if let comparison = currentComparison {
                if comparison.users.isEmpty {
                    Section {
                        ContentUnavailableView("No shared users yet", systemImage: "person.2", description: Text("Save your server settings and sync this phone. Other people appear after connecting their phones to the same host."))
                    }
                } else {
                    ForEach(comparison.users) { entry in
                        personSection(entry)
                    }
                    Section {
                        Text("Sleep scores reflect each person’s sleep goal. Recovery uses personal baselines. These are Youra scores, not official Oura scores.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .refreshable { await refresh() }
    }

    private func personSection(_ entry: YouraCloudComparisonEntry) -> some View {
        Section {
            if let day = entry.day {
                let layout = textSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                    : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                layout {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Sleep")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(PersonalDisplay.value(day.sleepHours, metric: .sleep))
                            .font(.title2.weight(.semibold))
                            .monospacedDigit()
                        Text("Goal \(PersonalDisplay.value(day.sleepGoalHours, metric: .sleep))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: textSize.isAccessibilitySize ? .leading : .trailing, spacing: 5) {
                        Text("Sleep score")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(day.sleepScore.map { "\($0) / 100" } ?? "—")
                            .font(.title2.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(day.sleepScore.map { ScoreBand.forScore(Double($0)).color } ?? .secondary)
                        Text(day.sleepScore == nil ? "Not enough sleep data" : "Youra goal score")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)

                LabeledContent("Sleep efficiency", value: PersonalDisplay.value(day.efficiency, metric: .efficiency))
                if let source = day.sleepSource, !source.isEmpty {
                    Label(source, systemImage: "bed.double")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                DisclosureGroup("More measurements") {
                    LabeledContent("Recovery score", value: score(day.recoveryScore))
                    LabeledContent("Activity score", value: score(day.activityScore))
                    LabeledContent("Resting heart rate", value: PersonalDisplay.value(day.restingHR, metric: .restingHR))
                    LabeledContent("HRV", value: PersonalDisplay.value(day.hrv, metric: .hrv))
                    if let method = day.hrvMethod, !method.isEmpty {
                        Text("HRV method: \(method)").font(.caption).foregroundStyle(.secondary)
                    }
                    LabeledContent("Steps", value: PersonalDisplay.value(day.steps, metric: .steps))
                    LabeledContent("Active energy", value: PersonalDisplay.value(day.activeEnergy, metric: .energy))
                    LabeledContent("Time zone", value: entry.user.timeZone)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Score formula: \(day.scoreVersion)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Compare HRV only when measurement methods match. A dash means no shared value.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Label("No data for this day", systemImage: "moon.zzz")
                    .foregroundStyle(.secondary)
                Text("This person hasn’t synced a record for the selected wake-up date.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Text(entry.user.name)
                if entry.user.id == cloud.userID { Text("You").foregroundStyle(.secondary) }
            }
            .font(.headline)
            .textCase(nil)
        }
        .accessibilityIdentifier("comparison-user-\(entry.user.id.uuidString.lowercased())")
    }

    private var dateKey: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: selectedDate)
    }

    private var requestIdentity: String {
        "\(cloud.configurationRevision)|\(dateKey)"
    }

    private var currentComparison: YouraCloudComparison? {
        guard cloud.comparison?.date == dateKey else { return nil }
        return cloud.comparison
    }

    private func refresh() async {
        guard cloud.isConfigured else { return }
        await cloud.loadComparison(date: selectedDate)
    }

    private func syncSavedData() {
        guard cloud.isSyncEnabled, !cloud.syncing, !syncRequested else { return }
        syncRequested = true
        Task {
            await syncNow()
            await refresh()
            syncRequested = false
        }
    }

    private func moveDate(by days: Int) {
        if let date = Calendar.current.date(byAdding: .day, value: days, to: selectedDate) {
            selectedDate = min(date, Calendar.current.startOfDay(for: Date()))
        }
    }

    private func score(_ value: Int?) -> String { value.map { "\($0) / 100" } ?? "—" }
}
