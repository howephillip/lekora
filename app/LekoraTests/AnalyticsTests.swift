import XCTest
@testable import Lekora

/// Analytics (docs/analytics.md).
@MainActor
final class AnalyticsTests: XCTestCase {
    private var host: FakeHost!

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Home", "avatar": "sparkles"],
                         ["profile_id": "coder", "name": "Coder", "avatar": "sparkles"]]
        host.history = [(1, "assistant", "Hi", "default")]
        try await host.start()
    }

    override func tearDown() async throws {
        host.stop()
        host = nil
    }

    private func connected() async throws -> GatewayClient {
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default", "coder"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        _ = await waitUntil { !gateway.timeline.entries.isEmpty }
        return gateway
    }

    func testAReportArrives() async throws {
        let gateway = try await connected()
        let report = try await gateway.analytics(days: 7)
        XCTAssertEqual(report.totals.sessions, 669)
        XCTAssertEqual(report.daily.count, 7)
        XCTAssertNotNil(report.daily.first?.date)
        XCTAssertEqual(report.by_agent.first?.profile_id, "coder")
        XCTAssertEqual(report.accounts.first?.windows?.first?.used_percent, 17.1)
    }

    func testOneAgentsNumbersAreAskedFor() async throws {
        let gateway = try await connected()
        _ = try await gateway.analytics(days: 30, profileId: "coder")
        XCTAssertEqual(host.analyticsAsked.last?["profile_id"] as? String, "coder")
        XCTAssertEqual(host.analyticsAsked.last?["days"] as? Int, 30)
    }

    // MARK: - What it works out and says

    private func report(days: Int = 7, cost: [Double], tokens: [Int]? = nil, sessions: Int = 10,
                        agents: [(String, Double, Int)] = [], accounts: [AnalyticsReport.Account] = []) -> AnalyticsReport {
        let daily = cost.enumerated().map { i, c in
            AnalyticsReport.Day(day: String(format: "2026-11-%02d", i + 1), cost_usd: c, tokens: tokens?[i] ?? Int(c * 1000))
        }
        return AnalyticsReport(days: days, since: "2026-11-01",
                               totals: .init(cost_usd: cost.reduce(0, +), tokens: daily.reduce(0) { $0 + $1.tokens }, sessions: sessions),
                               daily: daily, by_agent: agents.map { .init(profile_id: $0.0, cost_usd: $0.1, tokens: $0.2, sessions: 1) },
                               by_model: [], by_source: [], estimated: true, accounts: accounts)
    }

    private func account(_ provider: String, used: [Double] = [], details: [String] = [], reason: String? = nil) -> AnalyticsReport.Account {
        .init(provider: provider, title: nil, plan: nil,
              windows: used.map { .init(label: "Week", used_percent: $0, detail: nil, reset_at: nil) },
              details: details, unavailable_reason: reason, agents: ["coder"])
    }

    func testWords() {
        XCTAssertEqual(LKAnalyticsText.money(35.938), "$35.94")
        XCTAssertEqual(LKAnalyticsText.money(0.004), "<$0.01")
        XCTAssertEqual(LKAnalyticsText.money(0), "$0")
        XCTAssertEqual(LKAnalyticsText.money(1234.5), "$1,234.50")
        XCTAssertEqual(LKAnalyticsText.axis(250, .cost), "$250")
        XCTAssertEqual(LKAnalyticsText.axis(0.5, .cost), "$0.50")
        XCTAssertEqual(LKAnalyticsText.axis(0.005, .cost), "$0.005")
        XCTAssertEqual(LKAnalyticsText.axis(2_000_000, .tokens), "2.0M")
        XCTAssertEqual(LKAnalyticsText.tokens(950), "950")
        XCTAssertEqual(LKAnalyticsText.tokens(75_400), "75k")
        XCTAssertEqual(LKAnalyticsText.tokens(999_900), "1.0M")
        XCTAssertEqual(LKAnalyticsText.tokens(1_234_000_000), "1.2B")
        XCTAssertEqual(LKAnalyticsText.source("kanban"), "Board workers")
        XCTAssertEqual(LKAnalyticsText.source("background"), "Background tasks")
        XCTAssertEqual(LKAnalyticsText.source("telegram"), "Telegram")
        XCTAssertEqual(LKAnalyticsText.source("home_assistant"), "Home assistant")
        XCTAssertEqual(LKAnalyticsText.provider("openrouter"), "OpenRouter")
        XCTAssertEqual(LKAnalyticsText.period(1), "Today")
    }

    func testAPartIsNeverRoundedToNothingOrToEverything() {
        XCTAssertEqual(LKAnalyticsText.percent(0), "0%")
        XCTAssertEqual(LKAnalyticsText.percent(0.0004), "<1%")
        XCTAssertEqual(LKAnalyticsText.percent(0.824), "82%")
        XCTAssertEqual(LKAnalyticsText.percent(0.998), "99%")
        XCTAssertEqual(LKAnalyticsText.percent(1), "100%")
    }

    func testTheSentenceUnderTheNumber() {
        let week = LKAnalyticsText.summary(report(cost: [1, 2, 9, 0, 0, 1, 1]))
        XCTAssertTrue(week.hasPrefix("About $2.00 a day. Busiest: "), week)
        XCTAssertTrue(week.hasSuffix(", $9.00."), week)
        XCTAssertEqual(LKAnalyticsText.summary(report(cost: [0, 1, 0, 0, 0, 0, 6])), "About $1.00 a day. Busiest: today, $6.00.")
        XCTAssertEqual(LKAnalyticsText.summary(report(cost: [0, 0, 0, 0, 0, 0, 6])), "All of it today.")
        XCTAssertTrue(LKAnalyticsText.summary(report(cost: [0, 5, 0, 0, 0, 0, 0])).hasPrefix("All of it on "))
        XCTAssertEqual(LKAnalyticsText.summary(report(cost: Array(repeating: 0, count: 7))), "Nothing used in the last 7 days.")
        XCTAssertEqual(LKAnalyticsText.summary(report(days: 1, cost: [0])), "Nothing used yet today.")
        XCTAssertEqual(LKAnalyticsText.summary(report(days: 1, cost: [3])), "So far, since midnight.")
        XCTAssertTrue(LKAnalyticsText.summary(report(cost: Array(repeating: 0, count: 7), tokens: Array(repeating: 50, count: 7)))
            .hasPrefix("Hermes counted no cost"))
    }

    func testBreakdownsAreRankedWithTheirPart() {
        let rows = LKAnalytics.agents(report(cost: [10], agents: [("a", 1, 900), ("idle", 0, 0), ("b", 3, 5), ("free", 0, 70)])) { $0.uppercased() }
        XCTAssertEqual(rows.map(\.id), ["b", "a", "free", "idle"])
        XCTAssertEqual(rows.map(\.share), [0.75, 0.25, 0, 0])
        XCTAssertEqual(LKAnalyticsText.leader(rows, agents: true, measure: .cost), "B spent the most: 75%")
        XCTAssertEqual(LKAnalyticsText.leader(rows, agents: false, measure: .cost), "Biggest part: B, 75%")
        XCTAssertNil(LKAnalyticsText.leader(Array(rows.prefix(1)), agents: true, measure: .cost), "one agent: nothing to compare")
        XCTAssertEqual(LKAnalyticsText.detail(rows[0], .cost), "75% · 5 tokens")
        XCTAssertEqual(LKAnalyticsText.detail(rows[2], .cost), "No cost counted · 70 tokens")
        XCTAssertEqual(LKAnalyticsText.detail(rows[3], .cost), "Nothing used")
        XCTAssertEqual(LKAnalyticsText.value(rows[3], .cost), "–")
    }

    func testFreeUsageIsComparedByTokens() {
        let free = report(cost: [0, 0], tokens: [100, 300], agents: [("a", 0, 100), ("b", 0, 300)])
        XCTAssertEqual(LKAnalytics.measure(free), .tokens)
        let rows = LKAnalytics.agents(free) { $0 }
        XCTAssertEqual(rows.map(\.share), [0.75, 0.25])
        XCTAssertEqual(LKAnalyticsText.value(rows[0], .tokens), "300")
        XCTAssertEqual(LKAnalyticsText.detail(rows[0], .tokens), "75% of all tokens")
        XCTAssertEqual(LKAnalytics.value(free.daily[1], .tokens), 300)
    }

    func testNoRowIsLeftOutSilently() {
        XCTAssertEqual(LKAnalytics.shown(6, all: false), 6, "never a button for just one more")
        XCTAssertEqual(LKAnalytics.shown(14, all: false), 5)
        XCTAssertEqual(LKAnalytics.shown(14, all: true), 14)
    }

    func testModelsKeepTheirMakerWhenTwoReadTheSame() {
        let names = LKAnalyticsText.models(["anthropic/claude-x", "a/same", "b/same", "local", "unknown"])
        XCTAssertEqual(names["anthropic/claude-x"], "claude-x")
        XCTAssertEqual(names["a/same"], "a/same")
        XCTAssertEqual(names["b/same"], "b/same")
        XCTAssertEqual(names["local"], "local")
        XCTAssertEqual(names["unknown"], "Unknown model")
    }

    func testTheChartUnderAFinger() {
        XCTAssertEqual(LKAnalytics.dayIndex(at: 0, of: 7), 0)
        XCTAssertEqual(LKAnalytics.dayIndex(at: 0.5, of: 7), 3)
        XCTAssertEqual(LKAnalytics.dayIndex(at: 1.2, of: 7), 6, "past the end: the last day")
        XCTAssertEqual(LKAnalytics.dayIndex(at: -1, of: 30), 0)
        XCTAssertNil(LKAnalytics.dayIndex(at: 0.5, of: 0))
        XCTAssertEqual(LKAnalytics.labelledDays(7).count, 7)
        XCTAssertEqual(LKAnalytics.labelledDays(30), [3, 10, 17, 24])
        XCTAssertEqual(LKAnalytics.barHeight(0, top: 100), 0)
        XCTAssertEqual(LKAnalytics.barHeight(0.01, top: 100), 1.2, accuracy: 0.001, "small days don't vanish beside a huge one")
        XCTAssertEqual(LKAnalytics.barHeight(50, top: 100), 50)
        XCTAssertTrue(LKAnalyticsText.chart(report(cost: [1, 0, 9, 0]), .cost).contains("Highest: $9.00 on "))
        XCTAssertTrue(LKAnalyticsText.chart(report(cost: [1, 0, 9, 0]), .cost).hasSuffix("2 days with nothing."))
    }

    // MARK: - Changing the period

    func testTheOldNumbersStayUntilTheNewOnesAreHere() async throws {
        var gate: CheckedContinuation<Void, Never>?
        let loader = AnalyticsLoader(days: 7) { days in
            if days == 30 { await withCheckedContinuation { gate = $0 } }
            return self.report(days: days, cost: Array(repeating: 1, count: days))
        }
        await loader.appear(connected: true)
        XCTAssertEqual(loader.report?.days, 7)
        XCTAssertFalse(loader.updating)
        loader.days = 30
        let load = Task { await loader.appear(connected: true) }
        _ = await waitUntil { gate != nil }
        XCTAssertEqual(loader.report?.days, 7)
        XCTAssertTrue(loader.updating)
        gate?.resume()
        await load.value
        XCTAssertEqual(loader.report?.days, 30)
        XCTAssertFalse(loader.updating)
    }

    func testALateAnswerDoesntReplaceThePeriodChosenSince() async throws {
        var gate: CheckedContinuation<Void, Never>?
        let loader = AnalyticsLoader(days: 30) { days in
            if days == 30 { await withCheckedContinuation { gate = $0 } }
            return self.report(days: days, cost: Array(repeating: 1, count: days))
        }
        let slow = Task { await loader.appear(connected: true) }
        _ = await waitUntil { gate != nil }
        loader.days = 1
        await loader.appear(connected: true)
        gate?.resume()
        await slow.value
        XCTAssertEqual(loader.report?.days, 1)
    }

    func testAPeriodThatDoesntLoadGoesBackToTheOldOne() async throws {
        struct Broken: Error {}
        var asked: [Int] = []
        let loader = AnalyticsLoader(days: 7) { days in
            asked.append(days)
            if days == 30 { throw Broken() }
            return self.report(days: days, cost: [1])
        }
        await loader.appear(connected: true)
        loader.days = 30
        await loader.appear(connected: true)
        XCTAssertEqual(loader.days, 7)
        XCTAssertNotNil(loader.problem)
        XCTAssertNil(loader.failure, "the numbers are still there")
        await loader.appear(connected: true)
        XCTAssertEqual(asked, [7, 30], "what's on screen isn't asked for again")
        await loader.appear(connected: false)
        await loader.appear(connected: true)
        XCTAssertEqual(asked, [7, 30, 7], "until the connection was gone in between")
    }

    // MARK: - Accounts

    func testLimitsSayWhenTheyreNear() {
        XCTAssertNil(LKAnalyticsText.level(LKAnalytics.level(79.9)))
        XCTAssertEqual(LKAnalyticsText.level(LKAnalytics.level(80)), "Getting close to the limit")
        XCTAssertEqual(LKAnalyticsText.level(LKAnalytics.level(97)), "Nearly used up")
        XCTAssertEqual(LKAnalyticsText.level(LKAnalytics.level(100)), "Used up")
        XCTAssertEqual(LKAnalyticsText.used(99.7), "99% used", "not 100% until it is")
        XCTAssertEqual(LKAnalyticsText.used(0.3), "<1% used")
        XCTAssertEqual(LKAnalyticsText.used(17.1), "17% used")
    }

    func testAccountsNearALimitComeFirstAndSilentOnesLast() {
        let sorted = LKAnalytics.accounts([account("google", reason: LKAnalyticsText.plainReason), account("openrouter", used: [17]),
                                           account("nous", details: ["Top-up credits: $4"]), account("anthropic", used: [20, 91])])
        XCTAssertEqual(sorted.reporting.map(\.provider), ["anthropic", "openrouter", "nous"])
        XCTAssertEqual(sorted.silent.map(\.provider), ["google"])
        XCTAssertEqual(LKAnalyticsText.silent(sorted.silent), "Google doesn't report usage to Hermes. For it, go by the estimate above.")
        XCTAssertNil(LKAnalyticsText.reason(sorted.silent[0]))
        XCTAssertEqual(LKAnalyticsText.reason(account("anthropic", reason: "Needs a sign-in")), "Claude: Needs a sign-in")
        XCTAssertTrue(LKAnalyticsText.silent([account("google"), account("openai")]).hasPrefix("Google and OpenAI don't"))
    }

    func testAProvidersLinesBecomeFacts() {
        XCTAssertEqual(LKAnalytics.fact("Credits balance: $8.81")?.name, "Credits balance")
        XCTAssertEqual(LKAnalytics.fact("Credits balance: $8.81")?.values, ["$8.81"])
        XCTAssertEqual(LKAnalytics.fact("API key usage: $5.00 total • $0.40 today")?.values, ["$5.00 total", "$0.40 today"])
        XCTAssertNil(LKAnalytics.fact("Top up: https://portal.example/topup"))
        XCTAssertNil(LKAnalytics.fact("Keep going on credits: off. Hermes waits for the reset (turn on in /topup)."))
        XCTAssertNil(LKAnalytics.fact("(or run /topup)"))
    }

    func testWhenALimitStartsAgain() throws {
        let now = try XCTUnwrap(LKAnalytics.date("2026-11-15T10:00:00+00:00"))
        XCTAssertEqual(LKAnalytics.date("2026-11-15T10:00:00.123456+00:00"), now)
        XCTAssertEqual(LKAnalytics.date("2026-11-15T10:00:00Z"), now)
        XCTAssertNil(LKAnalytics.date("soon"))
        XCTAssertNil(LKAnalytics.date(nil))
        XCTAssertEqual(LKAnalyticsText.resets(now.addingTimeInterval(60), now: now), "Resets in 1 minute")
        XCTAssertEqual(LKAnalyticsText.resets(now.addingTimeInterval(3 * 3600), now: now), "Resets in 3 hours")
        XCTAssertTrue(try XCTUnwrap(LKAnalyticsText.resets(now.addingTimeInterval(50 * 3600), now: now)).contains(" at "))
        XCTAssertNotNil(LKAnalyticsText.resets(now.addingTimeInterval(20 * 86400), now: now))
        XCTAssertNil(LKAnalyticsText.resets(now.addingTimeInterval(-5), now: now), "past: nothing to say")
    }

    func testADayIsThatDayOnThisPhonesClock() throws {
        let day = try JSONDecoder().decode(AnalyticsReport.Day.self, from: Data(#"{"day":"2026-11-15","cost_usd":1,"tokens":2}"#.utf8))
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: try XCTUnwrap(day.date))
        XCTAssertEqual([parts.year, parts.month, parts.day], [2026, 11, 15])
    }
}
