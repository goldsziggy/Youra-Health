import SwiftUI

enum YouraCompareStyle {
    static let canvas = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.035, green: 0.065, blue: 0.10, alpha: 1) : UIColor(red: 0.97, green: 0.955, blue: 0.93, alpha: 1) })
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    static let ink = Color.primary
    static let muted = Color.secondary
    static let accent = YouraStyle.tint
    static let navy = Color(red: 0.055, green: 0.15, blue: 0.26)
    static func color(for id: UUID) -> Color {
        let colors: [Color] = [.cyan, .orange, .mint, .purple, .pink, .teal]
        let index = id.uuidString.utf8.reduce(0) { ($0 * 31 + Int($1)) % colors.count }
        return colors[index]
    }
    static func color(_ track: YouraComparisonGoalTrack) -> Color {
        switch track { case .sleep: return .cyan; case .steps: return .mint; case .energy: return .orange }
    }
    static func symbol(_ track: YouraComparisonGoalTrack) -> String {
        switch track { case .sleep: return "moon.fill"; case .steps: return "figure.walk"; case .energy: return "bolt.fill" }
    }
}

struct YouraComparisonView: View {
    @ObservedObject var cloud: YouraCloudSync
    let syncNow: () async -> Void
    let openSettings: () -> Void
    var previewHistory: YouraCloudHistory? = nil
    @State private var selectedDate = Calendar.current.startOfDay(for: Date())
    @State private var dayCount = 7
    @State private var followsToday = true
    @State private var selectedUsers: Set<UUID>?
    @State private var metric: YouraComparisonMetric = .sleepScore
    @State private var goalTrack: YouraComparisonGoalTrack = .sleep
    @State private var selectedNight: String?
    @State private var syncRequested = false
    @State private var isVisible = false
    @Environment(\.scenePhase) private var scenePhase

    private var isPreview: Bool { previewHistory != nil }
    private var dateKey: String { YouraCloudSync.dateKey(selectedDate) }
    private var startDate: Date { Calendar.current.date(byAdding: .day, value: 1 - dayCount * 2, to: selectedDate)! }
    private var requestIdentity: String { "\(cloud.configurationRevision)|\(dateKey)|\(dayCount)" }
    private var history: YouraCloudHistory? {
        if let previewHistory { return previewHistory }
        guard cloud.history?.fromDate == YouraCloudSync.dateKey(startDate), cloud.history?.toDate == dateKey else { return nil }
        return cloud.history
    }
    private var insights: YouraComparisonInsights? {
        history.map { YouraComparisonInsights(history: $0, endDate: dateKey, dayCount: dayCount, selectedUserIDs: selectedUsers) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if !isPreview && !cloud.isConfigured {
                    ContentUnavailableView {
                        Label("Your circle starts here", systemImage: "person.2.circle")
                    } description: {
                        Text("Connect your private server to share goals, compare trends, and celebrate progress together.")
                    } actions: { Button("Set up instance sync", action: openSettings).buttonStyle(.borderedProminent) }
                } else { dashboard }
            }
            .navigationTitle("Compare")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if isPreview { Text("Demo").font(.caption.bold()).foregroundStyle(.secondary).fixedSize() }
                    else { Button("Server settings", systemImage: "gearshape", action: openSettings) }
                }
            }
            .task(id: requestIdentity) { selectedNight = nil; await refresh() }
            .onChange(of: cloud.configurationRevision) { _, _ in selectedUsers = nil }
            .onChange(of: cloud.lastSync) { _, _ in
                if isVisible && !syncRequested { Task { await refresh() } }
            }
            .onAppear { isVisible = true }
            .onDisappear { isVisible = false }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active && isVisible && !cloud.loadingHistory && !syncRequested { Task { await refresh() } }
            }
        }
        .tint(YouraCompareStyle.accent)
    }

    private var dashboard: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                controls
                if isPreview {
                    Label("Sample data · no server connection", systemImage: "sparkles")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !isPreview, let error = cloud.historyError {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Couldn’t refresh shared data", systemImage: "wifi.exclamationmark").font(.headline)
                        Text(error).font(.footnote)
                        if history != nil { Text("Showing the last loaded snapshot.").font(.caption) }
                        Button("Try again") { Task { await refresh() } }.disabled(cloud.loadingHistory)
                    }.compareCard()
                }
                if !isPreview && cloud.loadingHistory && history == nil {
                    ProgressView("Loading shared progress…").frame(maxWidth: .infinity, minHeight: 180)
                }
                if let insights {
                    if insights.users.isEmpty {
                        ContentUnavailableView("No shared users yet", systemImage: "person.2", description: Text("Sync each phone to the same host to start your circle."))
                    } else {
                        hero(insights)
                        sharedWins(insights)
                        trends(insights)
                        duration(insights)
                        goalMap(insights)
                        standings(insights)
                        explore(insights)
                    }
                }
                syncCard
                Text("Scores are Youra’s independent estimates. Goals are personal; recovery and heart measurements are context, not competitions. Missing data never counts as zero. Nights use each person’s local wake date.")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 16).padding(.bottom, 24)
        }
        .background(YouraCompareStyle.canvas)
        .refreshable { await refresh() }
        .accessibilityIdentifier("comparison-dashboard")
    }

    private var controls: some View {
        VStack(spacing: 12) {
            Picker("Comparison period", selection: $dayCount) {
                ForEach([7, 14, 30], id: \.self) { Text("\($0) days").tag($0) }
            }.pickerStyle(.segmented)
            DatePicker("Ending", selection: Binding(get: { selectedDate }, set: { selectedDate = $0; followsToday = Calendar.current.isDateInToday($0) }), in: ...Date(), displayedComponents: .date)
                .font(.subheadline).accessibilityIdentifier("comparison-date")
            if let history, history.users.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(history.users) { entry in
                            let included = selectedUsers?.contains(entry.id) ?? true
                            Button {
                                var ids = selectedUsers ?? Set(history.users.map(\.id))
                                if included { if ids.count > 1 { ids.remove(entry.id) } } else { ids.insert(entry.id) }
                                selectedUsers = ids
                            } label: {
                                Label(entry.user.name, systemImage: included ? "checkmark.circle.fill" : "circle")
                                    .font(.subheadline.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 9)
                                    .background(included ? YouraCompareStyle.accent.opacity(0.14) : Color.secondary.opacity(0.08), in: Capsule())
                            }.buttonStyle(.plain).accessibilityValue(included ? "Included" : "Excluded")
                        }
                    }
                }
            }
        }
    }

    private func hero(_ insights: YouraComparisonInsights) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Small wins, together").font(.title2.bold())
                    Text("Your goals. Your pace. Your circle.").font(.subheadline).foregroundStyle(.white.opacity(0.75))
                }
                Spacer(minLength: 4)
                Image(systemName: "moon.stars.fill").font(.title).foregroundStyle(.orange)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), spacing: 20)], spacing: 24) {
                ForEach(insights.users) { person in
                    NavigationLink { YouraComparisonPersonDetail(person: person, insights: insights) } label: {
                        VStack(spacing: 8) {
                            YouraGoalRings(person: person)
                            Text(person.user.name).font(.headline).lineLimit(2)
                            Label("\(person.totalStars) stars", systemImage: "star.fill").font(.caption.bold()).foregroundStyle(.orange)
                            if person.tracks.contains(where: { $0.averageProgress == nil }) {
                                Text(person.tracks.filter { $0.averageProgress == nil }.map { $0.track.title }.joined(separator: ", ") + " not recorded")
                                    .font(.caption2).foregroundStyle(.white.opacity(0.75))
                            }
                        }.frame(maxWidth: .infinity)
                    }.buttonStyle(.plain)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 90))], spacing: 8) {
                ForEach(YouraComparisonGoalTrack.allCases) { track in
                    Label(track.title, systemImage: YouraCompareStyle.symbol(track))
                        .foregroundStyle(YouraCompareStyle.color(track)).font(.caption.bold())
                }
            }.frame(maxWidth: .infinity)
            Text("Goal score averages recorded progress toward your goals, capped at 100. Tap a person for rewards and coverage.")
                .font(.caption).foregroundStyle(.white.opacity(0.75))
        }
        .padding(20).foregroundStyle(.white)
        .background(LinearGradient(colors: [YouraCompareStyle.navy, Color(red: 0.08, green: 0.23, blue: 0.39)], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 25))
    }

    private func sharedWins(_ insights: YouraComparisonInsights) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(insights.users.count > 1 ? "Wins together" : "Your wins").font(.headline)
            ForEach(YouraComparisonGoalTrack.allCases) { track in
                let total = insights.users.reduce(0) { $0 + $1.track(track).goalDays }
                HStack(spacing: 12) {
                    Image(systemName: YouraCompareStyle.symbol(track)).font(.title3).foregroundStyle(YouraCompareStyle.color(track)).frame(width: 30)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(total) \(track.title.lowercased()) goals").font(.subheadline.bold())
                        if insights.users.count > 1 {
                            Text("\(insights.teamGoalDays(for: track)) \(insights.teamGoalDays(for: track) == 1 ? "day" : "days") everyone met their own goal").font(.caption).foregroundStyle(.secondary)
                        } else { Text("One star per completed goal").font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Image(systemName: "star.circle.fill").foregroundStyle(total > 0 ? .orange : .secondary)
                }
            }
        }.compareCard()
    }

    private func trends(_ insights: YouraComparisonInsights) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            detailLink("Score trends", metric: metric, insights: insights)
            Picker("Score", selection: $metric) {
                Text("Goals").tag(YouraComparisonMetric.goalScore)
                Text("Sleep").tag(YouraComparisonMetric.sleepScore)
                Text("Activity").tag(YouraComparisonMetric.activityScore)
                Text("Recovery").tag(YouraComparisonMetric.recoveryScore)
            }.pickerStyle(.segmented)
            YouraComparisonTrendChart(insights: insights, metric: metric, selectedDate: $selectedNight)
            selectedNightLink(insights)
        }.compareCard()
    }

    private func duration(_ insights: YouraComparisonInsights) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            detailLink("Sleep & your goals", metric: .sleepHours, insights: insights)
            YouraComparisonDurationChart(insights: insights, selectedDate: $selectedNight)
            selectedNightLink(insights)
        }.compareCard()
    }

    private func goalMap(_ insights: YouraComparisonInsights) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Goal map").font(.headline)
            Picker("Goal track", selection: $goalTrack) {
                ForEach(YouraComparisonGoalTrack.allCases) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented)
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Text("Day").frame(width: 80, alignment: .leading)
                        ForEach(insights.dateKeys, id: \.self) { key in Text(String(key.suffix(2))).frame(width: 32) }
                    }.font(.caption).foregroundStyle(.secondary)
                    ForEach(insights.users) { person in
                        HStack(spacing: 10) {
                            Text(person.user.name).font(.caption.bold()).frame(width: 80, alignment: .leading).lineLimit(2)
                            ForEach(insights.dateKeys, id: \.self) { key in
                                let progress = person.days.first { $0.date == key }.flatMap { goalTrack.progress(in: $0) }
                                NavigationLink { YouraComparisonNightDetail(insights: insights, dateKey: key) } label: {
                                    Image(systemName: progress == nil ? "minus" : progress! >= 100 ? "star.fill" : "circle")
                                        .foregroundStyle(progress == nil ? Color.secondary : YouraCompareStyle.color(for: person.id))
                                        .frame(width: 32, height: 36)
                                }.accessibilityLabel("\(person.user.name), \(key), \(goalTrack.title), \(progress == nil ? "not recorded" : progress! >= 100 ? "goal met" : "below goal")")
                            }
                        }
                    }
                }
            }
            Text("★ goal met  ·  ○ below goal  ·  — not recorded\nTap a day to see the measurements and goals.").font(.caption).foregroundStyle(.secondary)
        }.compareCard()
    }

    private func standings(_ insights: YouraComparisonInsights) -> some View {
        let standings = insights.leaderboard(for: goalTrack)
        return VStack(alignment: .leading, spacing: 12) {
            Text("\(goalTrack.title) friendly standings").font(.headline)
            if standings.isEmpty {
                Text("Choose at least two people with three shared days of \(goalTrack.title.lowercased()) measurements and goals to compare fairly.").font(.subheadline).foregroundStyle(.secondary)
            } else {
                ForEach(standings) { standing in
                    HStack {
                        Text("\(standing.rank)").font(.headline).frame(width: 28)
                        Text(standing.person.user.name)
                        Spacer()
                        Text("\(standing.goalDays) / \(standing.matchedDays) goals").font(.subheadline.bold())
                    }
                }
                Text("Only dates with recorded goals and measurements for everyone count. Ties share a rank.").font(.caption).foregroundStyle(.secondary)
            }
        }.compareCard()
    }

    private func explore(_ insights: YouraComparisonInsights) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Explore your data").font(.headline)
            ForEach([YouraComparisonMetric.steps, .energy, .efficiency, .restingHR, .hrv]) { item in
                detailLink(item.title, metric: item, insights: insights)
                if item != .hrv { Divider() }
            }
        }.compareCard()
    }

    private var syncCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isPreview {
                Label("Demo records never upload", systemImage: "lock.shield").font(.footnote)
            } else {
                Button {
                    guard !syncRequested else { return }
                    syncRequested = true
                    Task { await syncNow(); await refresh(); syncRequested = false }
                } label: {
                    HStack {
                        if syncRequested || cloud.syncing { ProgressView() }
                        Label(syncRequested || cloud.syncing ? "Syncing…" : "Sync now", systemImage: "arrow.triangle.2.circlepath")
                    }.frame(maxWidth: .infinity).padding(.vertical, 7)
                }.buttonStyle(.borderedProminent)
                    .disabled(syncRequested || cloud.syncing || !cloud.isSyncEnabled)
                    .accessibilityIdentifier("comparison-sync-now")
                if !cloud.isSyncEnabled { Text("Sync is off. Enable it in server settings.").font(.caption) }
                if !cloud.status.isEmpty { Text(cloud.status).font(.caption).foregroundStyle(.secondary) }
                if let lastSync = cloud.lastSync { Text("Last synced \(lastSync.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detailLink(_ title: String, metric: YouraComparisonMetric, insights: YouraComparisonInsights) -> some View {
        NavigationLink { YouraComparisonMetricDetail(insights: insights, metric: metric) } label: {
            HStack { Text(title).font(.headline); Spacer(); Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary) }
                .foregroundStyle(YouraCompareStyle.ink)
        }.buttonStyle(.plain)
    }
    @ViewBuilder private func selectedNightLink(_ insights: YouraComparisonInsights) -> some View {
        if let selectedNight {
            NavigationLink { YouraComparisonNightDetail(insights: insights, dateKey: selectedNight) } label: {
                Label("Explore \(selectedNight)", systemImage: "arrow.up.right.circle")
            }.font(.subheadline)
        } else { Text("Touch the chart to select a day.").font(.caption).foregroundStyle(.secondary) }
    }
    private func refresh() async {
        guard !isPreview && cloud.isConfigured else { return }
        if followsToday { selectedDate = Calendar.current.startOfDay(for: Date()) }
        await cloud.loadHistory(from: startDate, to: selectedDate)
    }
}

struct YouraGoalRings: View {
    let person: YouraComparisonPerson
    var body: some View {
        ZStack {
            ForEach(Array(YouraComparisonGoalTrack.allCases.enumerated()), id: \.element) { index, track in
                if let progress = person.track(track).averageProgress {
                    Circle().stroke(.white.opacity(0.13), lineWidth: 8).padding(CGFloat(index) * 13)
                    Circle().trim(from: 0, to: progress / 100)
                        .stroke(YouraCompareStyle.color(track), style: StrokeStyle(lineWidth: 8, lineCap: .round))
                        .rotationEffect(.degrees(-90)).padding(CGFloat(index) * 13)
                } else {
                    Circle().stroke(.white.opacity(0.3), style: StrokeStyle(lineWidth: 5, dash: [2, 5])).padding(CGFloat(index) * 13)
                }
            }
            VStack(spacing: 0) {
                Text(person.goalScore.map { $0.formatted(.number.precision(.fractionLength(0))) } ?? "—").font(.system(size: 30, weight: .bold, design: .rounded))
                Text("goal score").font(.system(size: 10, weight: .medium))
            }
        }.frame(width: 128, height: 128).padding(5)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(person.user.name), goal score \(YouraComparisonMetric.goalScore.formatted(person.goalScore))")
            .accessibilityValue(person.tracks.map { "\($0.track.title) \($0.averageProgress.map { Int($0).description } ?? "not recorded") percent" }.joined(separator: ", "))
    }
}

private struct YouraComparisonPersonDetail: View {
    let person: YouraComparisonPerson
    let insights: YouraComparisonInsights
    @Environment(\.dynamicTypeSize) private var textSize
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                (textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 18)) : AnyLayout(HStackLayout(spacing: 22))) {
                    YouraGoalRings(person: person)
                    VStack(alignment: .leading, spacing: 8) {
                        Label("\(person.totalStars) stars", systemImage: "star.fill").font(.title2.bold()).foregroundStyle(.orange)
                        Text("\(insights.dateKeys.count)-day progress").font(.subheadline)
                        Text("\(insights.fromDate) – \(insights.toDate)").font(.caption)
                    }
                }.padding(20).foregroundStyle(.white).frame(maxWidth: .infinity).background(YouraCompareStyle.navy, in: RoundedRectangle(cornerRadius: 22))
                ForEach(person.tracks) { progress in
                    VStack(alignment: .leading, spacing: 12) {
                        Label(progress.track.title, systemImage: YouraCompareStyle.symbol(progress.track)).font(.headline)
                        Text("\(progress.goalDays) goals met · \(progress.eligibleDays) recorded days").font(.subheadline)
                        if let average = progress.averageProgress {
                            ProgressView(value: average / 100).tint(YouraCompareStyle.color(progress.track))
                            Text("Average progress: \(Int(average.rounded()))%").font(.caption).foregroundStyle(.secondary)
                        } else { Text("Not recorded · a measurement and personal goal are needed").font(.caption).foregroundStyle(.secondary) }
                        Text("Best run in this period: \(progress.bestRun) days").font(.caption).foregroundStyle(.secondary)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 70))], spacing: 12) {
                            ForEach(progress.milestones) { milestone in
                                VStack(spacing: 5) {
                                    Image(systemName: milestone.unlocked ? "star.circle.fill" : "star.circle").font(.title).foregroundStyle(milestone.unlocked ? .orange : .secondary)
                                    Text("\(milestone.target) \(milestone.target == 1 ? "goal" : "goals")").font(.caption2)
                                }.frame(maxWidth: .infinity).accessibilityLabel("\(milestone.target) \(progress.track.title) goals, \(milestone.unlocked ? "earned" : "not yet earned")")
                            }
                        }
                        NavigationLink("Explore \(progress.track.title.lowercased()) measurements") { YouraComparisonMetricDetail(insights: insights, metric: progress.track.metric) }
                            .font(.subheadline)
                    }.compareCard()
                }
                Text("How it works").font(.headline)
                Text("Each recorded sleep, step, or energy goal contributes 0–100% progress. Goal score is the average of those available observations. One star is earned for each goal met; going over a goal earns no extra stars. Missing measurements or goals are excluded, so coverage can differ between people. These rewards belong to the selected period, not a lifetime total. Recovery earns no stars.")
                    .font(.footnote).foregroundStyle(.secondary)
            }.padding(16)
        }.background(YouraCompareStyle.canvas).navigationTitle(person.user.name).navigationBarTitleDisplayMode(.inline)
    }
}

private extension View {
    func compareCard() -> some View {
        padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(YouraCompareStyle.card, in: RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(.primary.opacity(0.055), lineWidth: 1))
    }
}
