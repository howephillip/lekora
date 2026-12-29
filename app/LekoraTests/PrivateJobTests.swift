import XCTest
@testable import Lekora

/// Private jobs on the phone (`private.job.*`), against a stand-in instance.
@MainActor
final class PrivateJobTests: XCTestCase {
    private var fake: FakePrivateTransport!
    private var client: PrivateClient!
    private var model: PrivateJobModel!

    private let chatId = "harbor.p-" + String(repeating: "a", count: 32)
    private let jobId = "pj_" + String(repeating: "c", count: 32)

    override func setUp() async throws {
        fake = FakePrivateTransport()
        client = PrivateClient(transport: fake)
        model = PrivateJobModel(transport: fake, client: client)
        try await client.unlock("123456")
    }

    // MARK: - Shapes

    private func jobJSON(_ id: String? = nil, chat: String? = nil, running: Bool = false, state: String = "scheduled",
                         enabled: Bool = true, next: String? = "2030-01-01T09:00:00+00:00",
                         status: String? = nil, kind: String = "cron") -> [String: Any] {
        var job: [String: Any] = [
            "id": id ?? jobId, "instance_id": "i", "profile_id": "harbor", "chat_id": chat ?? chatId,
            "name": NSNull(), "prompt": "Watch the price\nand say", "state": state, "enabled": enabled,
            "schedule": ["kind": kind, "display": "Now"], "running": running,
            "next_run_at": NSNull(), "last_run_at": NSNull(), "last_status": NSNull(),
            "last_error": NSNull(), "repeat": ["times": NSNull(), "completed": 0]]
        if let next { job["next_run_at"] = next }
        if let status { job["last_status"] = status }
        if kind == "cron" { job["schedule"] = ["kind": kind, "display": "0 9 * * *", "expr": "0 9 * * *"] }
        return job
    }

    private func message(_ seq: Int, _ text: String, job: String?) -> [String: Any] {
        var message: [String: Any] = ["seq": seq, "chat_id": chatId, "profile_id": "harbor", "role": "assistant",
                                      "text": text, "at": "2026-12-28T10:00:00+00:00"]
        if let job { message["job_id"] = job }
        return message
    }

    private func push(_ type: String, _ data: [String: Any]) {
        model.receive(FakePrivateTransport.push(type, data))
    }

    private func assertThrows(_ code: String, _ work: () async throws -> Void,
                              file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("Nothing thrown", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? PrivateError)?.code, code, file: file, line: line)
        }
    }

    /// Holds a request's answer until the test lets it go.
    private final class Gate {
        private var waiting: CheckedContinuation<Void, Never>?
        private(set) var reached = false
        func wait() async {
            await withCheckedContinuation { continuation in
                waiting = continuation
                reached = true
            }
        }
        func open() { waiting?.resume(); waiting = nil }
    }

    private func until(_ gate: Gate) async {
        while !gate.reached { await Task.yield() }
    }

    // MARK: - The list and making one

    func testTheListIsReadAndOnlyTheProjectsChatsCount() async throws {
        let other = "atlas.p-" + String(repeating: "d", count: 32)
        let rows = [jobJSON(), jobJSON("pj_2", chat: other)]
        fake.answers["private.job.list"] = { _ in ["jobs": rows] }
        try await model.load()
        XCTAssertTrue(model.loaded)
        XCTAssertEqual(model.jobs.count, 2)
        XCTAssertEqual(model.jobs(in: [chatId]).map(\.id), [jobId])
        XCTAssertEqual(PrivateJobWords.title(model.jobs[0]), "Watch the price")
    }

    func testRunNowSendsNoScheduleAndNoEmptyName() async throws {
        let made = jobJSON(next: "2026-12-28T10:00:00+00:00", kind: "background")
        fake.answers["private.job.create"] = { _ in ["job": made] }
        var draft = PrivateJobDraft()
        draft.chatId = chatId
        draft.prompt = "  Find it  "
        XCTAssertTrue(draft.isComplete)
        try await model.create(draft)
        let sent = try XCTUnwrap(fake.last("private.job.create"))
        XCTAssertEqual(sent["prompt"] as? String, "Find it")
        XCTAssertEqual(sent["chat_id"] as? String, chatId)
        XCTAssertNil(sent["schedule"])
        XCTAssertNil(sent["name"])
        XCTAssertEqual(model.jobs.map(\.id), [jobId])
        XCTAssertEqual(PrivateJobWords.schedule(model.jobs[0]), "Once, right away")
    }

    func testTheChoicesBecomeHermesSchedules() {
        var draft = PrivateJobDraft()
        draft.time = Calendar.current.date(bySettingHour: 8, minute: 30, second: 0, of: .now)!
        XCTAssertNil(draft.schedule)
        draft.when = .daily
        XCTAssertEqual(draft.schedule, "30 8 * * *")
        draft.when = .weekdays
        XCTAssertEqual(draft.schedule, "30 8 * * 1-5")
        draft.when = .every
        draft.everyCount = 3
        XCTAssertEqual(draft.schedule, "every 3h")
        draft.everyHours = false
        XCTAssertEqual(draft.schedule, "every 3m")
        draft.when = .once
        XCTAssertEqual(draft.schedule?.count, "2026-12-28T10:00".count)
        draft.when = .words
        draft.words = "  "
        draft.prompt = "x"
        draft.chatId = chatId
        XCTAssertFalse(draft.isComplete)
        draft.words = "in 30m"
        XCTAssertTrue(draft.isComplete)
        draft.chatId = ""
        XCTAssertFalse(draft.isComplete)
    }

    func testARefusalIsShownAsItIs() async throws {
        fake.answers["private.job.create"] = { _ in
            throw PrivateError(code: "INVALID_SCHEDULE", reason: "That time has already passed.")
        }
        await assertThrows("INVALID_SCHEDULE") { _ = try await self.model.create(PrivateJobDraft()) }
        XCTAssertTrue(model.jobs.isEmpty)
        XCTAssertTrue(client.unlocked)
    }

    // MARK: - While it runs

    func testHermesPageOfSyntaxIsSaidPlainly() {
        let dump = PrivateError(code: "INVALID_SCHEDULE", reason: "Invalid schedule 'soon'. Use:\n  - Interval")
        XCTAssertFalse(PrivateJobWords.problem(dump).contains("Invalid"))
        let past = PrivateError(code: "INVALID_SCHEDULE", reason: "That time has already passed.")
        XCTAssertEqual(PrivateJobWords.problem(past), past.reason)
    }

    func testPushesShowTheRunAndItsResult() async throws {
        push("private.job.changed", ["job": jobJSON(running: true)])
        XCTAssertTrue(model.jobs[0].running)
        push("private.job.delta", ["job_id": jobId, "chat_id": chatId, "profile_id": "harbor", "text": "Look"])
        XCTAssertEqual(model.writing[jobId], "Look")
        push("private.message", ["message": message(4, "Job “Watch the price”\n\nIt fell.", job: jobId)])
        push("private.message", ["message": message(5, "An ordinary reply", job: nil)])
        XCTAssertNil(model.writing[jobId])
        XCTAssertEqual(model.results[jobId]?.map(\.seq), [4])
        XCTAssertEqual(PrivateJobWords.body(model.results[jobId]![0].text), "It fell.")
        push("private.job.changed", ["job": jobJSON(status: "ok")])
        XCTAssertFalse(model.jobs[0].running)
        push("private.job.deleted", ["job_id": jobId])
        XCTAssertTrue(model.jobs.isEmpty)
        XCTAssertNil(model.results[jobId])
        // An old answer or push mustn't bring it back.
        push("private.job.changed", ["job": jobJSON()])
        XCTAssertTrue(model.jobs.isEmpty)
    }

    /// What private_jobs.py sends today: the push made as a run ends still says it's running.
    func testARunThatEndedIsNotShownAsRunning() {
        push("private.job.changed", ["job": jobJSON(running: true)])
        var ended = jobJSON(running: true, state: "completed", next: nil, status: "ok")
        ended["last_run_at"] = "2026-12-28T10:00:05+00:00"
        push("private.job.changed", ["job": ended])
        XCTAssertFalse(model.jobs[0].running)
        XCTAssertEqual(PrivateJobWords.status(model.jobs[0]).words, "Done")
        var again = ended
        again["running"] = true
        push("private.job.changed", ["job": again])
        XCTAssertTrue(model.jobs[0].running)
    }

    func testAnAnswerOlderThanAPushDoesNotReplaceIt() async throws {
        let gate = Gate()
        let old = jobJSON()
        fake.answers["private.job.list"] = { _ in
            await gate.wait()
            return ["jobs": [old]]
        }
        let loading = Task { try await model.load() }
        await until(gate)
        push("private.job.changed", ["job": jobJSON(running: true)])
        push("private.job.changed", ["job": jobJSON("pj_new")])
        gate.open()
        try await loading.value
        XCTAssertEqual(model.jobs.count, 2)
        XCTAssertEqual(model.job(jobId)?.running, true)
    }

    func testStopPauseResumeRunAndDelete() async throws {
        push("private.job.changed", ["job": jobJSON(running: true)])
        push("private.job.delta", ["job_id": jobId, "text": "Half"])
        let id = jobId
        fake.answers["private.job.stop"] = { _ in ["job_id": id, "stopped": true] }
        try await model.stop(jobId)
        XCTAssertNil(model.writing[jobId])
        let paused = jobJSON(enabled: false)
        fake.answers["private.job.pause"] = { _ in ["job": paused] }
        try await model.pause(jobId)
        XCTAssertEqual(PrivateJobWords.status(model.jobs[0]).words, "Paused")
        let on = jobJSON()
        fake.answers["private.job.resume"] = { _ in ["job": on] }
        fake.answers["private.job.run"] = { _ in ["job": on] }
        try await model.resume(jobId)
        try await model.run(jobId)
        XCTAssertEqual(fake.last("private.job.run")?["job_id"] as? String, jobId)
        fake.answers["private.job.delete"] = { _ in
            throw PrivateError(code: "UNKNOWN_JOB", reason: "That job isn't here any more.")
        }
        try await model.delete(jobId)
        XCTAssertTrue(model.jobs.isEmpty)
        XCTAssertTrue(model.sending.isEmpty)
    }

    // MARK: - Results from before

    func testResultsAreFoundBackThroughTheChat() async throws {
        push("private.job.changed", ["job": jobJSON()])
        let newest = [message(9, "chatting", job: nil)]
        let older = [message(3, "first", job: jobId), message(4, "another's", job: "pj_other")]
        fake.answers["private.history"] = { sent in
            sent["before"] == nil ? ["chat_id": "", "messages": newest, "more": true, "working": false]
                : ["chat_id": "", "messages": older, "more": false, "working": false]
        }
        try await model.loadResults(model.jobs[0])
        XCTAssertEqual(model.results[jobId]?.map(\.text), ["first"])
        XCTAssertNil(model.earlier[jobId])
        XCTAssertEqual(fake.last("private.history")?["before"] as? Int, 9)
    }

    // MARK: - Locked

    func testLockingEmptiesItAndNothingLateGetsIn() async throws {
        push("private.job.changed", ["job": jobJSON()])
        push("private.message", ["message": message(2, "secret", job: jobId)])
        let gate = Gate()
        let row = jobJSON()
        fake.answers["private.job.list"] = { _ in
            await gate.wait()
            return ["jobs": [row]]
        }
        let loading = Task { try await model.load() }
        await until(gate)
        client.lock()
        XCTAssertTrue(model.jobs.isEmpty)
        XCTAssertTrue(model.results.isEmpty)
        gate.open()
        await assertThrows("PRIVATE_LOCKED") { try await loading.value }
        push("private.job.changed", ["job": jobJSON()])
        XCTAssertTrue(model.jobs.isEmpty)
        XCTAssertFalse(model.loaded)
        let asked = fake.requests.filter { $0.type == "private.job.list" }.count
        await assertThrows("PRIVATE_LOCKED") { try await self.model.load() }
        XCTAssertEqual(fake.requests.filter { $0.type == "private.job.list" }.count, asked)
    }

    func testALostConnectionEmptiesIt() async throws {
        push("private.job.changed", ["job": jobJSON()])
        client.connectionLost()
        XCTAssertTrue(model.jobs.isEmpty)
    }

    func testTheInstanceSayingItIsLockedLocksTheApp() async throws {
        fake.answers["private.job.list"] = { _ in throw PrivateError.locked }
        await assertThrows("PRIVATE_LOCKED") { try await self.model.load() }
        XCTAssertFalse(client.unlocked)
    }

    // MARK: - Words

    func testNothingOfAJobCanBePrinted() {
        push("private.job.changed", ["job": jobJSON()])
        push("private.message", ["message": message(2, "secret", job: jobId)])
        var dumped = ""
        dump(model.jobs, to: &dumped)
        dump(model.results, to: &dumped)
        XCTAssertFalse(dumped.contains("price"))
        XCTAssertFalse(dumped.contains("secret"))
    }

    func testStatusInPlainWords() throws {
        func job(running: Bool = false, state: String = "scheduled", next: String? = "2030-01-01T09:00:00+00:00",
                 status: String? = nil) throws -> PrivateJob {
            let row = jobJSON(running: running, state: state, next: next, status: status)
            return try JSONDecoder().decode(PrivateJob.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let done = try job(state: "completed", next: nil, status: "ok")
        let running = try job(running: true)
        let failed = try job(status: "failed")
        XCTAssertEqual(PrivateJobWords.status(running).words, "Running now")
        XCTAssertEqual(PrivateJobWords.status(try job(next: "2020-01-01T00:00:00+00:00")).words, "Waiting to start")
        XCTAssertTrue(PrivateJobWords.status(try job()).words.hasPrefix("Next: "))
        XCTAssertEqual(PrivateJobWords.status(done).words, "Done")
        XCTAssertEqual(PrivateJobWords.trouble(failed), "The last run failed")
        XCTAssertEqual(PrivateJobWords.summary([running, done]), "1 running now")
        XCTAssertEqual(PrivateJobWords.summary([failed]), "1 needs a look")
        XCTAssertEqual(PrivateJobWords.summary([done, try job()]), "2 jobs")
        XCTAssertEqual(PrivateJobWords.ordered([done, running]).first?.running, true)
    }
}
