import SwiftUI

// The Cron Jobs pages' pieces (docs/scheduler.md), in Home's look: what goes where in the list, times in
// plain words, the cards, the form behind the editor, and choosing skills.

// MARK: - What goes where

/// The list by what matters: what failed, what's coming up by day, what's paused, what's finished.
enum ScheduleList {
    enum Health: Equatable {
        case fine, failed
        /// It ran, but the result didn't arrive.
        case undelivered
    }

    enum Place { case needsLook, comingUp, paused, finished }

    struct Day: Identifiable, Equatable {
        let title: String
        let jobs: [ScheduleJob]
        var id: String { title }
    }

    struct Sections: Equatable {
        var needsLook: [ScheduleJob] = []
        var comingUp: [Day] = []
        var paused: [ScheduleJob] = []
        var finished: [ScheduleJob] = []
        var comingUpCount: Int { comingUp.reduce(0) { $0 + $1.jobs.count } }
        var isEmpty: Bool { needsLook.isEmpty && comingUp.isEmpty && paused.isEmpty && finished.isEmpty }
    }

    static let unplanned = "No Time Yet"

    /// How the last run went.
    static func health(_ job: ScheduleJob) -> Health {
        if job.state == "error" { return .failed }
        guard let status = job.last_status else { return .fine }
        guard ["ok", "success", "completed"].contains(status) else { return .failed }
        return job.last_error == nil ? .fine : .undelivered
    }

    static func place(_ job: ScheduleJob) -> Place {
        let well = health(job) == .fine
        // Hermes switches a finished job off too, so this comes before "paused".
        if job.isFinished { return well ? .finished : .needsLook }
        if job.state == "error" { return .needsLook }
        // Paused on purpose: nothing to look at until it's resumed.
        if job.isPaused { return .paused }
        return well ? .comingUp : .needsLook
    }

    static func sections(_ jobs: [ScheduleJob], now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> Sections {
        func byTitle(_ a: ScheduleJob, _ b: ScheduleJob) -> Bool {
            let order = a.title.localizedCaseInsensitiveCompare(b.title)
            return order == .orderedSame ? a.key < b.key : order == .orderedAscending
        }
        func by(_ date: @escaping (ScheduleJob) -> Date?, soonest: Bool) -> (ScheduleJob, ScheduleJob) -> Bool {
            { a, b in
                switch (date(a), date(b)) {
                case let (x?, y?) where x != y: return soonest ? x < y : x > y
                case (_?, nil): return true
                case (nil, _?): return false
                default: return byTitle(a, b)
                }
            }
        }
        let places = Dictionary(grouping: jobs, by: place)
        var out = Sections()
        out.needsLook = (places[.needsLook] ?? []).sorted(by: by(\.lastRun, soonest: false))
        out.paused = (places[.paused] ?? []).sorted(by: byTitle)
        out.finished = (places[.finished] ?? []).sorted(by: by(\.lastRun, soonest: false))
        var days: [(title: String, jobs: [ScheduleJob])] = []
        for job in (places[.comingUp] ?? []).sorted(by: by(\.nextRun, soonest: true)) {
            // One that's due waits for the scheduler: that's today, whatever its time says.
            let title = job.nextRun.map { ScheduleWords.day(max($0, now), now: now, calendar: calendar, locale: locale) } ?? unplanned
            if days.last?.title == title { days[days.count - 1].jobs.append(job) } else { days.append((title, [job])) }
        }
        out.comingUp = days.map { Day(title: $0.title, jobs: $0.jobs) }
        return out
    }

    /// Search looks in the name, the instruction, when it runs, the agent and where results go.
    static func matches(_ job: ScheduleJob, _ query: String, agent: String) -> Bool {
        LKModelText.matches(query, in: [job.title, job.prompt, ScheduleWords.describe(job.schedule), agent, ScheduleWords.destination(job.deliver)])
    }
}

extension ScheduleJob {
    /// One of a kind across agents (a copied agent has the same jobs).
    var key: String { "\(profile_id)/\(id)" }
    var isFinished: Bool { state == "completed" }
    var canRun: Bool { !isPaused && !isFinished }
    /// A job that only runs a script has nothing to change here.
    var canEdit: Bool { !(script && prompt.isEmpty) }
    /// When it runs next; nothing while it's paused or finished.
    var nextRun: Date? { canRun ? next_run_at.flatMap(ScheduleWords.date(from:)) : nil }
    var lastRun: Date? { last_run_at.flatMap(ScheduleWords.date(from:)) }
}

// MARK: - Times in plain words

extension ScheduleWords {
    /// "Today", "Tomorrow", "Saturday" (the coming week), "Mon, Jan 5".
    static func day(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        switch days {
        case 0: return "Today"
        case 1: return "Tomorrow"
        case -1: return "Yesterday"
        case 2...6: return date.formatted(style.weekday(.wide))
        default:
            style = style.weekday(.abbreviated).month(.abbreviated).day()
            if abs(days) > 180 { style = style.year() }  // the coming January doesn't need its year
            return date.formatted(style)
        }
    }

    static func time(_ date: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute())
    }

    /// "Tomorrow at 9:00 AM".
    static func dayAndTime(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        "\(day(date, now: now, calendar: calendar, locale: locale)) at \(time(date, calendar: calendar, locale: locale))"
    }

    static func isDue(_ date: Date, now: Date = .now) -> Bool { date <= now.addingTimeInterval(30) }

    /// "in 2 hours", "3 days ago", counted from `now`; from a day on, by the calendar (Saturday is 2 days from Thursday).
    static func distance(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        if abs(date.timeIntervalSince(now)) < 60 { return date > now ? "in a moment" : "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        if abs(date.timeIntervalSince(now)) >= 86_400, abs(days) < 14 { return formatter.localizedString(from: DateComponents(day: days)) }
        // To the nearest minute or hour: 1 h 59 min is "2 hours", where the formatter alone says "1 hour".
        let away = date.timeIntervalSince(now), unit: Double = abs(away) < 3600 ? 60 : abs(away) < 86_400 ? 3600 : 86_400
        return formatter.localizedString(fromTimeInterval: (away / unit).rounded() * unit)
    }

    /// How the last run went ("Worked 3 hours ago"), or nil before the first.
    static func lastRun(_ job: ScheduleJob, now: Date = .now, locale: Locale = .current) -> String? {
        guard job.last_status != nil || ScheduleList.health(job) != .fine else { return nil }
        let ago = job.lastRun.map { " " + distance($0, now: now, locale: locale) } ?? ""
        switch ScheduleList.health(job) {
        case .fine: return "Worked" + ago
        case .failed: return "Failed" + ago
        case .undelivered: return "Ran\(ago), but the result didn't arrive"
        }
    }

    /// After Run Now: when, and where to look.
    static func runNowWords(_ deliver: String) -> String {
        let platform = deliver.split(separator: ":").first.map(String.init) ?? ""
        switch platform {
        case "lekora": return "Runs within a minute. The result comes to its Lekora chat."
        case "local", "", "origin": return "Runs within a minute. The result shows in its history."
        default: return "Runs within a minute. The result goes to \(destination(deliver))."
        }
    }
}

// MARK: - In the list

/// A cron job as a card: its agent, its name, when it runs, how it went, and the next time, big.
struct ScheduleCard: View {
    let job: ScheduleJob
    /// Whose it is (nil when the whole list is one agent's).
    let agentName: String?
    let palette: Int?
    var query = ""
    let now: Date
    /// In "Coming Up" the day is the heading, so the card says only the time.
    var underItsDay = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var big: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        HStack(alignment: .top, spacing: LK.Spacing.md) {
            if !big { LKAgentAvatar(id: job.profile_id, palette: palette, size: 40).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 5) {
                if big && underItsDay { nextTime(.leading) }
                Text(query.isEmpty ? AttributedString(job.title) : LKChatText.highlighted(job.title, query: query))
                    .font(LK.Typography.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(big ? 6 : 3)
                Text(ScheduleWords.describe(job.schedule))
                    .font(LK.Typography.subheadline)
                    .foregroundStyle(.secondary)
                lastRun
                if !underItsDay, let next = job.nextRun {
                    fact("Next: " + (ScheduleWords.isDue(next, now: now) ? "due now" : ScheduleWords.dayAndTime(next, now: now)), "clock", nil)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !big && underItsDay { nextTime(.trailing) }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func nextTime(_ side: HorizontalAlignment) -> some View {
        if let next = job.nextRun {
            let due = ScheduleWords.isDue(next, now: now)
            VStack(alignment: side, spacing: 1) {
                Text(due ? "Due now" : ScheduleWords.time(next))
                    .font(.system(.title3, design: .rounded).weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(due ? LK.Palette.accent : .primary)
                if !due {
                    Text(ScheduleWords.distance(next, now: now)).font(LK.Typography.caption).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .fixedSize()
        }
    }

    @ViewBuilder
    private var lastRun: some View {
        let words = ScheduleWords.lastRun(job, now: now)
        switch ScheduleList.health(job) {
        case .fine:
            LKFlow(spacing: 10, lineSpacing: 4) {
                if let words { fact(words, "checkmark.circle.fill", LK.Palette.success) } else { fact("Hasn't run yet", "circle.dashed", nil) }
                whose
            }
        case .failed, .undelivered:
            LKFlow(spacing: 10, lineSpacing: 4) {
                fact(words ?? "Failed", "exclamationmark.triangle.fill", LK.Palette.danger, strong: true)
                whose
            }
            if let error = job.last_error {
                Text(LKChatText.preview(error))
                    .font(LK.Typography.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(big ? 6 : 3)
            }
        }
    }

    @ViewBuilder
    private var whose: some View {
        if let agentName { Text(agentName).font(LK.Typography.caption).foregroundStyle(.secondary) }
    }

    private func fact(_ text: String, _ symbol: String, _ tint: Color?, strong: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: symbol).imageScale(.small).foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
            Text(text).foregroundStyle(strong ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        }
        .font(strong ? LK.Typography.subheadline.weight(.semibold) : LK.Typography.caption)
    }
}

// MARK: - On its page

/// One run in the history: how it went, when, and how long it took.
struct ScheduleRunCard: View {
    let run: ScheduleRun
    let now: Date
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title3) private var iconWidth: CGFloat = 28

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                // The words get the whole width.
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: LK.Spacing.sm) { icon; outcome }
                    moment
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: LK.Spacing.md) {
                    icon.frame(width: iconWidth)
                    VStack(alignment: .leading, spacing: 2) { outcome; moment }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
            }
        }
        .multilineTextAlignment(.leading)
        .lkSoftCard(tint: run.status == "failed" ? LK.Palette.danger : nil)
        .accessibilityElement(children: .combine)
    }

    private var icon: some View { Image(systemName: run.symbol).font(.title3).foregroundStyle(run.tint) }
    private var outcome: some View { Text(run.outcome).font(LK.Typography.body.weight(.semibold)).foregroundStyle(.primary) }
    private var moment: some View { Text(run.moment(now: now)).font(LK.Typography.subheadline).foregroundStyle(.secondary) }
}

extension ScheduleRun {
    var symbol: String {
        switch status {
        case "failed": return "exclamationmark.triangle.fill"
        case "running": return "bolt.circle.fill"
        default: return "checkmark.circle.fill"
        }
    }

    var tint: Color {
        switch status {
        case "failed": return LK.Palette.danger
        case "running": return LK.Palette.accent
        default: return LK.Palette.success
        }
    }

    var outcome: String { status == "failed" ? "Failed" : status == "running" ? "Running now" : "Worked" }

    /// "Today at 9:00 AM · took 12 min".
    func moment(now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        guard let started_at else { return "Time not kept" }
        let when = ScheduleWords.dayAndTime(Date(timeIntervalSince1970: started_at), now: now, calendar: calendar, locale: locale)
        guard status != "running", let ended_at, ended_at > started_at else { return when }
        return "\(when) · took \(KanbanBoard.duration(ended_at - started_at))"
    }
}

/// Text that can be long: the start of it, and Show More.
struct ScheduleLongText: View {
    let text: String
    var lines = 10
    @State private var open = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var long: Bool {
        text.count > lines * 55 || text.split(separator: "\n", omittingEmptySubsequences: false).count > lines
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(LKMessageBubble.markdown(text.trimmingCharacters(in: .whitespacesAndNewlines)))
                .lineLimit(long && !open ? lines : nil)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if long {
                Button {
                    withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) { open.toggle() }
                } label: {
                    Text(open ? "Show Less" : "Show More").font(LK.Typography.subheadline.weight(.semibold)).foregroundStyle(LK.Palette.accent)
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -10)
            }
        }
    }
}

// MARK: - The form

/// What the editor holds, and what it asks Hermes for.
struct ScheduleForm: Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case daily = "Every Day", weekdays = "Weekdays", days = "Chosen Days", every = "At Intervals", monthly = "Monthly",
             once = "Once", words = "In My Words"
        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .daily: return "sun.max"
            case .weekdays: return "briefcase"
            case .days: return "calendar.day.timeline.left"
            case .every: return "repeat"
            case .monthly: return "calendar"
            case .once: return "1.circle"
            case .words: return "text.bubble"
            }
        }
    }

    var name = ""
    var prompt = ""
    var kind = Kind.daily
    var everyCount = 1
    var everyHours = true
    var time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: .now) ?? .now
    var days: Set<Int> = [1]
    var monthDay = 1
    var onceAt = Date.now.addingTimeInterval(3600)
    var words = ""
    /// In Advanced: used instead of the choice when there is one.
    var cron = ""
    var limited = false
    var times = 1
    var deliver = "lekora"
    var model = ""
    /// Who runs the model, when it was picked from the list ("" for a typed ID).
    var provider = ""
    var skills: [String] = []

    init() {}

    init(_ job: ScheduleJob) {
        name = job.name ?? ""
        prompt = job.prompt
        deliver = Self.destination(of: job)
        model = job.model ?? ""
        provider = job.provider ?? ""
        skills = job.skills
        if let times = job.repeat.times, job.schedule.kind != "once" {
            limited = true
            self.times = times
        }
        show(job.schedule, text: ScheduleWords.text(for: job.schedule))
    }

    static func destination(of job: ScheduleJob) -> String { job.deliver.hasPrefix("lekora") ? "lekora" : job.deliver }

    /// Shows a schedule in the pickers when it fits one, else as words.
    mutating func show(_ when: ScheduleWhen, text: String) {
        switch ScheduleWords.choice(for: when) {
        case .every(let minutes)?:
            kind = .every
            everyHours = minutes % 60 == 0
            everyCount = everyHours ? minutes / 60 : minutes
        case .daily(let h, let m)?: kind = .daily; setTime(h, m)
        case .weekdays(let h, let m)?: kind = .weekdays; setTime(h, m)
        case .days(let d, let h, let m)?: kind = .days; days = d; setTime(h, m)
        // The 29th to 31st aren't in every month, nor in the picker: kept as they are.
        case .monthly(let day, let h, let m)? where day <= 28: kind = .monthly; monthDay = day; setTime(h, m)
        case .once(let date)?: kind = .once; onceAt = date
        default: kind = .words; words = text
        }
    }

    private mutating func setTime(_ h: Int, _ m: Int) {
        time = Calendar.current.date(bySettingHour: h, minute: m, second: 0, of: .now) ?? time
    }

    /// The most the stepper goes to (more when the job already has more).
    var everyLimit: Int { max(everyHours ? 168 : 59, everyCount) }

    var usesCron: Bool { !Self.oneLine(cron).isEmpty }

    /// What the pickers say; nil for own words.
    var choice: ScheduleWords.Choice? {
        let c = Calendar.current.dateComponents([.hour, .minute], from: time)
        let h = c.hour ?? 9, m = c.minute ?? 0
        switch kind {
        case .every: return .every(minutes: everyCount * (everyHours ? 60 : 1))
        case .daily: return .daily(hour: h, minute: m)
        case .weekdays: return .weekdays(hour: h, minute: m)
        case .days: return .days(days, hour: h, minute: m)
        case .monthly: return .monthly(day: monthDay, hour: h, minute: m)
        case .once: return .once(onceAt)
        case .words: return nil
        }
    }

    /// What Hermes is given; "" while something's missing.
    var scheduleText: String {
        if usesCron { return Self.oneLine(cron) }
        guard let choice else { return Self.oneLine(words) }
        if kind == .days && days.isEmpty { return "" }
        return choice.hermesSchedule()
    }

    var isOnce: Bool { kind == .once && !usesCron }
    var cleanPrompt: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var cleanName: String { Self.oneLine(name) }
    private var cleanModel: String { Self.oneLine(model) }
    /// These fields wrap at large text sizes, so Return can get into them.
    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }
    var isComplete: Bool { !cleanPrompt.isEmpty && !scheduleText.isEmpty }

    /// What's set in Advanced, said while it's folded away.
    var advancedWords: String? {
        var parts: [String] = []
        if usesCron { parts.append("Cron expression") }
        if limited && !isOnce { parts.append(times == 1 ? "Runs once" : "Runs \(times) times") }
        if deliver != "lekora" { parts.append(ScheduleWords.destination(deliver)) }
        if !cleanModel.isEmpty { parts.append(cleanModel.split(separator: "/").last.map(String.init) ?? cleanModel) }
        if !skills.isEmpty { parts.append(skills.count == 1 ? "1 skill" : "\(skills.count) skills") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    func made() -> ScheduleCreateData {
        ScheduleCreateData(name: cleanName.isEmpty ? nil : cleanName, prompt: cleanPrompt, schedule: scheduleText, deliver: deliver,
                           repeat: limited && !isOnce ? times : nil, model: cleanModel.isEmpty ? nil : cleanModel,
                           skills: skills.isEmpty ? nil : skills, provider: cleanModel.isEmpty || provider.isEmpty ? nil : provider)
    }

    /// Only what's different from the job as it is.
    func changes(from job: ScheduleJob) -> ScheduleChanges {
        var changes = ScheduleChanges()
        if cleanName != (job.name ?? "") { changes.name = cleanName }
        if cleanPrompt != job.prompt { changes.prompt = cleanPrompt }
        let wasOnce = job.schedule.kind == "once"
        let rescheduled = scheduleText != ScheduleWords.text(for: job.schedule)
        if rescheduled { changes.schedule = scheduleText }
        if deliver != Self.destination(of: job) { changes.deliver = deliver }
        // A one-off's single run is Hermes' own count, until it becomes a repeating one.
        let newTimes: Int? = limited ? times : nil
        if !isOnce, !wasOnce || rescheduled, newTimes != job.repeat.times { changes.repeatTimes = .some(newTimes) }
        if cleanModel != (job.model ?? "") || (!cleanModel.isEmpty && provider != (job.provider ?? "")) {
            changes.model = .some(cleanModel.isEmpty ? nil : cleanModel)
            changes.provider = cleanModel.isEmpty ? nil : provider
        }
        if skills != job.skills { changes.skills = skills }
        return changes
    }

    // MARK: Changed on both sides

    enum Field: String, CaseIterable {
        case name = "Name", prompt = "What to Do", schedule = "When", deliver = "Results", times = "Runs", model = "Model", skills = "Skills"
    }

    /// The fields you changed since you opened it.
    func changed(from opened: ScheduleJob) -> Set<Field> {
        let changes = self.changes(from: opened)
        var fields: Set<Field> = []
        if changes.name != nil { fields.insert(.name) }
        if changes.prompt != nil { fields.insert(.prompt) }
        if changes.schedule != nil { fields.insert(.schedule) }
        if changes.deliver != nil { fields.insert(.deliver) }
        if changes.repeatTimes != nil { fields.insert(.times) }
        if changes.model != nil { fields.insert(.model) }
        if changes.skills != nil { fields.insert(.skills) }
        return fields
    }

    /// What you changed that's different on the job now too.
    func clashes(opened: ScheduleJob, now: ScheduleJob) -> [EditClash] {
        let before = ScheduleForm(opened), newer = ScheduleForm(now)
        return Field.allCases.filter(changed(from: opened).contains).compactMap { field in
            let mine = says(field), theirs = newer.says(field)
            guard theirs != before.says(field), theirs != mine else { return nil }
            return EditClash(id: field.rawValue, title: field.rawValue, mine: reads(field), newer: newer.reads(field))
        }
    }

    /// Yours on top of the job as it is now, except where the newer one stays.
    func onto(_ now: ScheduleJob, opened: ScheduleJob, newer: Set<String>) -> ScheduleForm {
        keeping(changed(from: opened).filter { !newer.contains($0.rawValue) }, on: now)
    }

    /// When your last save (`sent`) reached the job, though its reply was lost: what you changed after it, on
    /// top of the job as it is now. nil when it didn't, or someone changed the same things since.
    func since(_ sent: ScheduleForm, opened: ScheduleJob, now: ScheduleJob) -> ScheduleForm? {
        let there = ScheduleForm(now)
        guard sent.changed(from: opened).allSatisfy({ sent.agrees(with: there, on: $0) }) else { return nil }
        return keeping(Set(Field.allCases.filter { !agrees(with: sent, on: $0) }), on: now)
    }

    /// The same model from another provider is another choice.
    private func agrees(with other: ScheduleForm, on field: Field) -> Bool {
        says(field) == other.says(field) && (field != .model || provider == other.provider)
    }

    /// These as they are here, everything else as the job is now.
    private func keeping(_ fields: Set<Field>, on now: ScheduleJob) -> ScheduleForm {
        var form = ScheduleForm(now)
        for field in fields {
            switch field {
            case .name: form.name = name
            case .prompt: form.prompt = prompt
            case .deliver: form.deliver = deliver
            case .times: form.limited = limited; form.times = times
            case .model: form.model = model; form.provider = provider
            case .skills: form.skills = skills
            case .schedule:
                form.kind = kind; form.everyCount = everyCount; form.everyHours = everyHours; form.time = time; form.days = days
                form.monthDay = monthDay; form.onceAt = onceAt; form.words = words; form.cron = cron
            }
        }
        return form
    }

    /// A field as it's kept, to compare.
    private func says(_ field: Field) -> String {
        switch field {
        case .name: return cleanName
        case .prompt: return cleanPrompt
        case .schedule: return scheduleText
        case .deliver: return deliver
        case .times: return limited && !isOnce ? "\(times)" : ""
        case .model: return cleanModel
        case .skills: return skills.joined(separator: "\n")
        }
    }

    /// A field as you read it.
    private func reads(_ field: Field) -> String {
        switch field {
        case .schedule:
            guard !usesCron, let choice else { return scheduleText }
            return ScheduleWords.describe(choice)
        case .deliver: return ScheduleWords.destination(deliver)
        case .times: return limited && !isOnce ? (times == 1 ? "1 run" : "\(times) runs") : "Goes on until you stop it"
        case .model: return cleanModel.isEmpty ? "The agent's own" : cleanModel
        case .skills: return skills.isEmpty ? "None extra" : skills.joined(separator: ", ")
        case .name, .prompt: return says(field)
        }
    }
}

/// Adding a cron job, once: a second one would run every time too.
@MainActor
final class ScheduleAdd: ObservableObject {
    private let adding = OneAdd()
    /// The agent's jobs before the first try.
    private var before: Set<String> = []
    var unsure: Bool { adding.unsure }

    func add(_ data: ScheduleCreateData, for agent: String, on gateway: GatewayClient) async throws -> ScheduleJob {
        if !unsure { before = Set(try await gateway.schedules(for: agent).map(\.id)) }
        return try await adding.add(on: gateway) {
            try await gateway.schedules(for: agent).first {
                !before.contains($0.id) && $0.prompt == data.prompt && (data.name == nil || $0.name == data.name)
            }
        } send: { id in
            var data = data
            data.request_id = id
            return try await gateway.createSchedule(data, for: agent)
        }
    }
}

// MARK: - Choosing skills

/// Skills the agent loads for this job: its own, or one typed by name.
struct ScheduleSkillsSheet: View {
    let gateway: GatewayClient
    let profileId: String
    let chosen: [String]
    let done: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var skills: [SkillInfo]?
    @State private var picked: [String] = []
    @State private var failure: String?
    @State private var query = ""

    private var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Names on the job that the agent's list doesn't have (or not yet) stay to be seen and taken off.
    private var others: [String] {
        guard skills != nil || failure != nil else { return [] }
        let known = Set((skills ?? []).filter(\.enabled).map(\.name))
        return picked.filter { !known.contains($0) && LKModelText.matches(words, in: [$0]) }
    }

    var body: some View {
        NavigationStack {
            LKPage(spacing: LK.Spacing.sm) {
                LKSearchField("Search skills", text: $query).padding(.bottom, 4)
                ForEach(others, id: \.self) { row($0, nil) }
                ForEach((skills ?? []).filter { $0.enabled && LKModelText.matches(words, in: [$0.name, $0.description]) }) { skill in
                    row(skill.name, skill.description)
                }
                if !words.isEmpty, !picked.contains(words), skills?.contains(where: { $0.name == words && $0.enabled }) != true {
                    LKPillButton("Add “\(words)” by name", systemImage: "plus") {
                        picked.append(words)
                        query = ""
                    }
                }
                if let failure {
                    LKEmpty.failed("Couldn't Load Skills", failure) { Task { await load() } }
                } else if skills == nil {
                    LKLoading()
                } else if skills?.isEmpty == true && picked.isEmpty {
                    LKEmpty("No Skills", "This agent has none yet.", symbol: "sparkles")
                }
            }
            .navigationTitle("Skills")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { done(picked); dismiss() } }
            }
            .task {
                picked = chosen
                await load()
            }
        }
    }

    private func load() async {
        failure = nil
        do { skills = try await gateway.skills(for: profileId) } catch { failure = error.localizedDescription }
    }

    private func row(_ name: String, _ words: String?) -> some View {
        let on = picked.contains(name)
        return Button {
            if on { picked.removeAll { $0 == name } } else { picked.append(name) }
        } label: {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(LK.Typography.body.weight(.semibold)).foregroundStyle(.primary)
                    if let words, !words.isEmpty {
                        Text(words).font(LK.Typography.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(on ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(.tertiary))
                    .contentTransition(.symbolEffect(.replace))
            }
            .lkSoftCard()
        }
        .buttonStyle(.lkPressable)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
