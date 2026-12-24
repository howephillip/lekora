import Charts
import SwiftUI

// The cards of Analytics (docs/analytics.md): the spend with its days, a ranked row, a provider's account.

// MARK: - The spend

/// The number that matters, a sentence about it, who has the biggest part, and the days.
struct AnalyticsHero: View {
    @ObservedObject var gateway: GatewayClient
    let report: AnalyticsReport
    let leaders: [LKAnalyticsShare]
    let leadersAreAgents: Bool
    /// Another period's numbers are on their way.
    let updating: Bool
    @Binding var pickedDay: String?
    @ScaledMetric(relativeTo: .largeTitle) private var numberSize: CGFloat = 52

    var body: some View {
        let measure = LKAnalytics.measure(report)
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            LKFlow(spacing: LK.Spacing.md, lineSpacing: 2) {
                Text(LKAnalyticsText.period(report.days)).font(LK.Typography.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                if updating {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Updating…").font(LK.Typography.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .transition(.opacity)
                }
            }
            Text(LKAnalyticsText.money(report.totals.cost_usd))
                .font(.system(size: numberSize, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.4)
                .contentTransition(.numericText())
                .accessibilityLabel("Estimated spend \(LKAnalyticsText.money(report.totals.cost_usd))")
            Text(LKAnalyticsText.summary(report)).font(LK.Typography.callout)
                .fixedSize(horizontal: false, vertical: true)
            if let first = leaders.first, let words = LKAnalyticsText.leader(leaders, agents: leadersAreAgents, measure: measure) {
                HStack(spacing: LK.Spacing.sm) {
                    if leadersAreAgents {
                        LKAgentAvatar(id: first.id, palette: gateway.avatarPalettes[first.id], size: 28)
                    } else {
                        AnalyticsGlyph(symbol: LKAnalyticsText.symbol(first.id), tint: KanbanBoard.ocean, size: 28)
                    }
                    Text(words).font(LK.Typography.callout).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            if report.days > 1 && !LKAnalytics.isEmpty(report) {
                AnalyticsDays(report: report, measure: measure, pickedDay: $pickedDay).padding(.top, LK.Spacing.sm)
            }
            if report.estimated != false && !LKAnalytics.isEmpty(report) {
                Text("Hermes' estimate, from token counts and price lists. The real bill can be higher.")
                    .font(LK.Typography.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .lkSoftCard(padding: 16)
    }
}

// MARK: - The days

/// Spend (or tokens) per day: tap or drag to read a day, which stays picked; its numbers show above the bars.
struct AnalyticsDays: View {
    let report: AnalyticsReport
    let measure: LKAnalytics.Measure
    @Binding var pickedDay: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var days: [AnalyticsReport.Day] { report.daily }
    private var picked: AnalyticsReport.Day? { days.first { $0.day == pickedDay } }
    private var top: Double { days.map { LKAnalytics.value($0, measure) }.max() ?? 0 }
    private var title: String { measure == .cost ? "Spend per Day" : "Tokens per Day" }

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            readout
            chart
        }
        .sensoryFeedback(.selection, trigger: pickedDay)
    }

    // MARK: The day's numbers

    private var readout: some View {
        HStack(alignment: .top) {
            // As tall as a day's numbers from the start, so picking one doesn't move the chart.
            ZStack(alignment: .topLeading) {
                if let widest = days.max(by: { LKAnalytics.value($0, measure) < LKAnalytics.value($1, measure) }) {
                    numbers(widest).hidden()
                }
                if let picked {
                    numbers(picked)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(LK.Typography.headline)
                        Text("Tap or drag to read a day").font(LK.Typography.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            if picked != nil {
                Button { pickedDay = nil } label: {
                    Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.tertiary)
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                        .frame(width: 44, height: 44, alignment: .topTrailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop showing this day")
            }
        }
    }

    private func numbers(_ day: AnalyticsReport.Day) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(LKAnalyticsText.dayName(day)).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LKFlow(spacing: 10, lineSpacing: 0) {
                Text(LKAnalyticsText.money(day.cost_usd)).font(.system(.title2, design: .rounded).weight(.bold))
                Text("\(LKAnalyticsText.tokens(day.tokens)) tokens").font(LK.Typography.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: The bars

    private var chart: some View {
        // Every day has a slot of the same width, with its name under the middle of it.
        let named = LKAnalytics.labelledDays(days.count).map { days[$0] }
        return Chart {
            if let picked {
                RuleMark(x: .value("Day", picked.day)).foregroundStyle(.quaternary).lineStyle(StrokeStyle(lineWidth: 1))
            }
            ForEach(days) { day in
                BarMark(x: .value("Day", day.day),
                        y: .value(title, LKAnalytics.barHeight(LKAnalytics.value(day, measure), top: top)),
                        width: days.count > 7 ? .ratio(0.7) : .fixed(24))
                    .foregroundStyle(LK.Palette.accent.opacity(pickedDay == nil || pickedDay == day.day ? 1 : 0.35))
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
            }
        }
        .chartXScale(domain: days.map(\.day))
        .chartYScale(domain: 0...max(top * 1.08, 0.000_1))
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(.quaternary)
                AxisValueLabel { if let v = value.as(Double.self) { Text(LKAnalyticsText.axis(v, measure)) } }
            }
        }
        .chartXAxis {
            // With slots, Charts goes through every day whatever `values` says: the others get no label here.
            AxisMarks { mark in
                if let day = named.first(where: { $0.day == mark.as(String.self) }), let date = day.date {
                    AxisValueLabel {
                        Text(date, format: days.count > 7 ? .dateTime.month(.abbreviated).day() : .dateTime.weekday(.abbreviated)).fixedSize()
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                if let plot = proxy.plotFrame.map({ geo[$0] }), plot.width > 0 {
                    let pick = { (x: CGFloat) in
                        if let index = LKAnalytics.dayIndex(at: (x - plot.minX) / plot.width, of: days.count) { pickedDay = days[index].day }
                    }
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture { pick($0.x) }
                        .gesture(AnalyticsSideDrag(moved: pick))
                }
            }
        }
        .frame(height: 180)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)  // bigger dates would run into each other; the day's numbers above grow
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.snap), value: pickedDay)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(picked.map { "\(LKAnalyticsText.dayName($0)): \(LKAnalyticsText.money($0.cost_usd)), \(LKAnalyticsText.tokens($0.tokens)) tokens" }
                            ?? LKAnalyticsText.chart(report, measure))
        .accessibilityHint("Swipe up or down to read one day after another")
        .accessibilityAdjustableAction { direction in
            let now = days.firstIndex { $0.day == pickedDay }
            let next = direction == .increment ? (now.map { $0 + 1 } ?? 0) : (now.map { $0 - 1 } ?? days.count - 1)
            if days.indices.contains(next) { pickedDay = days[next].day }
        }
        .accessibilityChartDescriptor(AnalyticsChartWords(report: report, measure: measure, title: title))
    }
}

/// The chart as VoiceOver's audio graph.
private struct AnalyticsChartWords: AXChartDescriptorRepresentable {
    let report: AnalyticsReport
    let measure: LKAnalytics.Measure
    let title: String

    func makeChartDescriptor() -> AXChartDescriptor {
        let points = report.daily.map { (LKAnalyticsText.dayName($0), LKAnalytics.value($0, measure)) }
        let measure = measure
        return AXChartDescriptor(
            title: title, summary: LKAnalyticsText.chart(report, measure),
            xAxis: AXCategoricalDataAxisDescriptor(title: "Day", categoryOrder: points.map(\.0)),
            yAxis: AXNumericDataAxisDescriptor(title: measure == .cost ? "Spend" : "Tokens", range: 0...max(points.map(\.1).max() ?? 0, 0.000_1),
                                               gridlinePositions: []) { LKAnalyticsText.amount($0, measure) },
            additionalAxes: [], series: [AXDataSeriesDescriptor(name: title, isContinuous: false,
                                                                dataPoints: points.map { AXDataPoint(x: $0.0, y: $0.1) })])
    }
}

/// A drag to the side, over the chart. One up or down stays the page's scroll, and "back" doesn't start here.
private struct AnalyticsSideDrag: UIGestureRecognizerRepresentable {
    let moved: (CGFloat) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let speed = pan.velocity(in: pan.view)
            return abs(speed.x) > abs(speed.y)
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && !(other.view is UIScrollView)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        if recognizer.state == .began || recognizer.state == .changed { moved(context.converter.localLocation.x) }
    }
}

// MARK: - A ranked row

/// A symbol in its soft circle, where an agent would have its bot.
struct AnalyticsGlyph: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 36

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.4, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.16), in: Circle())
            .accessibilityHidden(true)
    }
}

/// How much of the whole, as a bar on its own light track.
struct AnalyticsBar: View {
    let share: Double
    let tint: Color
    var height: CGFloat = 6

    var body: some View {
        Capsule().fill(tint.opacity(0.16))
            .overlay(alignment: .leading) {
                GeometryReader { geo in
                    if share > 0 { Capsule().fill(tint).frame(width: max(height, geo.size.width * min(share, 1))) }
                }
            }
            .frame(height: height)
            .accessibilityHidden(true)
    }
}

/// One line of a breakdown: who or what, its value, its part of the whole.
struct AnalyticsShareRow<Icon: View>: View {
    let row: LKAnalyticsShare
    let measure: LKAnalytics.Measure
    let tint: Color
    var opens = false
    @ViewBuilder let icon: Icon
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: LK.Spacing.md) {
            if !typeSize.isAccessibilitySize { symbol }
            VStack(alignment: .leading, spacing: 5) {
                if typeSize.isAccessibilitySize {
                    // Its own line, so long names have the whole width.
                    HStack { symbol; Spacer(); if opens { chevron } }
                    name
                    value
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
                        name.lineLimit(2)
                        Spacer(minLength: 0)
                        value.layoutPriority(1)
                    }
                }
                if !row.unused { AnalyticsBar(share: row.share, tint: tint) }
                Text(LKAnalyticsText.detail(row, measure)).font(LK.Typography.caption).foregroundStyle(.secondary)
            }
            if opens && !typeSize.isAccessibilitySize { chevron }
        }
        .padding(.vertical, 10)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var symbol: some View { icon.opacity(row.unused ? 0.5 : 1) }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
    }

    private var name: some View {
        Text(row.name).font(LK.Typography.body.weight(.medium)).foregroundStyle(row.unused ? .secondary : .primary)
    }

    private var value: some View {
        Text(LKAnalyticsText.value(row, measure))
            .font(.system(.body, design: .rounded).weight(.bold))
            .monospacedDigit()
            .foregroundStyle(row.unused || (measure == .cost && row.cost <= 0) ? .secondary : .primary)
            .contentTransition(.numericText())
    }
}

// MARK: - A provider's account

/// What one provider reports: its limits as meters, when they start again, and its balances.
struct AnalyticsAccountCard: View {
    @ObservedObject var gateway: GatewayClient
    let account: AnalyticsReport.Account
    let showsAgents: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            VStack(alignment: .leading, spacing: 6) {
                LKFlow(spacing: 8, lineSpacing: 4) {
                    Text(LKAnalyticsText.provider(account.provider)).font(LK.Typography.headline).accessibilityAddTraits(.isHeader)
                    if let plan = account.plan, !plan.isEmpty { LKTag(plan, tint: KanbanBoard.plum) }
                }
                if showsAgents, let agents = account.agents, !agents.isEmpty {
                    if typeSize.isAccessibilitySize {  // the small line would be cut off
                        Text("Used by " + agents.map(gateway.agentName).joined(separator: ", "))
                            .font(LK.Typography.caption).foregroundStyle(.secondary)
                    } else {
                        LKAgentsLine(gateway: gateway, agents: agents.map { ($0, true) })
                    }
                }
            }
            ForEach(account.windows ?? [], id: \.self) { AnalyticsMeter(window: $0) }
            if let details = account.details, !details.isEmpty {
                VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                    ForEach(details, id: \.self) { AnalyticsDetailLine(line: $0) }
                }
            }
            if let reason = account.unavailable_reason {
                Text(reason).font(LK.Typography.footnote).foregroundStyle(.secondary)
            }
        }
        .lkSoftCard(padding: 16)
    }
}

/// One limit: how much of it is used, in colour (and words) only when it's getting near.
struct AnalyticsMeter: View {
    let window: AnalyticsReport.Account.Window

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let used = window.used_percent {
                let level = LKAnalytics.level(used)
                let tint = level == .fine ? LK.Palette.accent : level == .close ? LK.Palette.warning : LK.Palette.danger
                LKHeadRow {
                    Text(window.label).font(LK.Typography.subheadline)
                } button: {
                    Text(LKAnalyticsText.used(used)).font(.system(.subheadline, design: .rounded).weight(.bold)).monospacedDigit()
                }
                AnalyticsBar(share: used / 100, tint: tint, height: 8)
                if let words = LKAnalyticsText.level(level) {
                    Label(words, systemImage: "exclamationmark.triangle.fill")
                        .font(LK.Typography.captionStrong)
                        .foregroundStyle(tint)
                }
            } else {
                Text(window.label).font(LK.Typography.subheadline)
            }
            let small = [window.detail, LKAnalyticsText.resets(LKAnalytics.date(window.reset_at))].compactMap { $0 }
            if !small.isEmpty {
                Text(small.joined(separator: " · ")).font(LK.Typography.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// "Credits balance  $8.81", or the provider's own sentence as it is.
struct AnalyticsDetailLine: View {
    let line: String

    var body: some View {
        if let fact = LKAnalytics.fact(line) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    name(fact.name)
                    Spacer(minLength: LK.Spacing.md)
                    values(fact.values, .trailing)
                }
                VStack(alignment: .leading, spacing: 2) {
                    name(fact.name)
                    values(fact.values, .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
        } else {
            Text(line).font(LK.Typography.footnote).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private func name(_ text: String) -> some View {
        Text(text).font(LK.Typography.subheadline).foregroundStyle(.secondary)
    }

    private func values(_ values: [String], _ side: HorizontalAlignment) -> some View {
        VStack(alignment: side, spacing: 2) {
            ForEach(values, id: \.self) { value in
                Text(value).font(.system(.subheadline, design: .rounded).weight(value == values.first ? .bold : .regular)).monospacedDigit()
            }
        }
    }
}
