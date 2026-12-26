import SwiftUI

// What Analytics works out from Hermes' numbers, and how it says it (docs/analytics.md). No views here.

/// One line of a breakdown: an agent, a place or a model, with what it cost and used.
struct LKAnalyticsShare: Identifiable, Equatable {
    let id: String
    let name: String
    let cost: Double
    let tokens: Int
    /// Its part of the whole, 0...1, in the breakdown's measure.
    var share: Double = 0

    var unused: Bool { cost <= 0 && tokens <= 0 }
}

enum LKAnalytics {
    /// What the bars show: money, or tokens when nothing cost anything (free or local models).
    enum Measure { case cost, tokens }

    static let periods = [1, 7, 30]

    static func measure(_ report: AnalyticsReport) -> Measure {
        report.totals.cost_usd > 0 ? .cost : .tokens
    }

    static func isEmpty(_ report: AnalyticsReport) -> Bool {
        report.totals.cost_usd <= 0 && report.totals.tokens <= 0
    }

    static func value(_ day: AnalyticsReport.Day, _ measure: Measure) -> Double {
        measure == .cost ? day.cost_usd : Double(day.tokens)
    }

    /// Biggest first, each with its part of the whole.
    static func ranked(_ rows: [LKAnalyticsShare], by measure: Measure) -> [LKAnalyticsShare] {
        func size(_ row: LKAnalyticsShare) -> Double { max(measure == .cost ? row.cost : Double(row.tokens), 0) }
        let whole = rows.reduce(0) { $0 + size($1) }
        return rows
            .sorted { (size($0), $0.tokens, $1.name) > (size($1), $1.tokens, $0.name) }
            .map { row in
                var row = row
                row.share = whole > 0 ? size(row) / whole : 0
                return row
            }
    }

    static func agents(_ report: AnalyticsReport, name: (String) -> String) -> [LKAnalyticsShare] {
        ranked(report.by_agent.map { LKAnalyticsShare(id: $0.profile_id, name: name($0.profile_id), cost: $0.cost_usd, tokens: $0.tokens) },
               by: measure(report))
    }

    static func sources(_ report: AnalyticsReport) -> [LKAnalyticsShare] {
        ranked(report.by_source.map { LKAnalyticsShare(id: $0.source, name: LKAnalyticsText.source($0.source), cost: $0.cost_usd, tokens: $0.tokens) },
               by: measure(report))
    }

    static func models(_ report: AnalyticsReport) -> [LKAnalyticsShare] {
        let names = LKAnalyticsText.models(report.by_model.map(\.model))
        return ranked(report.by_model.map { LKAnalyticsShare(id: $0.model, name: names[$0.model] ?? $0.model, cost: $0.cost_usd, tokens: $0.tokens) },
                      by: measure(report))
    }

    /// How many rows to show before "Show All": the top few, or all when only one more would be left out.
    static func shown(_ count: Int, all: Bool, limit: Int = 5) -> Int {
        all || count <= limit + 1 ? count : limit
    }

    /// The day under a finger `fraction` of the way along the chart.
    static func dayIndex(at fraction: Double, of count: Int) -> Int? {
        guard count > 0, fraction.isFinite else { return nil }
        return min(max(Int(fraction * Double(count)), 0), count - 1)
    }

    /// Days with a date under them: every day of a week, one a week in a month (never at the edges).
    static func labelledDays(_ count: Int) -> [Int] {
        count <= 7 ? Array(0..<max(count, 0)) : stride(from: 3, to: count - 3, by: 7).map { $0 }
    }

    /// A day so small next to the biggest that it would vanish still gets a sliver; its value is read exactly.
    static func barHeight(_ value: Double, top: Double) -> Double {
        value > 0 ? max(value, top * 0.012) : 0
    }

    // MARK: Accounts

    enum Level: Equatable { case fine, close, nearly, usedUp }

    static func level(_ used: Double) -> Level {
        used >= 100 ? .usedUp : used >= 95 ? .nearly : used >= 80 ? .close : .fine
    }

    static func reports(_ account: AnalyticsReport.Account) -> Bool {
        !(account.windows ?? []).isEmpty || !(account.details ?? []).isEmpty
    }

    /// Providers that report something, the ones near a limit first; and the ones that don't.
    static func accounts(_ all: [AnalyticsReport.Account]) -> (reporting: [AnalyticsReport.Account], silent: [AnalyticsReport.Account]) {
        func urgency(_ account: AnalyticsReport.Account) -> Double {
            let top = (account.windows ?? []).compactMap(\.used_percent).max() ?? 0
            return level(top) == .fine ? 0 : top
        }
        let reporting = all.filter(reports).enumerated()
            .sorted { (urgency($0.element), $1.offset) > (urgency($1.element), $0.offset) }
            .map(\.element)
        return (reporting, all.filter { !reports($0) })
    }

    /// "Credits balance: $8.81" as a name and its values; nil for a plain sentence or a link.
    static func fact(_ line: String) -> (name: String, values: [String])? {
        guard let colon = line.range(of: ": ") else { return nil }
        let name = line[..<colon.lowerBound].trimmingCharacters(in: .whitespaces)
        let rest = line[colon.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.count <= 28, !rest.isEmpty, !rest.contains("://"), !rest.contains(". ") else { return nil }
        let values = rest.components(separatedBy: " • ")
        guard values.allSatisfy({ $0.count <= 32 }) else { return nil }
        return (name, values)
    }

    /// Hermes' ISO time, with or without parts of a second.
    static func date(_ iso: String?) -> Date? {
        guard let iso else { return nil }
        let whole = iso.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601DateFormatter().date(from: whole)
    }
}

/// Analytics in words.
enum LKAnalyticsText {
    private static let us = Locale(identifier: "en_US")

    static func money(_ usd: Double) -> String {
        if usd <= 0 { return "$0" }
        if usd < 0.01 { return "<$0.01" }
        return "$" + usd.formatted(.number.precision(.fractionLength(2)).locale(us))
    }

    static func tokens(_ n: Int) -> String {
        if n >= 999_950_000 { return String(format: "%.1fB", Double(n) / 1_000_000_000) }
        if n >= 999_500 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        return n >= 1000 ? "\(Int((Double(n) / 1000).rounded()))k" : "\(n)"
    }

    static func amount(_ value: Double, _ measure: LKAnalytics.Measure) -> String {
        measure == .cost ? money(value) : "\(tokens(Int(value))) tokens"
    }

    /// Beside a line of the chart: round, so as short as it can be.
    static func axis(_ value: Double, _ measure: LKAnalytics.Measure) -> String {
        guard measure == .cost else { return tokens(Int(value)) }
        if value == value.rounded() { return "$" + value.formatted(.number.precision(.fractionLength(0)).locale(us)) }
        return "$" + value.formatted(.number.precision(.fractionLength(value < 0.01 ? 2...4 : 2...2)).locale(us))
    }

    static func percent(_ share: Double) -> String {
        if share <= 0 { return "0%" }
        if share < 0.01 { return "<1%" }
        // Not "100%" while something else has a part too.
        return "\(share < 1 ? min(Int((share * 100).rounded()), 99) : 100)%"
    }

    static func period(_ days: Int) -> String {
        days == 1 ? "Today" : "Last \(days) Days"
    }

    static func chip(_ days: Int) -> String {
        days == 1 ? "Today" : "\(days) Days"
    }

    // MARK: Days

    /// "Tuesday, November 17"
    static func dayName(_ day: AnalyticsReport.Day) -> String {
        day.date.map { $0.formatted(.dateTime.weekday(.wide).month(.wide).day()) } ?? day.day
    }

    /// In a sentence: "today", "Tuesday" within a week, "November 17" within a month.
    static func shortDay(_ day: AnalyticsReport.Day, in report: AnalyticsReport) -> String {
        if day.day == report.daily.last?.day { return "today" }
        return day.date.map { $0.formatted(report.days <= 7 ? .dateTime.weekday(.wide) : .dateTime.month(.wide).day()) } ?? day.day
    }

    // MARK: The top card

    /// The plain sentence under the big number.
    static func summary(_ report: AnalyticsReport) -> String {
        if LKAnalytics.isEmpty(report) {
            return report.days == 1 ? "Nothing used yet today." : "Nothing used in the last \(report.days) days."
        }
        guard report.totals.cost_usd > 0 else {
            return "Hermes counted no cost: free or local models, or ones it has no price for."
        }
        guard report.days > 1, let busiest = report.daily.max(by: { $0.cost_usd < $1.cost_usd }), busiest.cost_usd > 0 else {
            return "So far, since midnight."
        }
        let day = shortDay(busiest, in: report)
        if report.daily.filter({ $0.cost_usd > 0 }).count == 1 {
            return day == "today" ? "All of it today." : "All of it on \(day)."
        }
        return "About \(money(report.totals.cost_usd / Double(report.days))) a day. Busiest: \(day), \(money(busiest.cost_usd))."
    }

    /// Who (or what) has the biggest part, when there are several.
    static func leader(_ rows: [LKAnalyticsShare], agents: Bool, measure: LKAnalytics.Measure) -> String? {
        guard let first = rows.first, first.share > 0, rows.filter({ $0.share > 0 }).count > 1 else { return nil }
        return agents ? "\(first.name) \(measure == .cost ? "spent" : "used") the most: \(percent(first.share))"
            : "Biggest part: \(first.name), \(percent(first.share))"
    }

    /// The chart for VoiceOver.
    static func chart(_ report: AnalyticsReport, _ measure: LKAnalytics.Measure) -> String {
        guard let high = report.daily.max(by: { LKAnalytics.value($0, measure) < LKAnalytics.value($1, measure) }),
              let first = report.daily.first, let last = report.daily.last else { return "No days" }
        let quiet = report.daily.filter { LKAnalytics.value($0, measure) <= 0 }.count
        var words = "\(report.daily.count) days, \(dayName(first)) to \(dayName(last)). "
        words += "Highest: \(amount(LKAnalytics.value(high, measure), measure)) on \(dayName(high))."
        if quiet > 0 { words += " \(quiet) \(quiet == 1 ? "day" : "days") with nothing." }
        return words
    }

    // MARK: Breakdowns

    /// Under a row's bar.
    static func detail(_ row: LKAnalyticsShare, _ measure: LKAnalytics.Measure) -> String {
        if row.unused { return "Nothing used" }
        guard measure == .cost else { return "\(percent(row.share)) of all tokens" }
        return "\(row.cost > 0 ? percent(row.share) : "No cost counted") · \(tokens(row.tokens)) tokens"
    }

    static func value(_ row: LKAnalyticsShare, _ measure: LKAnalytics.Measure) -> String {
        if row.unused { return "–" }
        return measure == .cost ? money(row.cost) : tokens(row.tokens)
    }

    /// Models without the maker in front, unless two would then read the same.
    static func models(_ ids: [String]) -> [String: String] {
        func short(_ id: String) -> String { id.split(separator: "/").last.map(String.init) ?? id }
        let counts = Dictionary(grouping: Set(ids), by: short).mapValues(\.count)
        return Dictionary(uniqueKeysWithValues: Set(ids).map { id in
            (id, id == "unknown" || id.isEmpty ? "Unknown model" : counts[short(id)] == 1 ? short(id) : id)
        })
    }

    /// Hermes' platform names as the user reads them.
    static func source(_ source: String) -> String {
        switch source {
        case "lekora": return "Lekora chats"
        case "background": return "Background tasks"
        case "cron": return "Cron jobs"
        case "subagent": return "Helpers (sub-agents)"
        case "kanban": return "Board workers"
        case "cli": return "Terminal"
        case "local", "tui": return "Hermes app"
        case "oneshot": return "One-off runs"
        case "api_server": return "API"
        default:
            let words = source.replacingOccurrences(of: "_", with: " ")
            return words.prefix(1).uppercased() + words.dropFirst()
        }
    }

    static func symbol(_ source: String) -> String {
        switch source {
        case "background": return "gearshape"
        case "subagent": return "person.2"
        case "kanban": return "rectangle.split.3x1"
        case "local": return "desktopcomputer"
        case "oneshot": return "bolt"
        case "api_server": return LKAppGlyph.symbol(for: "api")
        default: return LKAppGlyph.symbol(for: source)
        }
    }

    // MARK: Accounts

    static func provider(_ slug: String) -> String {
        switch slug {
        case "openrouter": return "OpenRouter"
        case "aimlapi": return "AIML API"
        case "nous": return "Nous Portal"
        case "anthropic": return "Claude"
        case "openai-codex": return "OpenAI Codex"
        case "openai": return "OpenAI"
        case "gemini", "google": return "Google"
        default: return slug.prefix(1).uppercased() + slug.dropFirst()
        }
    }

    static func used(_ percent: Double) -> String {
        percent > 0 && percent < 1 ? "<1% used" : "\(percent < 100 ? min(Int(percent.rounded()), 99) : 100)% used"
    }

    /// Said beside the meter once it matters.
    static func level(_ level: LKAnalytics.Level) -> String? {
        switch level {
        case .fine: return nil
        case .close: return "Getting close to the limit"
        case .nearly: return "Nearly used up"
        case .usedUp: return "Used up"
        }
    }

    /// "Resets in 3 hours", "Resets Friday at 14:00", "Resets January 3"; nothing once it's past.
    static func resets(_ date: Date?, now: Date = Date()) -> String? {
        guard let date, date > now else { return nil }
        let minutes = Int((date.timeIntervalSince(now) / 60).rounded(.up))
        if minutes < 60 { return "Resets in \(minutes) \(minutes == 1 ? "minute" : "minutes")" }
        let hours = Int((Double(minutes) / 60).rounded())
        if hours < 24 { return "Resets in \(hours) \(hours == 1 ? "hour" : "hours")" }
        if hours < 24 * 6 { return "Resets \(date.formatted(.dateTime.weekday(.wide))) at \(date.formatted(date: .omitted, time: .shortened))" }
        return "Resets \(date.formatted(.dateTime.month(.wide).day()))"
    }

    /// What Lekora says for a provider with nothing to report; any other reason is worth reading.
    static let plainReason = "This provider doesn't report account spend to Hermes"

    /// "Claude: Account limits are only available for…", for the ones with a reason of their own.
    static func reason(_ account: AnalyticsReport.Account) -> String? {
        guard let reason = account.unavailable_reason, !reason.isEmpty, reason != plainReason else { return nil }
        return "\(provider(account.provider)): \(reason)"
    }

    /// The providers that report nothing, in one sentence.
    static func silent(_ accounts: [AnalyticsReport.Account]) -> String {
        var seen: Set<String> = []
        let names = accounts.map { provider($0.provider) }.filter { seen.insert($0).inserted }
        let list = names.formatted(.list(type: .and).locale(us))
        return "\(list) \(names.count == 1 ? "doesn't" : "don't") report usage to Hermes. For \(names.count == 1 ? "it" : "them"), go by the estimate above."
    }
}
