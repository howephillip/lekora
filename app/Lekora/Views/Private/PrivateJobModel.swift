import Combine
import Foundation

// Private jobs on the phone: work a private agent does later, on a schedule or right away (`private.job.*`,
// plugin/lekora/private_jobs.py). As all of Private: in memory only, gone at every lock and lost connection, and
// nothing here is ever written, cached or logged.

/// A job as the instance tells it.
struct PrivateJob: Codable, Equatable, Identifiable, Sendable, PrivateValue {
    struct Repeat: Codable, Equatable, Sendable {
        var times: Int? = nil
        var completed = 0
    }

    let id: String
    let profile_id: String
    /// The private chat its results go to.
    let chat_id: String
    var name: String? = nil
    let prompt: String
    /// `kind`: background (run once, when made), once, interval or cron.
    let schedule: ScheduleWhen
    /// scheduled | paused | completed
    var state: String
    var enabled: Bool
    var running: Bool
    var next_run_at: String? = nil
    var last_run_at: String? = nil
    /// ok | failed | stopped | interrupted
    var last_status: String? = nil
    var last_error: String? = nil
    var `repeat` = Repeat()

    var nextRun: Date? { next_run_at.flatMap(ScheduleWords.date(from:)) }
    var lastRun: Date? { last_run_at.flatMap(ScheduleWords.date(from:)) }
    /// Runs again and again.
    var repeats: Bool { schedule.kind == "interval" || schedule.kind == "cron" }
}

/// One thing a job reported: a message in its chat.
struct PrivateJobResult: Codable, Equatable, Identifiable, Sendable, PrivateValue {
    let seq: Int
    let chat_id: String
    let text: String
    let at: String
    var job_id: String? = nil

    var id: Int { seq }
    var date: Date? { PrivateDate.parse(at) }
}

/// What the New Job sheet holds.
struct PrivateJobDraft: Equatable, PrivateValue {
    enum When: String, CaseIterable, Identifiable, Sendable {
        case now = "Now", once = "Once", daily = "Every Day", weekdays = "Weekdays", every = "At Intervals",
             words = "In My Words"
        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .now: return "bolt"
            case .once: return "1.circle"
            case .daily: return "sun.max"
            case .weekdays: return "briefcase"
            case .every: return "repeat"
            case .words: return "text.bubble"
            }
        }
    }

    /// The instance's limit.
    static let maxPrompt = 20_000
    static let maxName = 200

    var name = ""
    var prompt = ""
    /// Where its results go. Its agent does the job.
    var chatId = ""
    var when = When.now
    var onceAt = Date.now.addingTimeInterval(3600)
    var time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: .now) ?? .now
    var everyHours = true
    var everyCount = 1
    var words = ""

    var cleanPrompt: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    var cleanName: String {
        name.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// What Hermes is given; nil: run now.
    var schedule: String? {
        let clock = Calendar.current.dateComponents([.hour, .minute], from: time)
        let h = clock.hour ?? 9, m = clock.minute ?? 0
        switch when {
        case .now: return nil
        case .once: return ScheduleWords.Choice.once(onceAt).hermesSchedule()
        case .daily: return ScheduleWords.Choice.daily(hour: h, minute: m).hermesSchedule()
        case .weekdays: return ScheduleWords.Choice.weekdays(hour: h, minute: m).hermesSchedule()
        case .every: return ScheduleWords.Choice.every(minutes: everyCount * (everyHours ? 60 : 1)).hermesSchedule()
        case .words: return words.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        }
    }

    var isComplete: Bool { !cleanPrompt.isEmpty && !chatId.isEmpty && schedule != "" }
}

@MainActor
final class PrivateJobModel: ObservableObject {
    /// In `private.list`'s capabilities when the instance can run private jobs.
    static let capability = "jobs"
    /// How many pages of a chat are read, at most, looking for a job's results.
    static let pagesPerLook = 5

    @Published private(set) var jobs: [PrivateJob] = []
    /// The list has been read since unlocking.
    @Published private(set) var loaded = false
    /// What a run has said so far, by job id.
    @Published private(set) var writing: [String: String] = [:]
    /// By job id, oldest first.
    @Published private(set) var results: [String: [PrivateJobResult]] = [:]
    /// By job id: the chat may hold older results, before this `seq`.
    @Published private(set) var earlier: [String: Int] = [:]
    /// Jobs with a request on its way, and which.
    @Published private(set) var sending: [String: String] = [:]

    private let transport: any PrivateTransport
    private weak var client: PrivateClient?
    private var watching: AnyCancellable?
    /// Goes up at every lock: an answer from before it is thrown away.
    private var generation = 0
    /// How often each job has been heard of, so an older answer doesn't replace newer news.
    private var heard: [String: Int] = [:]
    private var removed: Set<String> = []

    /// The same `transport` as `client`'s. It empties itself whenever the client locks.
    init(transport: any PrivateTransport, client: PrivateClient) {
        self.transport = transport
        self.client = client
        watching = client.$unlocked.sink { [weak self] unlocked in
            if !unlocked { self?.wipe() }
        }
    }

    func job(_ id: String) -> PrivateJob? { jobs.first { $0.id == id } }
    func jobs(in chatIds: Set<String>) -> [PrivateJob] { jobs.filter { chatIds.contains($0.chat_id) } }

    func wipe() {
        generation += 1
        jobs = []
        loaded = false
        writing = [:]
        results = [:]
        earlier = [:]
        sending = [:]
        heard = [:]
        removed = []
    }

    // MARK: - Requests

    func load() async throws {
        let before = heard
        let list = try await call("private.job.list", EmptyData(), JobList.self)
        // Heard of while the list was on its way: what's here is newer than what it says.
        let newer = Set(heard.filter { $0.value != before[$0.key] }.map(\.key))
        let mine = jobs.filter { newer.contains($0.id) }
        let listed = list.jobs.filter { job in !removed.contains(job.id) && !mine.contains { $0.id == job.id } }
        jobs = listed + mine
        for id in writing.keys where job(id)?.running != true {
            writing[id] = nil
        }
        loaded = true
    }

    /// Makes a job. With nothing under "When" it runs right away.
    @discardableResult
    func create(_ draft: PrivateJobDraft) async throws -> PrivateJob {
        let data = Create(chat_id: draft.chatId, prompt: draft.cleanPrompt, schedule: draft.schedule,
                          name: draft.cleanName.isEmpty ? nil : draft.cleanName)
        let made = try await call("private.job.create", data, JobResult.self, timeout: 90).job
        // The push that came with it can be newer.
        if job(made.id) == nil { put(made) }
        return job(made.id) ?? made
    }

    func run(_ id: String) async throws { try await change("private.job.run", id) }
    func pause(_ id: String) async throws { try await change("private.job.pause", id) }
    func resume(_ id: String) async throws { try await change("private.job.resume", id) }

    /// Ends the run that's under way (or waiting its turn). A repeating job keeps its schedule.
    func stop(_ id: String) async throws {
        try await one("private.job.stop", id) {
            _ = try await call("private.job.stop", JobID(job_id: id), JobStopped.self, timeout: 60)
            writing[id] = nil
        }
    }

    /// What it has already reported stays in its chat.
    func delete(_ id: String) async throws {
        try await one("private.job.delete", id) {
            do {
                _ = try await call("private.job.delete", JobID(job_id: id), JobID.self, timeout: 60)
            } catch let error as PrivateError where error.code == "UNKNOWN_JOB" {}
            remove(id)
        }
    }

    /// The job's newest results, from its chat's history.
    func loadResults(_ job: PrivateJob) async throws {
        try await read(job, before: nil)
    }

    func loadEarlier(_ job: PrivateJob) async throws {
        guard let before = earlier[job.id] else { return }
        try await read(job, before: before)
    }

    // MARK: - Pushes

    /// Every `private.*` push: the whole frame, as it came. What isn't about a job is left alone.
    func receive(_ frame: Data) {
        guard client?.unlocked == true,
              let type = (try? JSONDecoder().decode(Head.self, from: frame))?.type else { return }
        switch type {
        case "private.job.changed":
            guard var push: JobResult = Self.body(frame), !removed.contains(push.job.id) else { return }
            // The word sent as a run ends can still say "running"; its new `last_run_at` shows it's over.
            if let had = job(push.job.id), had.last_run_at != push.job.last_run_at { push.job.running = false }
            put(push.job)
        case "private.job.delta":
            guard let push: Delta = Self.body(frame), !removed.contains(push.job_id) else { return }
            writing[push.job_id] = push.text
        case "private.job.deleted":
            guard let push: JobID = Self.body(frame) else { return }
            remove(push.job_id)
        case "private.message":
            guard let push: MessagePush = Self.body(frame), let id = push.message.job_id,
                  !removed.contains(id) else { return }
            writing[id] = nil
            add([push.message], to: id)
        default:
            break
        }
    }

    // MARK: - Inside

    private func put(_ job: PrivateJob) {
        heard[job.id, default: 0] += 1
        if !job.running { writing[job.id] = nil }
        if let index = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[index] = job
        } else {
            jobs.append(job)
        }
    }

    private func remove(_ id: String) {
        removed.insert(id)
        jobs.removeAll { $0.id == id }
        writing[id] = nil
        results[id] = nil
        earlier[id] = nil
    }

    private func add(_ new: [PrivateJobResult], to id: String) {
        let seqs = Set(new.map(\.seq))
        results[id] = ((results[id] ?? []).filter { !seqs.contains($0.seq) } + new).sorted { $0.seq < $1.seq }
    }

    /// Pages back through the chat until something of this job's turns up.
    private func read(_ job: PrivateJob, before: Int?) async throws {
        var before = before
        var found: [PrivateJobResult] = []
        var more = true
        for _ in 0..<Self.pagesPerLook where more && found.isEmpty {
            let page = try await call("private.history", History(chat_id: job.chat_id, before: before, limit: 200),
                                      Page.self)
            found = page.messages.filter { $0.job_id == job.id }
            before = page.messages.map(\.seq).min()
            more = page.more && before != nil
        }
        guard !removed.contains(job.id) else { return }
        // Looking again for new ones mustn't forget how far back was read.
        let known = results[job.id]?.first?.seq
        add(found, to: job.id)
        if known == nil || (before ?? .max) <= (known ?? 0) {
            earlier[job.id] = more ? before : nil
        }
    }

    private func change(_ type: String, _ id: String) async throws {
        try await one(type, id) {
            let before = heard[id]
            let answer = try await call(type, JobID(job_id: id), JobResult.self, timeout: 60)
            if heard[id] == before { put(answer.job) }
        }
    }

    /// One request per job at a time.
    private func one(_ type: String, _ id: String, _ work: () async throws -> Void) async throws {
        guard sending[id] == nil else { return }
        let started = generation
        sending[id] = type
        defer { if started == generation { sending[id] = nil } }
        try await work()
    }

    private func call<T: Codable, R: Codable>(_ type: String, _ data: T, _ reply: R.Type,
                                              timeout: Double = 30) async throws -> R {
        guard client?.unlocked == true else { throw PrivateError.locked }
        let started = generation
        do {
            let answer = try await transport.sendPrivate(type: type, data: data, reply: reply, timeout: timeout)
            guard started == generation else { throw PrivateError.locked }
            return answer
        } catch {
            guard started == generation else { throw PrivateError.locked }
            // Never a decoding error's own words: they can quote what was read.
            let known = error as? PrivateError
                ?? (error is DecodingError ? .badAnswer
                    : PrivateError(code: "CLIENT", reason: "Something went wrong. Try again."))
            if known.code == PrivateError.locked.code { client?.connectionLost() }  // it says it's locked
            throw known
        }
    }

    private static func body<D: Codable>(_ frame: Data) -> D? {
        (try? JSONDecoder().decode(Frame<D>.self, from: frame))?.data
    }

    // MARK: - Shapes

    private struct Head: Codable { let type: String }
    private struct Frame<D: Codable>: Codable { let data: D }
    private struct JobID: Codable { let job_id: String }
    private struct JobList: Codable { let jobs: [PrivateJob] }
    private struct JobResult: Codable { var job: PrivateJob }
    private struct JobStopped: Codable { let job_id: String; let stopped: Bool }
    private struct Delta: Codable { let job_id: String; let text: String }
    private struct MessagePush: Codable { let message: PrivateJobResult }
    private struct Create: Codable {
        let chat_id: String
        let prompt: String
        let schedule: String?
        let name: String?
    }
    private struct History: Codable {
        let chat_id: String
        let before: Int?
        let limit: Int
    }
    private struct Page: Codable {
        let messages: [PrivateJobResult]
        let more: Bool
    }
}

/// A job in plain words.
enum PrivateJobWords {
    enum Tone: Equatable { case running, good, bad, quiet }

    struct Status: Equatable {
        let words: String
        let symbol: String
        let tone: Tone
    }

    static let afterRestart = "Jobs run while your phone is locked. After Hermes restarts, they wait until you open Private."

    /// Hermes' own answer to a time it can't read is a page of syntax: said plainly instead.
    static func problem(_ error: Error) -> String {
        let reason = PrivateWords.reason(error)
        guard (error as? PrivateError)?.code == "INVALID_SCHEDULE", reason.hasPrefix("Invalid") else { return reason }
        return "Hermes couldn’t read that time. Try “every monday 9am”, “every 2h” or “in 30m”."
    }

    static func title(_ job: PrivateJob) -> String {
        if let name = job.name, !name.isEmpty { return name }
        let first = job.prompt.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).first
        return first.map { String($0.prefix(60)) } ?? "Job"
    }

    static func schedule(_ job: PrivateJob) -> String {
        job.schedule.kind == "background" ? "Once, right away" : ScheduleWords.describe(job.schedule)
    }

    /// Where it stands now.
    static func status(_ job: PrivateJob, now: Date = .now, calendar: Calendar = .current,
                       locale: Locale = .current) -> Status {
        if job.running { return Status(words: "Running now", symbol: "bolt.circle.fill", tone: .running) }
        if !job.enabled { return Status(words: "Paused", symbol: "pause.circle", tone: .quiet) }
        if let next = job.nextRun {
            if ScheduleWords.isDue(next, now: now) {
                return Status(words: "Waiting to start", symbol: "clock", tone: .quiet)
            }
            let when = ScheduleWords.dayAndTime(next, now: now, calendar: calendar, locale: locale)
            return Status(words: "Next: " + when, symbol: "clock", tone: .quiet)
        }
        switch job.last_status {
        case "ok": return Status(words: "Done", symbol: "checkmark.circle.fill", tone: .good)
        case "failed": return Status(words: "Failed", symbol: "exclamationmark.triangle.fill", tone: .bad)
        case "stopped": return Status(words: "Stopped", symbol: "stop.circle", tone: .quiet)
        case "interrupted": return Status(words: "Interrupted by a restart", symbol: "exclamationmark.triangle.fill", tone: .bad)
        default: return Status(words: "Finished", symbol: "checkmark.circle", tone: .quiet)
        }
    }

    /// A run is under way, or waiting for its turn.
    static func canStop(_ job: PrivateJob, now: Date = .now) -> Bool {
        job.running || (job.enabled && job.nextRun.map { ScheduleWords.isDue($0, now: now) } == true)
    }

    /// How the last run of a job that goes on went, when it didn't go well.
    static func trouble(_ job: PrivateJob) -> String? {
        guard job.nextRun != nil, !job.running else { return nil }
        switch job.last_status {
        case "failed": return "The last run failed"
        case "interrupted": return "A restart interrupted the last run"
        default: return nil
        }
    }

    /// What's running first, then what needs a look, what's coming up, paused and finished.
    static func ordered(_ jobs: [PrivateJob], now: Date = .now) -> [PrivateJob] {
        func place(_ job: PrivateJob) -> Int {
            if job.running { return 0 }
            if status(job, now: now).tone == .bad || trouble(job) != nil { return 1 }
            if !job.enabled { return 3 }
            return job.nextRun != nil ? 2 : 4
        }
        return jobs.sorted { a, b in
            let x = place(a), y = place(b)
            if x != y { return x < y }
            if x == 2, a.nextRun != b.nextRun { return (a.nextRun ?? .distantFuture) < (b.nextRun ?? .distantFuture) }
            if a.lastRun != b.lastRun { return (a.lastRun ?? .distantPast) > (b.lastRun ?? .distantPast) }
            return a.id < b.id
        }
    }

    /// Under "Jobs" on a project's page.
    static func summary(_ jobs: [PrivateJob]) -> String {
        if jobs.isEmpty { return "Have an agent work later, or on a schedule" }
        let running = jobs.filter(\.running).count
        if running > 0 { return "\(running) running now" }
        let bad = jobs.filter { status($0).tone == .bad || trouble($0) != nil }.count
        if bad > 0 { return bad == 1 ? "1 needs a look" : "\(bad) need a look" }
        return PrivateWords.count(jobs.count, "job")
    }

    /// A result without the line naming its job, which the page it's on already says.
    static func body(_ text: String) -> String {
        guard text.hasPrefix("Job “"), let end = text.range(of: "”\n\n") else { return text }
        return String(text[end.upperBound...])
    }
}
