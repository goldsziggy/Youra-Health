import SwiftUI
import SwiftData
import Charts
import Combine
import UniformTypeIdentifiers

@MainActor final class PersonalDashboardModel: ObservableObject {
    @Published var days: [PersonalDay] = []
    @Published private(set) var live = PersonalLiveSnapshot()
    @Published var goals = PersonalGoals.load()
    @Published var preferences = PersonalPreferences.load()
    @Published var status = "Connect Apple Health and sync your ring to get started."
    @Published var refreshing = false
    @Published private(set) var refreshingRing = false
    @Published private(set) var ringSyncFailed = false
    @Published var lastRefresh: Date?
    @Published var archiveCount = 0
    @Published var importStatus = ""
    @Published private(set) var journal: [HabitEntry] = []
    @Published private(set) var insights = YouraInsightSnapshot()
    @Published var journalStatus = ""
    @Published private(set) var journalSaving = false
    @Published private(set) var dailyBriefStatus = ""
    private let journalStore = YouraJournalStore()
    private var journalLoaded = false
    private var insightRevision = 0
    let health = PersonalHealthReader()
    let cloud = YouraCloudSync()
    private var cache: PersonalCacheWorker?
    private var authorized = UserDefaults.standard.bool(forKey: "personal.health.connected")
    private var refreshPending = false
    private var ringResumePendingOnActivation = false
    private var scheduled: Task<Void, Never>?
    private var goalSyncTask: Task<Void, Never>?
    var isDemo: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--demo-dashboard")
        #else
        false
        #endif
    }
    func start(context: ModelContext) async {
        guard cache == nil else { return }
        let container = context.container
        cache = await Task.detached(priority: .utility) { PersonalCacheWorker(modelContainer: container) }.value
        if isDemo {
            preferences = PersonalPreferences()
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--demo-watch-sleep") { preferences.sleepInput = .watch }
            #endif
            days = DashboardDemo.days()
            journal = days.enumerated().flatMap { index, day in
                YouraHabit.allCases.map { HabitEntry(nightDate: day.date, habit: $0, answer: index % 3 == 0 ? .yes : .no) }
            }
            journalLoaded = true
            await prepareLive()
            status = "Demo · synthetic data. No HealthKit or ring connection; demo records are never saved."
            return
        }
        do { journal = try await journalStore.load(); journalLoaded = true }
        catch { journalStatus = "Your journal couldn’t be read. Existing files are preserved; saving is disabled until storage recovers." }
        do {
            let saved = try await cache!.load()
            days = saved.days
            archiveCount = saved.archiveCount
            lastRefresh = saved.refreshedAt
            await prepareLive()
            if !days.isEmpty { status = "Showing cached data. Refresh to read current permissions and samples." }
        } catch { status = "Could not read the local cache: \(error.localizedDescription)" }
        if authorized { health.observe() }
        health.onChange = { [weak self] in
            Task { @MainActor in self?.scheduleRefresh(healthUpdate: true) }
        }
    }
    private func scheduleRefresh(healthUpdate: Bool = false) {
        scheduled?.cancel()
        let delay = healthUpdate ? max(1, 30 - Date().timeIntervalSince(lastRefresh ?? .distantPast)) : 1
        scheduled = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            await self?.refresh()
        }
    }
    func connectHealth() async {
        guard !isDemo else { return }
        do {
            try await health.authorize()
            authorized = true
            UserDefaults.standard.set(true, forKey: "personal.health.connected")
            health.observe()
            await refresh()
        } catch { status = "Apple Health: \(error.localizedDescription)" }
    }
    func refresh(syncAfter: Bool = true) async {
        guard !isDemo else { return }
        guard !refreshing else { refreshPending = true; return }
        refreshing = true
        defer {
            refreshing = false
            if refreshPending { refreshPending = false; scheduleRefresh() }
        }
        let now = Date()
        let start = Calendar.current.date(byAdding: .day, value: -120, to: Calendar.current.startOfDay(for: now))!
        do {
            let reader = health, hasHealth = authorized, preferences = preferences, oldDays = days
            let result = try await Task.detached(priority: .utility) {
                let ring = Core.base()
                let snapshot = hasHealth ? try await reader.fetch(start: start, end: now) : PersonalHealthSnapshot()
                let archive = try PersonalArchive.loadValidated()
                let rebuilt = PersonalAssembler.build(ring: ring.error == nil ? ring : nil, health: snapshot, preferences: preferences, now: now, existingDays: oldDays)
                let rebuiltKeys = Set(rebuilt.compactMap(\.wakeDateKey))
                let previous = oldDays.filter { !rebuiltKeys.contains($0.wakeDateKey ?? PersonalAssembler.dayKey($0.date)) }.map { day -> PersonalDay in
                    var cached = day
                    // Archive rows are merged again from the durable original store below.
                    cached.archiveRecords = nil
                    cached.values = cached.values.filter { !$0.value.identity.hasPrefix("oura-account-export") }
                    if cached.night?.identity.hasPrefix("oura-account-export") == true { cached.night = nil }
                    return cached
                }
                let built = PersonalArchive.merge(previous + rebuilt, records: archive)
                return (days: built, ringError: ring.error, archiveEmpty: archive.isEmpty)
            }.value
            if result.ringError != nil && !authorized && result.archiveEmpty {
                status = "Sync your ring or connect Apple Health first. \(result.ringError ?? "")"
                return
            }
            let changed = try await cache?.persist(result.days) ?? true
            if changed { days = result.days }
            await prepareLive()
            lastRefresh = now
            if syncAfter { Task { await syncCloud() } }
            status = authorized ? "Updated. Missing values can mean no samples or read access unavailable; HealthKit does not disclose read denial." : (result.ringError == nil ? "Ring data updated. Connect Apple Health for Apple Watch metrics." : "Imported history updated. Live ring data is unavailable; connect Apple Health for Apple Watch metrics.")
        } catch { status = "Refresh failed; cached data retained. \(error.localizedDescription)" }
    }
    /// One refresh pipeline for launch, foreground ticks, pull-to-refresh and retry.
    /// Ring work finishes before aggregation and upload; overlapping ticks do nothing.
    func refreshFromRing(_ ring: RingSync, force: Bool = false, deferBusyOnActivation: Bool = false) async {
        guard !isDemo, !refreshingRing, WorkCoordinator.shared.available else { return }
        if ring.busy {
            // Only activation may defer a retry. A periodic tick that happens
            // during a manual attempt must not turn its failure into another try.
            if deferBusyOnActivation { ringResumePendingOnActivation = true }
            return
        }
        ringResumePendingOnActivation = false
        refreshingRing = true
        ringSyncFailed = false
        defer { refreshingRing = false }
        if ring.canSyncAutomatically(force: force) {
            let report = await ring.syncAutomaticallyIfNeeded(force: force)
            guard WorkCoordinator.shared.available else { return }
            ringSyncFailed = report == nil
            await refresh(syncAfter: false)
            if report != nil { await sendDailyBriefAfterOuraSync() }
        } else {
            await refresh(syncAfter: false)
        }
        await syncCloud()
    }

    /// A background transfer can still be running when the app becomes active.
    /// Its busy-to-idle transition refreshes saved data without another ring sync.
    func refreshAfterCompletedRing(_ ring: RingSync) async {
        guard !isDemo, !ring.busy, !refreshingRing, WorkCoordinator.shared.available else { return }
        if ringResumePendingOnActivation {
            ringResumePendingOnActivation = false
            if ring.hasIncompleteSync {
                // A shared background transfer may expire just after opening.
                // Resume once under the normal cooldown; this run cannot re-arm
                // the flag, even if its own attempt is interrupted again.
                await refreshFromRing(ring)
                return
            }
        }
        guard let completed = ring.lastSuccessfulSyncAt,
              lastRefresh.map({ $0 < completed }) ?? true else { return }
        if refreshing {
            // Existing aggregation may have read before the ring committed. Its
            // normal coalescing path runs once more and uploads the fresh result.
            refreshPending = true
            return
        }
        refreshingRing = true
        ringSyncFailed = false
        defer { refreshingRing = false }
        await refresh(syncAfter: false)
        await sendDailyBriefAfterOuraSync()
        await syncCloud()
    }

    func clearRingSyncFailure() { ringSyncFailed = false }

    func savePreferences() {
        Task { await prepareLive() }
        guard !isDemo else { return }
        preferences.save()
        scheduleRefresh()
    }
    func saveGoals() {
        guard !isDemo else { return }
        goals.save()
        goalSyncTask?.cancel()
        goalSyncTask = Task { [weak self] in
            guard let self else { return }
            guard await self.prepareLive() else { return }
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            await self.syncCloud()
        }
    }
    func syncCloud() async {
        await cloud.sync(days: days, live: live, goals: goals, preferences: preferences, isDemo: isDemo)
    }
    private var presentationRevision = 0
    @discardableResult
    private func prepareLive() async -> Bool {
        presentationRevision += 1
        let revision = presentationRevision
        let stored = days, preferences = preferences, goals = goals
        let snapshot = await Task.detached(priority: .utility) { PersonalLiveSnapshot.build(stored, preferences: preferences, goals: goals) }.value
        guard revision == presentationRevision else { return false }
        live = snapshot
        await prepareInsights()
        return revision == presentationRevision
    }
    private func prepareInsights() async {
        insightRevision += 1; let revision = insightRevision
        let days = live.days, entries = journal
        let built = await Task.detached(priority: .utility) { YouraInsights.build(days: days, entries: entries) }.value
        guard revision == insightRevision else { return }
        insights = built
    }
    func sendDailyBriefAfterOuraSync() async {
        guard !isDemo, UserDefaults.standard.bool(forKey: "youra.dailyBrief.enabled") else { return }
        let candidates = live.days.compactMap { day -> (Date, PersonalNight)? in
            let night = day.directRingNight ?? (day.night?.isDirectRing == true ? day.night : nil)
            guard let night, night.isDirectRing, YouraInsights.valid(night),
                  let wake = night.asleepEnd, wake <= Date(), Date().timeIntervalSince(wake) < 24 * 3600 else { return nil }
            return (day.date, night)
        }
        guard let (date, night) = candidates.max(by: { ($0.1.asleepEnd ?? .distantPast) < ($1.1.asleepEnd ?? .distantPast) }) else {
            dailyBriefStatus = "No complete direct Oura night is ready. No message was sent."
            UserDefaults.standard.set(dailyBriefStatus, forKey: "youra.dailyBrief.status")
            return
        }
        let server = UserDefaults.standard.string(forKey: "youra.hermes.url") ?? ""
        let token = HermesCredential.load() ?? ""
        do {
            let delivery = try await YouraDailyBriefClient().schedule(server: server, token: token, nightDate: date, night: night)
            dailyBriefStatus = "Oura night queued for \(delivery.formatted(date: .omitted, time: .shortened))."
        } catch {
            dailyBriefStatus = error.localizedDescription
        }
        UserDefaults.standard.set(dailyBriefStatus, forKey: "youra.dailyBrief.status")
    }
    func saveJournal(_ draft: VoiceJournalDraft) async -> Bool {
        guard journalLoaded, !journalSaving else { journalStatus = "Journal storage is unavailable or still saving. Try again shortly."; return false }
        journalSaving = true
        defer { journalSaving = false }
        var merged = journal.filter { !Calendar.current.isDate($0.nightDate, inSameDayAs: draft.nightDate) }
        merged += draft.entries.map { entry in var e = entry; e.nightDate = Calendar.current.startOfDay(for: draft.nightDate); return e }
        do {
            if !isDemo { try await journalStore.save(merged) }
            journal = merged; journalStatus = isDemo ? "Demo check-in confirmed for this session only." : "Check-in saved on this iPhone."
            await prepareInsights(); return true
        } catch { journalStatus = "Couldn’t save this check-in. Existing entries are unchanged. Try again."; return false }
    }
    func importArchive(_ urls: [URL]) async {
        guard !isDemo else { return }
        guard !refreshing else { importStatus = "Wait for the current refresh, then import again."; return }
        refreshing = true
        do {
            let result = try await Task.detached(priority: .utility) {
                let result = try PersonalArchive.read(urls)
                var records = Dictionary(try PersonalArchive.loadValidated().map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
                for record in result.records { records[record.id] = record }
                let saved = records.values.sorted { $0.id < $1.id }
                try PersonalArchive.save(saved)
                return (records: result.records.count, skipped: result.skipped, saved: saved.count)
            }.value
            archiveCount = result.saved
            let storageNote = cloud.isSyncEnabled
                ? "Imported history will sync to your configured private instance."
                : "Historical data stays on this iPhone."
            importStatus = "Imported \(result.records) records. \(result.skipped) undated rows skipped. \(storageNote)"
            refreshing = false
            await refresh()
        } catch {
            refreshing = false
            importStatus = "Import failed; previous history retained. \(error.localizedDescription)"
        }
    }
}

struct PersonalAppRoot: View {
    @State private var container: ModelContainer?
    @State private var error: String?
    var body: some View {
        Group {
            if let container { PersonalDashboard().modelContainer(container) }
            else if let error { ContentUnavailableView("Local storage unavailable", systemImage: "externaldrive.badge.exclamationmark", description: Text(error)) }
            else { PersonalLaunchView() }
        }.task {
            guard container == nil, error == nil else { return }
            do {
                container = try await Task.detached(priority: .userInitiated) {
                    try ModelContainer(for: PersonalCachedDay.self,
                        configurations: ModelConfiguration(cloudKitDatabase: .none))
                }.value
            } catch { self.error = error.localizedDescription }
        }
    }
}
struct PersonalDashboard: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = PersonalDashboardModel()
    @StateObject private var ring = RingSync.shared
    @StateObject private var foregroundSync = YouraForegroundSync()
    @State private var starting = true
    @State private var showingOpeningSync = false
    @State private var openingSyncFailed = false
    @State private var loadingPhase = "Loading saved data…"
    @State private var tab = 0
    var body: some View {
        TabView(selection: $tab) {
            PersonalOverview(model: model, ring: ring, openRing: { tab = 2 }, openSettings: { tab = 3 }).tabItem { Label("Today", systemImage: "heart.text.square") }.tag(0)
            PersonalTrends(model: model).tabItem { Label("Trends", systemImage: "chart.xyaxis.line") }.tag(1)
            Group {
                if model.isDemo {
                    YouraComparisonView(cloud: model.cloud, syncNow: {}, openSettings: {}, previewHistory: YouraComparisonDemo.history())
                } else {
                    YouraComparisonView(cloud: model.cloud, syncNow: { await model.syncCloud() }, openSettings: { tab = 3 })
                }
            }.tabItem { Label("Compare", systemImage: "person.2") }.tag(4)
            PersonalRing(model: model, ring: ring).tabItem { Label("Ring", systemImage: "circle.circle") }.tag(2)
            PersonalSettings(model: model).tabItem { Label("Settings", systemImage: "gearshape") }.tag(3)
        }
        .tint(YouraStyle.tint)
        .safeAreaInset(edge: .top, spacing: 0) {
            if !starting && (ring.busy || model.refreshingRing || model.ringSyncFailed || showingOpeningSync) {
                ringSyncBanner
            }
        }
        .accessibilityHidden(starting)
        .overlay {
            if starting {
                PersonalLaunchView(message: "Loading saved data…")
                    .accessibilityAddTraits(.isModal)
            }
        }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--preview-launch") { return }
            #endif
            await model.start(context: context)
            starting = false
            updateForegroundSync()
            #if DEBUG
            if model.isDemo && ProcessInfo.processInfo.arguments.contains("--preview-sleep-settings") { tab = 3 }
            if model.isDemo && ProcessInfo.processInfo.arguments.contains("--demo-compare") { tab = 4 }
            #endif
            #if DEBUG
            if model.isDemo && ProcessInfo.processInfo.arguments.contains("--preview-sync") {
                showingOpeningSync = true
                openingSyncFailed = ProcessInfo.processInfo.arguments.contains("--preview-sync-error")
                loadingPhase = openingSyncFailed ? "Your ring wasn’t found. Keep it nearby and check Bluetooth, then try again." : "Downloading ring history…"
                return
            }
            #endif
        }
        .onChange(of: scenePhase) { _, phase in
            updateForegroundSync()
            if phase == .background && !model.isDemo { YouraBackgroundRingSync.shared.scheduleIfEligible() }
        }
        .onChange(of: ring.lastSuccessfulSyncAt) { _, _ in model.clearRingSyncFailure() }
        .onChange(of: ring.busy) { _, busy in
            if !busy && scenePhase == .active && !starting && !model.refreshingRing {
                Task { await model.refreshAfterCompletedRing(ring) }
            }
        }
        .onDisappear { foregroundSync.stop() }
    }
    private func updateForegroundSync() {
        let model = model, ring = ring
        var activationTick = true
        foregroundSync.setActive(scenePhase == .active && !starting && !model.isDemo) { [weak model, weak ring] in
            guard let model, let ring else { return }
            let deferBusyOnActivation = activationTick
            activationTick = false
            await model.refreshFromRing(ring, deferBusyOnActivation: deferBusyOnActivation)
        }
    }
    private var ringSyncBanner: some View {
        let failed = !ring.busy && !model.refreshingRing && (model.ringSyncFailed || openingSyncFailed)
        let message = showingOpeningSync ? loadingPhase : ring.checkingBattery ? ring.batteryStatus
            : ring.busy && !ring.status.isEmpty ? ring.status
            : failed ? (ring.status.isEmpty ? "Ring sync could not finish. Saved data is still available." : ring.status)
            : "Updating your dashboard…"
        let title = failed ? "Sync needs attention" : ring.checkingBattery ? "Checking your ring"
            : ring.busy || showingOpeningSync ? "Syncing your ring" : "Updating your dashboard"
        return HStack(spacing: 12) {
            if !failed { ProgressView().controlSize(.small) }
            else { Image(systemName: "exclamationmark.circle").foregroundStyle(.orange) }
            Button { tab = 2 } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold))
                    Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain).accessibilityHint("Opens ring details; your saved dashboard stays available.")
            if failed {
                Button("Retry") {
                    if model.isDemo { openingSyncFailed = false }
                    else { Task { await model.refreshFromRing(ring, force: true) } }
                }.font(.subheadline.weight(.semibold)).disabled(ring.busy || model.refreshingRing)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.regularMaterial)
        .accessibilityIdentifier("ring-sync-banner")
    }

}
struct PersonalTrends: View {
    @ObservedObject var model: PersonalDashboardModel
    @State private var window = 30
    @State private var metric = PersonalMetric.hrv
    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { YouraPatternsView(model: model) } label: { Label("Your patterns", systemImage: "point.3.connected.trianglepath.dotted") }
                    NavigationLink { PersonalHistory(model: model, embedded: true) } label: { Label("Sleep & health history", systemImage: "calendar") }
                }
                Picker("Metric", selection: $metric) {
                    ForEach(PersonalMetric.allCases) { Text($0.title).tag($0) }
                }
                Picker("Window", selection: $window) { ForEach([7, 30, 90, 365, 0], id: \.self) { Text($0 == 0 ? "All" : "\($0)d").tag($0) } }.pickerStyle(.segmented)
                let cutoff = Calendar.current.date(byAdding: .day, value: -(window - 1), to: Calendar.current.startOfDay(for: Date()))!
                let days = model.live.days.filter { (window == 0 || $0.date >= cutoff) && $0.value(metric) != nil }
                if days.isEmpty { ContentUnavailableView("No data for this period", systemImage: "chart.xyaxis.line") }
                else {
                    Chart(days) { day in
                        if let value = day.value(metric) {
                            // Separate series prevents connecting RMSSD to SDNN or unlike sources.
                            LineMark(x: .value("Day", day.date), y: .value(metric.title, PersonalDisplay.number(value.value, metric: metric)))
                                .foregroundStyle(by: .value("Source / method", value.identity + " · " + (value.method ?? metric.title)))
                            PointMark(x: .value("Day", day.date), y: .value(metric.title, PersonalDisplay.number(value.value, metric: metric)))
                                .foregroundStyle(by: .value("Source / method", value.identity + " · " + (value.method ?? metric.title)))
                        }
                    }
                    .chartLegend(.hidden)
                    .chartYAxisLabel(PersonalDisplay.unit(metric))
                    .frame(height: 240)
                    ForEach(days.reversed()) { day in
                        if let value = day.value(metric) {
                            VStack(alignment: .leading) {
                                LabeledContent(day.date.formatted(date: .abbreviated, time: .omitted), value: PersonalDisplay.value(value.value, metric: metric))
                                Text([value.source.rawValue, value.method].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                                if metric.sleepMetric, let night = day.night { NavigationLink("Sleep detail") { PersonalSleepDetail(night: night) } }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Trends")
        }
    }
}
struct PersonalSleepDetail: View {
    let night: PersonalNight
    var body: some View {
        List {
            Section("\(night.source.rawValue) · one source for this night") {
                Text(night.provenance ?? "Apple Health sleep records").font(.caption).foregroundStyle(.secondary)
                LabeledContent("Sleep", value: night.hours.map { String(format: "%.1f h", $0) } ?? "Unavailable")
                LabeledContent("Window", value: "\(night.start.formatted(date: .omitted, time: .shortened))–\(night.end.formatted(date: .omitted, time: .shortened))")
                LabeledContent("Fell asleep", value: night.asleepStart?.formatted(date: .abbreviated, time: .shortened) ?? "Unavailable without stages")
                LabeledContent("Last sleep ended", value: night.asleepEnd?.formatted(date: .abbreviated, time: .shortened) ?? "Unavailable without stages")
                ForEach([PersonalMetric.timeInBed, .deepSleep, .remSleep, .lightSleep, .awake, .wakeAfterSleep, .efficiency, .latency, .awakenings, .restlessPeriods]) { metric in
                    LabeledContent(metric.title, value: PersonalDisplay.value(night.value(metric), metric: metric))
                }
                Text("Stage coverage \(Int(night.coverage * 100))%. Awakenings are contiguous recorded awake episodes between first and last sleep—not clinically measured arousals.").font(.caption).foregroundStyle(.secondary)
                if night.stages.isEmpty { Text("Sleep stages unavailable; time in bed is not counted as sleep.") }
                else {
                    Chart(Array(night.chartStages.enumerated()), id: \.offset) { _, stage in
                        BarMark(xStart: .value("Start", stage.start), xEnd: .value("End", stage.end), y: .value("Stage", stage.label))
                            .foregroundStyle(by: .value("Stage", stage.label))
                    }.chartXScale(domain: night.start...night.end).frame(height: 180)
                }
            }
            Section("When you woke during the night") {
                if night.awakeningSpans.isEmpty { Text(night.coverage >= 0.95 ? "No recorded awakenings." : "Not enough stage data to determine awakenings.") }
                ForEach(Array(night.awakeningSpans.enumerated()), id: \.offset) { _, span in
                    LabeledContent("\(span.start.formatted(date: .omitted, time: .shortened))–\(span.end.formatted(date: .omitted, time: .shortened))", value: String(format: "%.1f min", span.end.timeIntervalSince(span.start) / 60))
                }
            }
            Section("Overnight heart rate · \(night.source.rawValue)") {
                if night.heartRate.isEmpty { Text("No available overnight heart-rate samples.") }
                else {
                    Chart(Array(night.heartRate.enumerated()), id: \.offset) { _, point in
                        LineMark(x: .value("Time", point.time), y: .value("bpm", point.value))
                    }.chartXScale(domain: night.start...night.end).frame(height: 180)
                }
            }
        }.navigationTitle("Sleep detail")
    }
}
struct PersonalSettings: View {
    @ObservedObject var model: PersonalDashboardModel
    @State private var importing = false
    @Environment(\.dynamicTypeSize) private var textSize
    private var sleepPicker: some View {
        Picker("Sleep source", selection: Binding(get: { model.preferences.resolvedSleepInput }, set: { model.preferences.sleepInput = $0; model.savePreferences() })) {
            ForEach(PersonalSleepInput.allCases) { Text($0.rawValue).fixedSize(horizontal: false, vertical: true).tag($0) }
        }.tint(.primary)
    }
    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
            Form {
                Section("Youra") {
                    NavigationLink { YouraHermesSettings(onDailyBriefEnabled: { await model.sendDailyBriefAfterOuraSync() }) } label: { Label("AI & Messages", systemImage: "waveform") }
                }
                if model.isDemo {
                    Section("Instance sync") {
                        Label("Instance sync is off in Demo", systemImage: "person.2")
                            .foregroundStyle(.secondary)
                        Text("Demo mode never displays or uses your private sync settings.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    YouraCloudSettingsSection(cloud: model.cloud, syncNow: { await model.syncCloud() })
                }
                Section("Apple Health") {
                    Button("Connect or review Apple Health access") { Task { await model.connectHealth() } }.disabled(model.refreshing || model.isDemo)
                    Text("Read-only access. Apple Watch records appear through Apple Health; no separate Bluetooth pairing is needed. HealthKit does not disclose read denial.").font(.footnote).foregroundStyle(.secondary)
                }
                Section("Your score goals") {
                    Stepper("Sleep · \(model.goals.sleepHours.formatted()) h", value: Binding(get: { model.goals.sleepHours }, set: { model.goals.sleepHours = $0; model.saveGoals() }), in: 4...12, step: 0.25)
                    Stepper("Steps · \(Int(model.goals.steps).formatted())", value: Binding(get: { model.goals.steps }, set: { model.goals.steps = $0; model.saveGoals() }), in: 1_000...30_000, step: 500)
                    Stepper("Active energy · \(Int(model.goals.activeEnergy)) kcal", value: Binding(get: { model.goals.activeEnergy }, set: { model.goals.activeEnergy = $0; model.saveGoals() }), in: 100...1_500, step: 50)
                    Text("Editable preferences for our experimental scores—not medical recommendations or Oura algorithms. Goal-based Sleep and Activity use live measurements; exports only backfill History.").font(.footnote).foregroundStyle(.secondary)
                }.disabled(model.isDemo)
                Section("Oura historical data") {
                    Link("Request your free Oura account export", destination: URL(string: "https://membership.ouraring.com/data-export")!)
                    Text("Download the export, tap its ZIP in Files to unzip, then import the extracted folder or CSV/JSON files. Official scores, contributors, stress, resilience, naps and other exported fields are available in History. No Oura login is stored in this app.").font(.footnote)
                    Button("Import Oura export") { importing = true }.disabled(model.refreshing)
                    Text("\(model.archiveCount) archived records")
                    if !model.importStatus.isEmpty { Text(model.importStatus).font(.footnote) }
                }
                Section("Preferred source") {
                    if textSize.isAccessibilitySize { sleepPicker.pickerStyle(.inline) }
                    else { sleepPicker }
                    Text("Direct Oura uses only Bluetooth ring records, never Apple Health sleep. Missing or incomplete ring stages remain unavailable. Automatic fallback is opt-in.").font(.footnote)
                    ForEach([PersonalMetric.restingHR, .hrv, .steps, .energy, .respiratoryRate, .oxygen, .skinTemperature]) { metric in
                        Picker(metric.title, selection: Binding(get: { model.preferences.source(metric) }, set: { model.preferences.priorities[metric.rawValue] = $0; model.savePreferences() })) {
                            ForEach(PersonalSource.allCases) { Text($0.rawValue).tag($0) }
                        }
                    }
                    Text("Other measurements use one preferred source with fallback. Sleep follows the explicit mode above; stages are never combined across sources. Workouts use Apple Watch.").font(.footnote)
                    Text("Sleep-detail metrics follow the selected sleep source. Official Oura scores only come from an imported Oura export.").font(.footnote)
                }.id("sleep-source-settings")
                Section("Recovery weights") {
                    weight("Resting heart rate", path: \.rhrWeight)
                    weight("HRV", path: \.hrvWeight)
                    weight("Sleep duration", path: \.sleepWeight)
                    weight("Deep + REM duration", path: \.stagesWeight)
                    Text("Weights normalize automatically. Baselines use the preceding 30 calendar days and require 14 comparable measurements per component. HRV methods and device identities stay separate.").font(.footnote)
                }
                Section("Privacy") {
                    Text("Read-only Apple Health. Records stay on this iPhone unless you enable instance sync. Sync uploads saved daily measurements, sleep records and scores to your host, where everyone in that private instance can view them. There is no app account or iCloud synchronization.")
                    Text("Optional Hermes chats send only the text and context you review before Send. If enabled in AI & Messages, a daily iMessage sends only a complete direct Bluetooth Oura sleep summary to your configured Hermes server and existing Photon channel. Your server or model provider may retain submitted text and charge for processing. Microphone audio is never sent.").font(.footnote)
                    Text("Device backups may include local health files. Diagnostics and manual exports can contain health data.").font(.footnote).foregroundStyle(.secondary)
                }
            }.navigationTitle("Settings")
                .task {
                    #if DEBUG
                    if model.isDemo && ProcessInfo.processInfo.arguments.contains("--preview-sleep-settings") {
                        scroll.scrollTo("sleep-source-settings", anchor: .top)
                    }
                    #endif
                }
            }
                .fileImporter(isPresented: $importing, allowedContentTypes: [.folder, .commaSeparatedText, .json, .plainText], allowsMultipleSelection: true) { result in
                    switch result {
                    case .success(let urls): Task { await model.importArchive(urls) }
                    case .failure(let error): model.importStatus = error.localizedDescription
                    }
                }
        }
    }
    private func weight(_ name: String, path: WritableKeyPath<PersonalPreferences, Double>) -> some View {
        VStack(alignment: .leading) {
            Text("\(name) · \(Int(model.preferences[keyPath: path] * 100))")
            Slider(value: Binding(get: { model.preferences[keyPath: path] }, set: { model.preferences[keyPath: path] = $0; model.savePreferences() }), in: 0...1, step: 0.05)
        }
    }
}
struct PersonalRing: View {
    @ObservedObject var model: PersonalDashboardModel
    @ObservedObject var ring: RingSync
    @State private var key = Keychain.loadKey() ?? ""
    @State private var confirmPairing = false
    @AppStorage("ring.measurements.enable-hr") private var enableHR = false
    @AppStorage("ring.measurements.enable-spo2") private var enableSpO2 = false
    @AppStorage("ring.background-sync.enabled") private var backgroundSync = true
    @AppStorage("ring.generation") private var generation = RingGeneration.unknown.rawValue
    private var selectedGeneration: RingGeneration { RingGeneration(rawValue: generation) ?? .unknown }
    var body: some View {
        NavigationStack {
            Form {
                Section("Battery") {
                    Text(ring.connectionSummary).font(.headline)
                    LabeledContent("Bluetooth link", value: ring.connectionState.rawValue)
                    if let synced = ring.lastSuccessfulSyncAt {
                        LabeledContent("Last completed sync", value: synced.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                    }
                    if ring.checkingBattery { ProgressView("Refreshing battery…") }
                    if let percent = ring.batteryPercent {
                        Label("\(percent)%", systemImage: ring.batterySymbol).font(.title2)
                        ProgressView(value: Double(percent), total: 100).tint(percent <= 20 ? .orange : .teal)
                        if let time = ring.batteryReadAt { Text("Read from ring \(time.formatted(date: .abbreviated, time: .shortened))").font(.caption) }
                    } else { Text("Battery unavailable until the next successful battery read.") }
                    Button("Refresh battery") { Task { await ring.refreshBattery() } }.disabled(ring.busy || model.isDemo)
                    Text("The Bluetooth link is released after syncing, so an idle ring can show Not connected while its saved data is up to date. The ring keeps collecting measurements without a continuous phone connection. Battery readings include their actual read time.").font(.footnote).foregroundStyle(.secondary)
                    if !ring.batteryStatus.isEmpty { Text(ring.batteryStatus).font(.caption).foregroundStyle(.secondary) }
                    if ring.lastReport != nil && ring.lastReport?.batteryPercent == nil { Text("The latest sync succeeded, but the ring did not answer the battery request. Any displayed reading is older.").font(.caption) }
                }
                Section("Automatic sync") {
                    Toggle("Allow background ring refresh", isOn: $backgroundSync)
                        .onChange(of: backgroundSync) { _, enabled in YouraBackgroundRingSync.shared.setEnabled(enabled) }
                    Text("Youra checks the ring when you open the app and about every five minutes while it stays open. Background refresh is best effort: iOS chooses when to run it, and it may pause while protected data is locked or after you force-quit the app. There is no fixed background timer.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("A first sync can take longer while saved ring history is downloaded. You can keep using the dashboard during sync; interrupted transfers resume from their saved checkpoint.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Ring compatibility") {
                    Picker("Your ring model", selection: $generation) {
                        ForEach(RingGeneration.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    Text(selectedGeneration.supportNote).font(.footnote).foregroundStyle(.secondary)
                    Text("One active ring per installation. This is a manual model selection, not automatic hardware detection.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Connect your ring") {
                    Text("Close Oura and nRF Connect before syncing. Keep your ring nearby, preferably on its charger for the first sync.")
                    SecureField("Pairing key · 32 hex characters", text: $key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                    Text("Use the existing pairing key for your ring. A new random key will not authenticate an already-onboarded ring.").font(.footnote)
                    Button("Sync ring") {
                        Task {
                            if await ring.run(keyHex: key) != nil {
                                await model.refreshAfterCompletedRing(ring)
                            }
                        }
                    }.disabled(ring.busy || model.refreshing || !selectedGeneration.permitsDirectSync)
                    Button("Pair a factory-reset ring") {
                        confirmPairing = true
                    }
                    .disabled(ring.busy || model.refreshing || !selectedGeneration.permitsPairing)
                    .confirmationDialog("Pair this reset ring?", isPresented: $confirmPairing, titleVisibility: .visible) {
                        Button("Pair ring", role: .destructive) {
                            Task {
                                let newKey = await ring.pair()
                                key = newKey ?? Keychain.loadKey() ?? key
                                guard let newKey else { return }
                                // A successful pairing saves the only copy to this iPhone's
                                // device-only Keychain before returning.
                                if await ring.run(keyHex: newKey) != nil {
                                    await model.refreshAfterCompletedRing(ring)
                                }
                            }
                        }
                        Button("Cancel", role: .cancel) { }
                    } message: {
                        Text("This does not reset the ring. Pairing only works after you have synced and backed up in Oura, then factory-reset the ring in the Oura app. Unsynced ring data is erased by that reset. The new key is saved only in this iPhone's Keychain; keep a secure backup of it.")
                    }
                    if ring.busy { ProgressView() }
                    Text(ring.status).font(.footnote)
                }
                YouraRingSleepStatusSection(days: model.days, sleepInput: model.preferences.resolvedSleepInput, lastSync: ring.lastSuccessfulSyncAt)
                Section("Available data") {
                    Toggle("Enable automatic daytime heart rate on sync", isOn: $enableHR)
                    Toggle("Enable automatic blood oxygen on sync", isOn: $enableSpO2)
                    Text("Optional: these standard measurements may be off after a factory reset. Switch on, then Sync ring to request automatic mode. More measurement can reduce battery life. Switching off here stops sending the request; it does not disable a feature already enabled on the ring.").font(.footnote)
                    if !ring.measurementStatus.isEmpty { Text(ring.measurementStatus).font(.caption) }
                    Text("The Bluetooth protocol is independently implemented. Availability depends on firmware and enabled measurements; unverified or missing metrics stay unavailable.")
                    Text("Pairing never resets the ring. Factory reset must be done separately in the Oura app after syncing and backing up. A reset erases data still stored on the ring.").font(.footnote)
                }
            }.navigationTitle("Oura Ring").disabled(model.isDemo)
        }
    }
}
