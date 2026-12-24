import SwiftUI

/// Gets the numbers for the period chosen, keeping the ones on screen until the new ones are here.
@MainActor
final class AnalyticsLoader: ObservableObject {
    /// The period asked for; the one on screen is `report.days`.
    @Published var days: Int
    @Published private(set) var report: AnalyticsReport?
    /// Nothing to show, and why.
    @Published private(set) var failure: String?
    /// A refresh that didn't work, with the old numbers still there.
    @Published var problem: String?
    /// The period already loaded on this connection: going back to it doesn't ask again.
    private var fresh: Int?
    private let fetch: (Int) async throws -> AnalyticsReport

    init(days: Int, fetch: @escaping (Int) async throws -> AnalyticsReport) {
        self.days = days
        self.fetch = fetch
    }

    /// The numbers on screen are another period's.
    var updating: Bool { report.map { $0.days != days } ?? false }

    /// The page opened, another period was chosen, or the connection came or went.
    func appear(connected: Bool) async {
        guard connected else {
            fresh = nil
            if let report { days = report.days }  // the new one can't come now
            return
        }
        if fresh != days { await load() }
    }

    func retry() async {
        failure = nil
        await load()
    }

    func load() async {
        let asked = days
        do {
            let got = try await fetch(asked)
            // Another period was chosen meanwhile: its own answer is on the way.
            guard !Task.isCancelled, asked == days else { return }
            report = got
            fresh = asked
            failure = nil
        } catch {
            guard !Task.isCancelled, asked == days else { return }
            if let report {
                problem = "Couldn't update: \(error.localizedDescription)"
                days = report.days
            } else {
                failure = error.localizedDescription
            }
        }
    }
}

/// What the agents cost and who or what is spending it, from Hermes, with what each provider itself reports
/// (docs/analytics.md).
struct AnalyticsView: View {
    @ObservedObject var gateway: GatewayClient
    /// One agent's numbers (opened from the by-agent rows); nil = every agent.
    let profileId: String?

    @StateObject private var loader: AnalyticsLoader
    @State private var pickedDay: String?
    /// Breakdowns opened with Show All.
    @State private var expanded: Set<String> = []
    @State private var toast: LKToast?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    init(gateway: GatewayClient, profileId: String? = nil, days: Int = 7) {
        self.gateway = gateway
        self.profileId = profileId
        _loader = StateObject(wrappedValue: AnalyticsLoader(days: days) { try await gateway.analytics(days: $0, profileId: profileId) })
    }

    private var connected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }
    private var days: Int { loader.days }
    private var updating: Bool { loader.updating }

    var body: some View {
        LKPage {
            if let profileId { agentHeader(profileId) }
            periods
            if let report = loader.report {
                numbers(report)
                accounts(report)
            } else if !connected {
                LKEmpty.notConnected("Analytics is", gateway.savedHost?.instanceName)
            } else if let failure = loader.failure {
                LKEmpty.failed("Couldn't Load Analytics", failure) { Task { await loader.retry() } }
            } else {
                LKLoading()
            }
        }
        .navigationTitle("Analytics")
        .navigationSubtitle(gateway.savedHost?.instanceName ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await loader.load() }
        // Again once connected, when the screen opened while the instance was still connecting.
        .task(id: "\(days)|\(connected)") { await loader.appear(connected: connected) }
        .onChange(of: loader.problem) { _, problem in
            guard let problem else { return }
            toast = LKToast(text: problem)
            loader.problem = nil
        }
        .onChange(of: days) { _, _ in pickedDay = nil }
        .sensoryFeedback(.selection, trigger: days)
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: loader.report)
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.snap), value: updating)
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: expanded)
        .lkToast($toast)
    }

    // MARK: - Whose, and for how long

    private func agentHeader(_ id: String) -> some View {
        HStack(spacing: LK.Spacing.md) {
            LKAgentAvatar(id: id, palette: gateway.avatarPalettes[id], size: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text(gateway.agentName(id)).font(LK.Typography.title)
                Text("Only this agent's usage").font(LK.Typography.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var periods: some View {
        LKFlow(spacing: LK.Spacing.sm, lineSpacing: 6) {
            ForEach(LKAnalytics.periods, id: \.self) { period in
                LKChip(title: LKAnalyticsText.chip(period), selected: days == period) {
                    if connected || loader.report == nil {
                        loader.days = period
                    } else {
                        toast = LKToast(text: "Not connected. These are the last numbers Lekora got.")
                    }
                }
            }
        }
    }

    // MARK: - The numbers

    @ViewBuilder
    private func numbers(_ report: AnalyticsReport) -> some View {
        let measure = LKAnalytics.measure(report)
        let agents = profileId == nil && report.by_agent.count > 1 ? LKAnalytics.agents(report, name: gateway.agentName) : []
        let sources = LKAnalytics.sources(report)
        Group {
            AnalyticsHero(gateway: gateway, report: report, leaders: agents.isEmpty ? sources : agents, leadersAreAgents: !agents.isEmpty,
                          updating: updating, pickedDay: $pickedDay)
            if !LKAnalytics.isEmpty(report) {
                tiles(report, measure)
                if !agents.isEmpty {
                    breakdown("By Agent", agents, measure, tint: LK.Palette.accent) { row in
                        LKAgentAvatar(id: row.id, palette: gateway.avatarPalettes[row.id], size: 36)
                    } destination: { row in
                        AnalyticsView(gateway: gateway, profileId: row.id, days: days)
                    }
                }
                if !sources.isEmpty {
                    breakdown("By Where", sources, measure, tint: KanbanBoard.ocean) { row in
                        AnalyticsGlyph(symbol: LKAnalyticsText.symbol(row.id), tint: KanbanBoard.ocean)
                    }
                }
                if !report.by_model.isEmpty {
                    breakdown("By Model", LKAnalytics.models(report), measure, tint: KanbanBoard.plum) { _ in
                        AnalyticsGlyph(symbol: "cpu", tint: KanbanBoard.plum)
                    }
                }
                if measure == .tokens {
                    LKSectionNote("Nothing here cost anything, so the bars compare tokens.")
                }
            }
        }
        .opacity(updating ? 0.5 : 1)
    }

    private func tiles(_ report: AnalyticsReport, _ measure: LKAnalytics.Measure) -> some View {
        let count = report.totals.sessions
        let each = count == 0 ? "–" : measure == .cost ? LKAnalyticsText.money(report.totals.cost_usd / Double(count))
            : LKAnalyticsText.tokens(report.totals.tokens / count)
        return LKStatGrid(columns: typeSize.isAccessibilitySize ? 1 : 3) {  // side by side their names would be cut off
            LKStatTile("number", tint: KanbanBoard.ocean, value: LKAnalyticsText.tokens(report.totals.tokens), title: "Tokens",
                       quiet: report.totals.tokens == 0)
            LKStatTile("bubble.left.and.bubble.right.fill", tint: KanbanBoard.plum, value: count.formatted(),
                       title: count == 1 ? "Conversation" : "Conversations", quiet: count == 0)
            LKStatTile("divide", tint: KanbanBoard.sand, value: each, title: measure == .cost ? "Average Each" : "Tokens Each", quiet: count == 0)
        }
    }

    // MARK: - Where it goes

    private func breakdown<Icon: View>(_ title: String, _ rows: [LKAnalyticsShare], _ measure: LKAnalytics.Measure, tint: Color,
                                       @ViewBuilder icon: @escaping (LKAnalyticsShare) -> Icon) -> some View {
        breakdown(title, rows, measure, tint: tint, icon: icon, destination: { _ -> AnalyticsView? in nil })
    }

    @ViewBuilder
    private func breakdown<Icon: View>(_ title: String, _ rows: [LKAnalyticsShare], _ measure: LKAnalytics.Measure, tint: Color,
                                       @ViewBuilder icon: @escaping (LKAnalyticsShare) -> Icon,
                                       destination: @escaping (LKAnalyticsShare) -> AnalyticsView?) -> some View {
        let open = expanded.contains(title)
        let shown = LKAnalytics.shown(rows.count, all: open)
        LKSectionTitle(title)
        LKRowsCard {
            ForEach(rows.prefix(shown)) { row in
                if let page = destination(row) {
                    NavigationLink { page } label: {
                        AnalyticsShareRow(row: row, measure: measure, tint: tint, opens: true) { icon(row) }
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows only this agent's numbers")
                } else {
                    AnalyticsShareRow(row: row, measure: measure, tint: tint) { icon(row) }
                }
            }
            if LKAnalytics.shown(rows.count, all: false) < rows.count {
                Button {
                    if open { expanded.remove(title) } else { expanded.insert(title) }
                } label: {
                    Text(open ? "Show Fewer" : "Show All \(rows.count)")
                        .font(LK.Typography.subheadline.weight(.semibold))
                        .foregroundStyle(LK.Palette.accent)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Accounts: what each provider reports

    @ViewBuilder
    private func accounts(_ report: AnalyticsReport) -> some View {
        let (reporting, silent) = LKAnalytics.accounts(report.accounts)
        LKSectionTitle("Accounts")
        if !report.accounts.isEmpty {
            LKSectionNote("What your providers themselves report, as of now, whatever period you choose.")
        }
        ForEach(reporting) { account in
            AnalyticsAccountCard(gateway: gateway, account: account, showsAgents: profileId == nil && gateway.profiles.count > 1)
        }
        if !silent.isEmpty {
            LKSectionNote(LKAnalyticsText.silent(silent))
            ForEach(silent.compactMap(LKAnalyticsText.reason), id: \.self) { LKSectionNote($0) }
        } else if reporting.isEmpty {
            LKSectionNote("No provider has reported account figures to Hermes.")
        }
    }
}
