import SwiftUI
import Charts

/// A dated, selectable trend. A missing observation starts a new line segment.
struct YouraComparisonTrendChart: View {
    let insights: YouraComparisonInsights
    let metric: YouraComparisonMetric
    @Binding var selectedDate: String?
    var height: CGFloat = 200
    @State private var selectedIndex: Double?

    private var points: [ComparisonChartPoint] {
        ComparisonChartPoint.trend(insights: insights, metric: metric)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if metric == .hrv && !insights.hrvComparisonAvailable {
                chartMessage(insights.hrvComparisonNote, symbol: "waveform.path.ecg")
            } else if points.isEmpty {
                chartMessage("No shared \(metric.title.lowercased()) values in this period.", symbol: "chart.xyaxis.line")
            } else {
                plot
                ComparisonChartLegend(people: insights.users)
            }
        }
        .onChange(of: selectedIndex) { _, value in
            guard let value, value.isFinite else { return }
            let index = Int(value.rounded())
            guard insights.dateKeys.indices.contains(index) else { return }
            selectedDate = insights.dateKeys[index]
        }
    }

    private var plot: some View {
        Chart {
            ForEach(points) { point in
                LineMark(x: .value("Wake date", point.index), y: .value(metric.title, point.value),
                         series: .value("Recorded run", point.segment))
                    .foregroundStyle(YouraCompareStyle.color(for: point.userID))
                    .lineStyle(StrokeStyle(lineWidth: 2.5, dash: point.personIndex.isMultiple(of: 2) ? [] : [5, 3]))
                    .interpolationMethod(.linear)
                    .accessibilityHidden(true)
                PointMark(x: .value("Wake date", point.index), y: .value(metric.title, point.value))
                    .foregroundStyle(YouraCompareStyle.color(for: point.userID))
                    .symbol(point.personIndex.isMultiple(of: 2) ? .circle : .diamond)
                    .symbolSize(selectedDate == point.dateKey ? 65 : 23)
                    .accessibilityLabel("\(point.name), \(ComparisonChartDate.long(point.dateKey))")
                    .accessibilityValue(metric.formatted(point.value))
            }
            if let selectedDate, let index = insights.dateKeys.firstIndex(of: selectedDate) {
                RuleMark(x: .value("Selected night", Double(index)))
                    .foregroundStyle(.secondary.opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .accessibilityHidden(true)
            }
        }
        .chartXScale(domain: ComparisonChartDate.domain(insights.dateKeys))
        .chartYScale(domain: ComparisonChartPoint.yDomain(points: points, metric: metric))
        .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) }
        .chartYAxisLabel(metric.unit, position: .leading)
        .chartXAxis {
            AxisMarks(values: ComparisonChartDate.ticks(insights.dateKeys)) { value in
                AxisGridLine().foregroundStyle(.secondary.opacity(0.1))
                AxisValueLabel {
                    if let number = value.as(Double.self),
                       insights.dateKeys.indices.contains(Int(number.rounded())) {
                        Text(ComparisonChartDate.short(insights.dateKeys[Int(number.rounded())]))
                            .font(.caption2)
                    }
                }
            }
        }
        .chartLegend(.hidden)
        .chartXSelection(value: $selectedIndex)
        .frame(height: height)
        .accessibilityLabel("\(metric.title) by wake-up date. Missing nights are gaps.")
    }

    private func chartMessage(_ text: String, symbol: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.secondary)
            Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: height)
    }
}

/// Actual daily duration bars with each person's recorded goal for that date.
struct YouraComparisonDurationChart: View {
    let insights: YouraComparisonInsights
    @Binding var selectedDate: String?
    var height: CGFloat = 180
    @State private var selectedIndex: Double?

    private var points: [ComparisonChartPoint] {
        ComparisonChartPoint.trend(insights: insights, metric: .sleepHours)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if points.isEmpty {
                Label("Sleep duration appears after a night is shared.", systemImage: "bed.double")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: height)
            } else {
                plot
                ComparisonChartLegend(people: insights.users)
                Text("Bars show sleep. Short lines mark each person’s goal for that night.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onChange(of: selectedIndex) { _, value in
            guard let value, value.isFinite else { return }
            let index = Int(value.rounded())
            guard insights.dateKeys.indices.contains(index) else { return }
            selectedDate = insights.dateKeys[index]
        }
    }

    private var plot: some View {
        Chart {
            ForEach(points) { point in
                durationMarks(for: point)
            }
            if let selectedDate, let index = insights.dateKeys.firstIndex(of: selectedDate) {
                RuleMark(x: .value("Selected night", Double(index)))
                    .foregroundStyle(.secondary.opacity(0.3))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .accessibilityHidden(true)
            }
        }
        .chartXScale(domain: ComparisonChartDate.domain(insights.dateKeys))
        .chartYScale(domain: yDomain)
        .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) }
        .chartYAxisLabel("hours", position: .leading)
        .chartXAxis {
            AxisMarks(values: ComparisonChartDate.ticks(insights.dateKeys)) { value in
                AxisValueLabel {
                    if let number = value.as(Double.self),
                       insights.dateKeys.indices.contains(Int(number.rounded())) {
                        Text(ComparisonChartDate.short(insights.dateKeys[Int(number.rounded())]))
                            .font(.caption2)
                    }
                }
            }
        }
        .chartLegend(.hidden)
        .chartXSelection(value: $selectedIndex)
        .frame(height: height)
        .accessibilityLabel("Sleep duration and personal goals by wake-up date")
    }

    private var yDomain: ClosedRange<Double> {
        let maximum = points.flatMap { [$0.value, $0.goal ?? 0] }.max() ?? 8
        return 0...max(1, maximum * 1.1)
    }

    @ChartContentBuilder
    private func durationMarks(for point: ComparisonChartPoint) -> some ChartContent {
        let count = Double(max(1, insights.users.count))
        let offset = ((Double(point.personIndex) + 0.5) / count - 0.5) * 0.76
        let center = point.index + offset
        let halfWidth = 0.30 / count
        RectangleMark(xStart: .value("Wake date", center - halfWidth),
                      xEnd: .value("Wake date", center + halfWidth),
                      yStart: .value("Hours", 0.0), yEnd: .value("Hours", point.value))
            .foregroundStyle(YouraCompareStyle.color(for: point.userID).opacity(selectedDate == point.dateKey ? 1 : 0.75))
            .cornerRadius(3)
            .accessibilityLabel("\(point.name), \(ComparisonChartDate.long(point.dateKey))")
            .accessibilityValue("\(YouraComparisonMetric.sleepHours.formatted(point.value)); goal \(YouraComparisonMetric.sleepHours.formatted(point.goal))")
        if let goal = point.goal {
            RuleMark(xStart: .value("Goal start", center - halfWidth - 0.015),
                     xEnd: .value("Goal end", center + halfWidth + 0.015), y: .value("Sleep goal", goal))
                .foregroundStyle(Color.primary.opacity(0.7))
                .lineStyle(StrokeStyle(lineWidth: 2))
                .accessibilityHidden(true)
        }
    }
}

/// Push this from a metric card; it uses the parent NavigationStack.
struct YouraComparisonMetricDetail: View {
    let insights: YouraComparisonInsights
    let metric: YouraComparisonMetric
    @State private var selectedDate: String?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var selectedKey: String { selectedDate ?? insights.toDate }
    private var valueRowLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(ComparisonChartDate.long(insights.fromDate)) – \(ComparisonChartDate.long(insights.toDate))")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text("Drag across the graph or choose a date below.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 16) {
                    if metric == .sleepHours {
                        YouraComparisonDurationChart(insights: insights, selectedDate: $selectedDate, height: 260)
                    } else {
                        YouraComparisonTrendChart(insights: insights, metric: metric, selectedDate: $selectedDate, height: 260)
                    }
                    if metric == .hrv {
                        Text(insights.hrvComparisonNote).font(.caption).foregroundStyle(.secondary)
                    }
                    if metric == .goalScore {
                        Text("Each graph point averages that day’s available sleep, steps and energy goals. The period average weights every goal observation equally: one recorded goal on one date. A day with three available goals contributes three observations; a day with one contributes one. Every goal is capped at 100, and unavailable goals are excluded.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.comparisonDetailCard()

                VStack(alignment: .leading, spacing: 14) {
                    Text("Period averages").font(.headline)
                    ForEach(insights.users) { person in
                        VStack(alignment: .leading, spacing: 7) {
                            valueRowLayout {
                                ComparisonPersonLabel(person: person)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(metric.formatted(person.average(metric)))
                                    .font(.title3.weight(.semibold)).monospacedDigit()
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text(coverage(for: person))
                                .font(.caption).foregroundStyle(.secondary)
                            if let delta = person.delta(metric) {
                                Text("\(ComparisonChartDate.delta(delta, metric: metric)) versus the previous \(insights.dateKeys.count) days (\(previousCoverage(for: person))).")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text("Previous-period change is unavailable.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if person.id != insights.users.last?.id { Divider() }
                    }
                }.comparisonDetailCard()

                VStack(alignment: .leading, spacing: 14) {
                    Text("Explore a day").font(.headline)
                    ComparisonNightPicker(keys: insights.dateKeys, selectedDate: $selectedDate)
                    ForEach(insights.users) { person in
                        let day = person.days.first { $0.date == selectedKey }
                        valueRowLayout {
                            ComparisonPersonLabel(person: person)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            VStack(alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing, spacing: 4) {
                                Text(metric.formatted(day.flatMap { metric.value(in: $0) }))
                                    .font(.headline).monospacedDigit()
                                    .fixedSize(horizontal: false, vertical: true)
                                if metric == .hrv, let method = day?.hrvMethod {
                                    Text(method).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }.accessibilityElement(children: .combine)
                    }
                    NavigationLink {
                        YouraComparisonNightDetail(insights: insights, dateKey: selectedKey)
                    } label: {
                        Label("All details for this day", systemImage: "arrow.up.right.square")
                            .font(.subheadline.weight(.semibold))
                    }
                }.comparisonDetailCard()
                Text("Nights use each person’s recorded wake-up date. Missing values stay unavailable. Youra scores use personal goals and baselines; they are not official Oura scores.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(20)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(metric.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if selectedDate == nil { selectedDate = insights.toDate } }
    }

    private func coverage(for person: YouraComparisonPerson) -> String {
        if metric == .goalScore {
            return "\(person.goalObservationCount) goal observations across \(person.metricCount(metric)) of \(insights.dateKeys.count) days"
        }
        return "\(person.metricCount(metric)) of \(insights.dateKeys.count) \(metric == .hrv ? "comparable" : "recorded") days"
    }

    private func previousCoverage(for person: YouraComparisonPerson) -> String {
        if metric == .goalScore {
            let count = person.previousDays.reduce(0) { total, day in
                total + YouraComparisonGoalTrack.allCases.filter { $0.progress(in: day) != nil }.count
            }
            return "\(count) goal observations"
        }
        return "\(person.previousDays.compactMap { metric.value(in: $0) }.count) values"
    }
}

struct YouraComparisonNightDetail: View {
    let insights: YouraComparisonInsights
    let dateKey: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Wake-up date · \(ComparisonChartDate.long(dateKey))")
                    .font(.subheadline).foregroundStyle(.secondary)
                ForEach(insights.users) { person in
                    VStack(alignment: .leading, spacing: 15) {
                        ComparisonPersonLabel(person: person).font(.title3.weight(.semibold))
                        if let day = person.days.first(where: { $0.date == dateKey }), day.hasSharedSummary {
                            ForEach(YouraComparisonGoalTrack.allCases) { track in
                                VStack(alignment: .leading, spacing: 5) {
                                    LabeledContent("\(track.title) goal", value: track.metric.formatted(track.goal(in: day)))
                                    if let progress = track.progress(in: day) {
                                        Label(progress >= 100 ? "Goal met · 1 star" : "\(Int(progress.rounded()))% of personal goal",
                                              systemImage: progress >= 100 ? "star.fill" : track.symbolName)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(YouraCompareStyle.color(for: person.id))
                                    } else {
                                        Text("Goal or measurement not shared").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Divider()
                            ForEach(YouraComparisonMetric.allCases.filter { $0 != .goalProgress }) { metric in
                                LabeledContent(metric.title, value: metric.formatted(metric.value(in: day)))
                                    .monospacedDigit()
                            }
                            Divider()
                            LabeledContent("Sleep source", value: day.sleepSource?.isEmpty == false ? day.sleepSource! : "Not shared")
                            if day.hrv != nil { LabeledContent("HRV method", value: day.hrvMethod?.isEmpty == false ? day.hrvMethod! : "Unknown") }
                            LabeledContent("Time zone", value: person.user.timeZone)
                            Text("Score formula: \(day.scoreVersion)").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Label("No measurements shared for this date", systemImage: "moon.zzz")
                                .foregroundStyle(.secondary)
                            Text("This is missing data, not a score of zero.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.comparisonDetailCard()
                }
                Text("Earn one star per recorded goal met: sleep, steps and active energy. Each track awards at most one star a day. Heart rate and HRV do not earn stars.")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(20)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Daily details")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ComparisonPersonLabel: View {
    let person: YouraComparisonPerson
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(YouraCompareStyle.color(for: person.id)).frame(width: 9, height: 9)
            Text(person.user.name).fontWeight(.semibold)
        }
    }
}

private struct ComparisonChartLegend: View {
    let people: [YouraComparisonPerson]
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) { entries }
            VStack(alignment: .leading, spacing: 8) { entries }
        }
        .font(.caption)
    }
    private var entries: some View {
        ForEach(Array(people.enumerated()), id: \.element.id) { index, person in
            HStack(spacing: 6) {
                Image(systemName: index.isMultiple(of: 2) ? "circle.fill" : "diamond.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(YouraCompareStyle.color(for: person.id))
                Text(person.user.name).foregroundStyle(.primary)
            }
        }
    }
}

private struct ComparisonNightPicker: View {
    let keys: [String]
    @Binding var selectedDate: String?
    private var current: String { selectedDate ?? keys.last ?? "" }
    private var index: Int { keys.firstIndex(of: current) ?? max(0, keys.count - 1) }

    var body: some View {
        HStack(spacing: 8) {
            Button { selectedDate = keys[index - 1] } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }.disabled(keys.isEmpty || index == 0).accessibilityLabel("Previous recorded date")
            Picker("Wake-up date", selection: Binding(get: { current }, set: { selectedDate = $0 })) {
                ForEach(keys, id: \.self) { key in Text(ComparisonChartDate.long(key)).tag(key) }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("comparison-detail-date")
            Button { selectedDate = keys[index + 1] } label: {
                Image(systemName: "chevron.right").frame(width: 44, height: 44)
            }.disabled(keys.isEmpty || index >= keys.count - 1).accessibilityLabel("Next recorded date")
        }
    }
}

private struct ComparisonChartPoint: Identifiable {
    let dateKey: String
    let index: Double
    let value: Double
    let goal: Double?
    let userID: UUID
    let name: String
    let personIndex: Int
    let segment: String
    var id: String { userID.uuidString + dateKey }

    static func trend(insights: YouraComparisonInsights, metric: YouraComparisonMetric) -> [Self] {
        var result: [Self] = []
        for (personIndex, person) in insights.users.enumerated() {
            let days = Dictionary(uniqueKeysWithValues: person.days.map { ($0.date, $0) })
            var segment = 0
            for (index, key) in insights.dateKeys.enumerated() {
                guard let day = days[key], let value = metric.value(in: day) else {
                    segment += 1
                    continue
                }
                let goal = day.sleepGoalHours.isFinite && (4...12).contains(day.sleepGoalHours) ? day.sleepGoalHours : nil
                result.append(Self(dateKey: key, index: Double(index), value: value, goal: goal,
                                   userID: person.id, name: person.user.name, personIndex: personIndex,
                                   segment: person.id.uuidString + ":" + String(segment)))
            }
        }
        return result
    }

    static func yDomain(points: [Self], metric: YouraComparisonMetric) -> ClosedRange<Double> {
        switch metric {
        case .sleepScore, .activityScore, .recoveryScore, .goalScore, .efficiency, .goalProgress: return 0...100
        default:
            let maximum = points.map(\.value).max() ?? 1
            let upper = maximum < Double.greatestFiniteMagnitude / 1.15 ? maximum * 1.15 : maximum
            return 0...max(1, upper)
        }
    }
}

private enum ComparisonChartDate {
    static func short(_ key: String) -> String { String(key.suffix(2)) }
    static func long(_ key: String) -> String {
        guard let date = YouraCloudSync.utcDate(key) else { return key }
        var format = Date.FormatStyle().month(.abbreviated).day().year()
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = TimeZone(secondsFromGMT: 0)!
        return date.formatted(format)
    }
    static func ticks(_ keys: [String]) -> [Double] {
        guard !keys.isEmpty else { return [] }
        let step = max(1, Int(ceil(Double(keys.count) / 7)))
        var values = Array(stride(from: 0, to: keys.count, by: step))
        if values.last != keys.count - 1 { values.append(keys.count - 1) }
        return values.map(Double.init)
    }
    static func domain(_ keys: [String]) -> ClosedRange<Double> {
        -0.5...(Double(max(0, keys.count - 1)) + 0.5)
    }
    static func delta(_ value: Double, metric: YouraComparisonMetric) -> String {
        let precision = metric == .sleepHours ? 10.0 : 1.0
        let rounded = (abs(value) * precision).rounded() / precision
        let sign = rounded == 0 ? "" : value >= 0 ? "+" : "−"
        let number = abs(value).formatted(.number.precision(.fractionLength(metric == .sleepHours ? 1 : 0)))
        let unit = metric == .goalProgress || metric == .efficiency ? "percentage points" : metric.unit
        return "\(sign)\(number) \(unit)"
    }
}

private extension View {
    func comparisonDetailCard() -> some View {
        self.padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
    }
}
