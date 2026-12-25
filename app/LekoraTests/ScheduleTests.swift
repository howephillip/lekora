import XCTest
@testable import Lekora

/// Schedules (docs/scheduler.md).
final class ScheduleTests: XCTestCase {
    private let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private let en = Locale(identifier: "en_US")

    func testPickersMakeHermesSchedules() {
        XCTAssertEqual(ScheduleWords.Choice.every(minutes: 120).hermesSchedule(), "every 2h")
        XCTAssertEqual(ScheduleWords.Choice.every(minutes: 15).hermesSchedule(), "every 15m")
        XCTAssertEqual(ScheduleWords.Choice.daily(hour: 7, minute: 30).hermesSchedule(), "30 7 * * *")
        XCTAssertEqual(ScheduleWords.Choice.weekdays(hour: 9, minute: 0).hermesSchedule(), "0 9 * * 1-5")
        XCTAssertEqual(ScheduleWords.Choice.days([4, 1], hour: 8, minute: 5).hermesSchedule(), "5 8 * * 1,4")
        XCTAssertEqual(ScheduleWords.Choice.monthly(day: 1, hour: 9, minute: 0).hermesSchedule(), "0 9 1 * *")
        let date = utc.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 9, minute: 0))!
        XCTAssertEqual(ScheduleWords.Choice.once(date).hermesSchedule(calendar: utc), "2026-12-01T09:00")
    }

    func testHermesSchedulesReadBackAsPickers() {
        XCTAssertEqual(ScheduleWords.choice(for: ScheduleWhen(kind: "interval", display: "every 120m", minutes: 120)), .every(minutes: 120))
        XCTAssertEqual(ScheduleWords.choice(for: ScheduleWhen(kind: "cron", display: "0 6 * * *", expr: "0 6 * * *")), .daily(hour: 6, minute: 0))
        XCTAssertEqual(ScheduleWords.choice(for: ScheduleWhen(kind: "cron", display: "x", expr: "0 9 * * 1-5")), .weekdays(hour: 9, minute: 0))
        XCTAssertEqual(ScheduleWords.choice(for: ScheduleWhen(kind: "cron", display: "x", expr: "0 7 * * 0")), .days([0], hour: 7, minute: 0))
        XCTAssertEqual(ScheduleWords.choice(for: ScheduleWhen(kind: "cron", display: "x", expr: "0 7 * * 7")), .days([0], hour: 7, minute: 0),
                       "7 is Sunday too")
        XCTAssertEqual(ScheduleWords.choice(for: ScheduleWhen(kind: "cron", display: "x", expr: "15 9 1 * *")), .monthly(day: 1, hour: 9, minute: 15))
        XCTAssertNil(ScheduleWords.choice(for: ScheduleWhen(kind: "cron", display: "x", expr: "*/5 9-17 * * 1-5")), "edited as words")
        XCTAssertEqual(ScheduleWords.text(for: ScheduleWhen(kind: "cron", display: "x", expr: "*/5 9-17 * * 1-5")), "*/5 9-17 * * 1-5")
        XCTAssertEqual(ScheduleWords.text(for: ScheduleWhen(kind: "interval", display: "every 120m", minutes: 120)), "every 2h")
    }

    func testSchedulesInPlainWords() {
        func say(_ when: ScheduleWhen) -> String { ScheduleWords.describe(when, calendar: utc, locale: en) }
        XCTAssertEqual(say(ScheduleWhen(kind: "interval", display: "every 120m", minutes: 120)), "Every 2 hours")
        XCTAssertEqual(say(ScheduleWhen(kind: "interval", display: "every 60m", minutes: 60)), "Every hour")
        XCTAssertEqual(say(ScheduleWhen(kind: "interval", display: "every 5m", minutes: 5)), "Every 5 minutes")
        XCTAssertEqual(say(ScheduleWhen(kind: "cron", display: "0 6 * * *", expr: "0 6 * * *")), "Every day at 6:00\u{202F}AM")
        XCTAssertEqual(say(ScheduleWhen(kind: "cron", display: "x", expr: "0 9 * * 1-5")), "Weekdays at 9:00\u{202F}AM")
        XCTAssertEqual(say(ScheduleWhen(kind: "cron", display: "x", expr: "30 8 * * 1,4")), "Mondays and Thursdays at 8:30\u{202F}AM")
        XCTAssertEqual(say(ScheduleWhen(kind: "cron", display: "x", expr: "0 9 1 * *")), "Monthly on the 1st at 9:00\u{202F}AM")
        XCTAssertEqual(say(ScheduleWhen(kind: "cron", display: "*/5 9-17 * * 1-5", expr: "*/5 9-17 * * 1-5")), "*/5 9-17 * * 1-5",
                       "anything else: as Hermes says it")
        XCTAssertEqual(ScheduleWords.destination("lekora:carl"), "Lekora chat")
        XCTAssertEqual(ScheduleWords.destination("local"), "Kept on the instance")
        XCTAssertEqual(ScheduleWords.destination("telegram:-1003903675131:174"), "Telegram")
        XCTAssertNotNil(ScheduleWords.date(from: "2026-11-17T19:11:42.119047-06:00"), "Hermes' times, with fractions")
        XCTAssertNotNil(ScheduleWords.date(from: "2026-11-18T06:00:00-06:00"))
    }

    func testNextTimes() {
        let first = Date(timeIntervalSince1970: 1_794_960_000)
        let every2h = ScheduleWhen(kind: "interval", display: "every 120m", minutes: 120)
        XCTAssertEqual(ScheduleWords.nextTimes(every2h, first: first, preview: [first.addingTimeInterval(60)]),
                       [first, first.addingTimeInterval(7200), first.addingTimeInterval(14_400)],
                       "counted on from Hermes' next run, not from when the page opened")
        let once = ScheduleWhen(kind: "once", display: "once", run_at: "x")
        XCTAssertEqual(ScheduleWords.nextTimes(once, first: first, preview: []), [first])
        let cron = ScheduleWhen(kind: "cron", display: "x", expr: "0 9 * * *")
        let later = [first, first.addingTimeInterval(86_400), first.addingTimeInterval(172_800)]
        XCTAssertEqual(ScheduleWords.nextTimes(cron, first: first, preview: later), later, "no doubles")
    }

    // MARK: - The list by what matters

    /// Thursday, Dec 24, 2026, 10:00 UTC.
    private var thursday: Date { utc.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 10))! }

    private func job(_ id: String, _ fields: [String: Any] = [:], agent: String = "carl") throws -> ScheduleJob {
        var json: [String: Any] = ["id": id, "profile_id": agent, "name": id, "prompt": "Do it",
                                   "schedule": ["kind": "cron", "display": "0 9 * * *", "expr": "0 9 * * *"],
                                   "state": "scheduled", "enabled": true, "deliver": "lekora:carl",
                                   "repeat": ["times": NSNull(), "completed": 0], "skills": [String](), "script": false]
        json.merge(fields) { $1 }
        return try JSONDecoder().decode(ScheduleJob.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testTheListIsByWhatMatters() throws {
        let jobs = [
            try job("later", ["next_run_at": "2027-01-05T09:00:00Z"]),
            try job("tomorrow", ["next_run_at": "2026-12-25T09:00:00Z", "last_status": "ok"]),
            try job("evening", ["next_run_at": "2026-12-24T18:00:00Z"]),
            try job("due", ["next_run_at": "2026-12-23T23:59:00Z"]),
            try job("saturday", ["next_run_at": "2026-12-26T09:00:00Z"]),
            try job("no time"),
            try job("failed", ["last_status": "error", "last_error": "No key", "next_run_at": "2026-12-25T09:00:00Z", "last_run_at": "2026-12-24T09:00:00Z"]),
            try job("undelivered", ["last_status": "ok", "last_error": "Telegram said no", "last_run_at": "2026-12-23T09:00:00Z"]),
            try job("paused", ["state": "paused", "enabled": false, "last_status": "error"]),
            try job("done", ["state": "completed", "enabled": false, "last_status": "ok"]),
            try job("failed once", ["state": "completed", "enabled": false, "last_status": "error"]),
        ]
        let s = ScheduleList.sections(jobs, now: thursday, calendar: utc, locale: en)
        XCTAssertEqual(s.needsLook.map(\.id), ["failed", "undelivered", "failed once"], "newest trouble first")
        XCTAssertEqual(s.comingUp.map(\.title), ["Today", "Tomorrow", "Saturday", "Tue, Jan 5", ScheduleList.unplanned])
        XCTAssertEqual(s.comingUp.first?.jobs.map(\.id), ["due", "evening"], "one that's due is today's, soonest first")
        XCTAssertEqual(s.comingUpCount, 6)
        XCTAssertEqual(s.paused.map(\.id), ["paused"], "paused on purpose isn't trouble")
        XCTAssertEqual(s.finished.map(\.id), ["done"], "Hermes switches a finished job off: that isn't paused")
        XCTAssertTrue(ScheduleList.sections([], now: thursday).isEmpty)
    }

    func testTheSameJobOnTwoAgentsIsTwoJobs() throws {
        XCTAssertNotEqual(try job("a", agent: "carl").key, try job("a", agent: "default").key)
    }

    func testOnlyAWorkingJobRunsNow() throws {
        XCTAssertTrue(try job("a").canRun)
        XCTAssertFalse(try job("a", ["state": "paused"]).canRun)
        XCTAssertFalse(try job("a", ["state": "completed"]).canRun)
        XCTAssertNil(try job("a", ["state": "paused", "next_run_at": "2026-12-25T09:00:00Z"]).nextRun, "a paused job has no next run")
        XCTAssertFalse(try job("a", ["script": true, "prompt": ""]).canEdit)
        XCTAssertTrue(try job("a", ["script": true]).canEdit)
    }

    func testSearchLooksEverywhere() throws {
        let one = try job("Morning inbox", ["prompt": "Summarise my email", "deliver": "telegram:1"])
        for words in ["inbox", "EMAIL summ", "every day", "carl", "telegram", ""] {
            XCTAssertTrue(ScheduleList.matches(one, words, agent: "Carl"), words)
        }
        XCTAssertFalse(ScheduleList.matches(one, "golf", agent: "Carl"))
    }

    func testDaysAndDistancesInPlainWords() throws {
        func day(_ d: Int, _ month: Int = 12) -> String {
            ScheduleWords.day(utc.date(from: DateComponents(year: 2026, month: month, day: d, hour: 1))!, now: thursday, calendar: utc, locale: en)
        }
        XCTAssertEqual([day(23), day(24), day(25), day(30), day(31)], ["Yesterday", "Today", "Tomorrow", "Wednesday", "Thu, Dec 31"])
        XCTAssertEqual(day(21), "Mon, Dec 21", "a past weekday isn't mistaken for the coming one")
        XCTAssertEqual(ScheduleWords.dayAndTime(thursday, now: thursday, calendar: utc, locale: en), "Today at 10:00\u{202F}AM")
        XCTAssertEqual(ScheduleWords.distance(thursday.addingTimeInterval(7200), now: thursday, locale: en), "in 2 hours")
        XCTAssertEqual(ScheduleWords.distance(thursday.addingTimeInterval(7140), now: thursday, locale: en), "in 2 hours", "1 h 59 min")
        XCTAssertEqual(ScheduleWords.distance(thursday.addingTimeInterval(1500), now: thursday, locale: en), "in 25 minutes")
        XCTAssertEqual(ScheduleWords.distance(thursday.addingTimeInterval(46 * 3600), now: thursday, calendar: utc, locale: en), "in 2 days",
                       "Saturday morning, seen on Thursday")
        XCTAssertEqual(ScheduleWords.distance(thursday.addingTimeInterval(-25 * 3600), now: thursday, calendar: utc, locale: en), "1 day ago")
        XCTAssertEqual(ScheduleWords.day(thursday.addingTimeInterval(400 * 86_400), now: thursday, calendar: utc, locale: en), "Fri, Jan 28, 2028")
        XCTAssertEqual(ScheduleWords.distance(thursday.addingTimeInterval(-20), now: thursday, locale: en), "just now")

        let ran: [String: Any] = ["last_status": "ok", "last_run_at": "2026-12-24T07:00:00Z"]
        XCTAssertEqual(ScheduleWords.lastRun(try job("a", ran), now: thursday, locale: en), "Worked 3 hours ago")
        XCTAssertEqual(ScheduleWords.lastRun(try job("a", ran.merging(["last_status": "error"]) { $1 }), now: thursday, locale: en), "Failed 3 hours ago")
        XCTAssertEqual(ScheduleWords.lastRun(try job("a", ran.merging(["last_error": "no"]) { $1 }), now: thursday, locale: en),
                       "Ran 3 hours ago, but the result didn't arrive")
        XCTAssertNil(ScheduleWords.lastRun(try job("a")), "before the first run")
        XCTAssertTrue(ScheduleWords.runNowWords("lekora:carl").contains("Lekora chat"))
        XCTAssertTrue(ScheduleWords.runNowWords("telegram:1").contains("goes to Telegram"))

        let start = thursday.timeIntervalSince1970
        let run = ScheduleRun(id: "r", started_at: start, ended_at: start + 720, status: "ok", title: nil)
        XCTAssertEqual(run.moment(now: thursday, calendar: utc, locale: en), "Today at 10:00\u{202F}AM · took 12 min")
    }

    // MARK: - The editor's form

    func testTheFormMakesWhatHermesGets() throws {
        var form = ScheduleForm()
        XCTAssertFalse(form.isComplete, "it needs something to do")
        form.prompt = " Summarise my inbox "
        form.show(ScheduleWhen(kind: "cron", display: "x", expr: "0 9 * * 1-5"), text: "0 9 * * 1-5")
        XCTAssertEqual(form.kind, .weekdays)
        var made = form.made()
        XCTAssertEqual(made.prompt, "Summarise my inbox")
        XCTAssertEqual(made.schedule, "0 9 * * 1-5")
        XCTAssertEqual(made.deliver, "lekora")
        XCTAssertNil(made.name)
        XCTAssertNil(made.repeat)
        XCTAssertNil(made.skills)
        XCTAssertNil(form.advancedWords)

        form.kind = .days
        form.days = []
        XCTAssertFalse(form.isComplete, "a day must be chosen")
        form.cron = " */5 9-17 * * 1-5\n"
        XCTAssertEqual(form.scheduleText, "*/5 9-17 * * 1-5", "a cron expression goes before the choice")
        form.cron = ""
        form.kind = .words
        form.words = "every monday 8am"
        form.limited = true
        form.times = 3
        form.skills = ["golf"]
        form.deliver = "local"
        made = form.made()
        XCTAssertEqual(made.schedule, "every monday 8am")
        XCTAssertEqual(made.repeat, 3)
        XCTAssertEqual(form.advancedWords, "Runs 3 times · Kept on the instance · 1 skill", "said while Advanced is folded")
        form.kind = .once
        XCTAssertNil(form.made().repeat, "once is once")
    }

    func testOpeningAndSavingChangesNothing() throws {
        let shapes: [[String: Any]] = [
            ["kind": "cron", "display": "x", "expr": "0 9 * * *"], ["kind": "cron", "display": "x", "expr": "0 9 * * 1,4"],
            ["kind": "cron", "display": "x", "expr": "0 9 31 * *"], ["kind": "cron", "display": "x", "expr": "*/5 9-17 * * *"],
            ["kind": "interval", "display": "every 90m", "minutes": 90], ["kind": "interval", "display": "every 2h", "minutes": 120],
            ["kind": "once", "display": "once", "run_at": "2026-12-25T09:00:00Z"]]
        for shape in shapes {
            let one = try job("a", ["schedule": shape, "deliver": "telegram:1", "model": "x/y", "skills": ["golf"], "repeat": ["times": 5, "completed": 1]])
            XCTAssertTrue(ScheduleForm(one).changes(from: one).isEmpty, "\(shape)")
        }
        let last = try job("a", ["schedule": ["kind": "cron", "display": "x", "expr": "0 9 31 * *"]])
        XCTAssertEqual(ScheduleForm(last).kind, .words, "the 31st isn't in the picker: it isn't turned into the 28th")
    }

    func testAOneOffMadeRepeatingGoesOn() throws {
        let once = try job("a", ["schedule": ["kind": "once", "display": "once", "run_at": "2026-12-25T09:00:00Z"], "repeat": ["times": 1, "completed": 0]])
        var form = ScheduleForm(once)
        XCTAssertFalse(form.limited)
        form.kind = .daily
        let changes = form.changes(from: once)
        XCTAssertNotNil(changes.schedule)
        XCTAssertEqual(changes.repeatTimes, .some(nil), "not only one run any more")
    }

    func testChangesSayOnlyWhatChanged() throws {
        var changes = ScheduleChanges(name: "Morning")
        changes.repeatTimes = .some(nil)
        changes.model = .some(nil)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(changes)) as? [String: Any]
        XCTAssertEqual(json?["name"] as? String, "Morning")
        XCTAssertTrue(json?["repeat"] is NSNull, "forever, said on purpose")
        XCTAssertTrue(json?["model"] is NSNull, "the agent's own model, said on purpose")
        XCTAssertNil(json?["prompt"], "unchanged parts aren't sent")
        XCTAssertTrue(ScheduleChanges().isEmpty)
    }

    @MainActor
    func testEveryActionAgainstTheInstance() async throws {
        let host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"],
                         ["profile_id": "carl", "name": "Carl", "avatar": "sparkles"]]
        try await host.start()
        defer { host.stop() }
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()

        let preview = try await gateway.previewSchedule("0 9 * * 1-5")
        XCTAssertEqual(preview.next.count, 2)
        do {
            _ = try await gateway.previewSchedule("whenever")
            XCTFail("Hermes can't read that")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "INVALID_SCHEDULE")
            XCTAssertTrue(error.localizedDescription.contains("every 30m"), "Hermes' hint is shown")
        }

        let draft = try await gateway.draftSchedule("every weekday at 8, my inbox", for: "carl")
        XCTAssertEqual(draft.name, "Morning inbox")
        XCTAssertEqual(ScheduleWords.choice(for: draft.preview.when), .weekdays(hour: 8, minute: 0), "a draft fills the pickers")
        XCTAssertEqual(host.received.last { $0["type"] as? String == "schedule.draft" }?["profile_id"] as? String, "carl")

        let made = try await gateway.createSchedule(ScheduleCreateData(name: "Morning", prompt: "Summarise my inbox",
                                                                      schedule: "0 9 * * 1-5", deliver: "lekora"), for: "carl")
        XCTAssertEqual(made.deliver, "lekora:carl")
        XCTAssertEqual(ScheduleWords.destination(made.deliver), "Lekora chat")
        let all = try await gateway.schedules()
        XCTAssertEqual(all.map(\.profile_id), ["carl"], "every agent's, from the menu")
        let carls = try await gateway.schedules(for: "carl")
        XCTAssertEqual(carls.first?.title, "Morning")

        var changes = ScheduleChanges(schedule: "every 2h")
        changes.repeatTimes = .some(3)
        let edited = try await gateway.updateSchedule(made.id, changes, for: "carl")
        XCTAssertEqual(edited.schedule.minutes, 120)
        XCTAssertEqual(edited.repeat.times, 3)

        let paused = try await gateway.scheduleAction("pause", made.id, for: "carl")
        XCTAssertTrue(paused.isPaused)
        do {
            _ = try await gateway.scheduleAction("run", made.id, for: "carl")
            XCTFail("a paused schedule isn't run")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "SCHEDULE_REFUSED")
        }
        let resumed = try await gateway.scheduleAction("resume", made.id, for: "carl")
        XCTAssertFalse(resumed.isPaused)
        try await gateway.scheduleAction("run", made.id, for: "carl")

        let runs = try await gateway.scheduleRuns(made.id, for: "carl")
        XCTAssertEqual(runs.map(\.status), ["ok", "failed"])
        let output = try await gateway.scheduleOutput(made.id, run: runs[0].id, for: "carl")
        XCTAssertEqual(output, "Three new emails.")

        try await gateway.deleteSchedule(made.id, for: "carl")
        let none = try await gateway.schedules()
        XCTAssertTrue(none.isEmpty)
    }

    @MainActor
    func testChangesElsewhereAreHeard() async throws {
        let host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        try await host.start()
        defer { host.stop() }
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        let before = gateway.schedulesChanges
        host.sendSchedulesChanged(profile: "default")
        for _ in 0..<50 where gateway.schedulesChanges == before {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(gateway.schedulesChanges, before + 1)
        XCTAssertEqual(gateway.lastSchedulesChange, "default")
    }

    // MARK: - Trying again, and changed on both sides

    @MainActor
    func testACronJobWhoseReplyWasLostIsNotAddedTwice() async throws {
        let host = try FakeHost()
        try await host.start()
        defer { host.stop() }
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        let wish = ScheduleCreateData(name: "Morning", prompt: "Summarise my inbox", schedule: "every 2h", deliver: "lekora")
        _ = try await gateway.createSchedule(wish, for: "carl")

        let form = ScheduleAdd()
        host.loseReplies = ["schedule.create"]
        do {
            _ = try await form.add(wish, for: "carl", on: gateway)
            XCTFail("the reply was lost")
        } catch {}
        XCTAssertTrue(form.unsure)
        let back = await gateway.comesBack()
        XCTAssertTrue(back)
        let found = try await form.add(wish, for: "carl", on: gateway)
        XCTAssertEqual(found.id, "j2", "the one just added, not the older one with the same words")
        XCTAssertEqual(host.received(type: "schedule.create").count, 2, "one before, one now")
        let id = (host.received(type: "schedule.create").last?["data"] as? [String: Any])?["request_id"] as? String
        XCTAssertNotNil(id)
    }

    func testAJobChangedOnBothSides() throws {
        let opened = try job("a"), now = try job("a", ["name": "Theirs", "prompt": "Their words", "skills": ["golf"]])
        var form = ScheduleForm(opened)
        form.name = "Mine"
        XCTAssertEqual(form.changes(from: opened), ScheduleChanges(name: "Mine"), "only what you changed")
        XCTAssertEqual(form.clashes(opened: opened, now: now).map(\.id), ["Name"])
        let mine = form.onto(now, opened: opened, newer: [])
        XCTAssertEqual(mine.changes(from: now), ScheduleChanges(name: "Mine"), "their words and skills stay")
        XCTAssertTrue(form.onto(now, opened: opened, newer: ["Name"]).changes(from: now).isEmpty)
        form = ScheduleForm(opened)
        form.kind = .weekdays
        XCTAssertEqual(form.clashes(opened: opened, now: now), [], "different things changed")
        XCTAssertNotNil(form.onto(now, opened: opened, newer: []).changes(from: now).schedule)
    }

    func testYourOwnLostSaveIsntSomeoneElsesChange() throws {
        let opened = try job("a")
        var sent = ScheduleForm(opened)
        sent.name = "Mine"
        XCTAssertNil(sent.since(sent, opened: opened, now: opened), "it didn't arrive")
        XCTAssertNil(sent.since(sent, opened: opened, now: try job("a", ["name": "Theirs"])), "someone wrote over it: asked about")
        // It arrived, and someone changed something else since.
        let now = try job("a", ["name": "Mine", "prompt": "Their words"])
        XCTAssertEqual(sent.since(sent, opened: opened, now: now)?.changes(from: now).isEmpty, true, "nothing left to send")
        var later = sent
        later.name = "Mine, again"
        XCTAssertEqual(later.since(sent, opened: opened, now: now)?.changes(from: now), ScheduleChanges(name: "Mine, again"))
        XCTAssertEqual(ScheduleForm(opened).since(sent, opened: opened, now: now)?.changes(from: now), ScheduleChanges(name: "a"),
                       "going back to the old name is a change too")
    }

    func testTheSameModelFromAnotherProviderIsAnotherChoice() throws {
        let opened = try job("a", ["model": "gpt-x", "provider": "openai"])
        var sent = ScheduleForm(opened)
        sent.provider = "openrouter"
        XCTAssertNil(sent.since(sent, opened: opened, now: opened), "it isn't there yet")
        XCTAssertNotNil(sent.since(sent, opened: opened, now: try job("a", ["model": "gpt-x", "provider": "openrouter"])))
    }

    func testAPickedModelTakesItsProviderAlong() throws {
        var form = ScheduleForm(try job("a"))
        form.model = "gpt-x"
        form.provider = "openai"
        let changes = form.changes(from: try job("a"))
        XCTAssertEqual(changes.model, .some("gpt-x"))
        XCTAssertEqual(changes.provider, "openai")
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(changes)) as? [String: Any]
        XCTAssertNil(sent?["provider"], "an older plugin refuses a change it doesn't know: it goes beside them")
    }
}
