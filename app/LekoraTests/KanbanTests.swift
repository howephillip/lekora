import SwiftUI
import XCTest
@testable import Lekora

/// The board (docs/kanban.md).
final class KanbanTests: XCTestCase {
    private func board(_ tasks: [KanbanCard]) -> KanbanBoardResult {
        KanbanBoardResult(
            board: "default", boards: [],
            columns: ["triage", "todo", "ready", "running", "blocked", "done"].map { KanbanColumn(key: $0, label: $0.capitalized) },
            moves: ["todo": ["triage", "ready", "archived"], "running": ["ready", "blocked", "done", "archived"],
                    "done": ["todo", "ready", "archived"], "archived": ["triage", "todo", "ready"]],
            tasks: tasks)
    }

    func testTasksAreGroupedInHermesOrder() {
        let b = board([
            KanbanCard(id: "a", title: "Low", status: "todo", assignee: "coder", priority: 0, created_at: 2),
            KanbanCard(id: "b", title: "Urgent", status: "todo", assignee: "writer", priority: 5, created_at: 1),
            KanbanCard(id: "c", title: "Shipped", status: "done", completed_at: 10),
            KanbanCard(id: "d", title: "Older", status: "done", completed_at: 5),
            KanbanCard(id: "e", title: "Going", status: "running", assignee: "coder"),
            KanbanCard(id: "f", title: "Future", status: "someday"),
        ])
        let sections = KanbanBoard.sections(b)
        XCTAssertEqual(sections.map(\.key), ["todo", "running", "done", "someday"], "empty statuses left out; an unknown one still shows")
        XCTAssertEqual(sections[0].tasks.map(\.id), ["b", "a"], "most important first")
        XCTAssertEqual(sections[2].tasks.map(\.id), ["c", "d"], "finished: newest first")
        XCTAssertEqual(KanbanBoard.sections(b, includeEmpty: true).count, 7, "columns show every status")
        XCTAssertEqual(KanbanBoard.sections(b, assignee: "coder").flatMap(\.tasks).map(\.id), ["a", "e"])
        XCTAssertEqual(KanbanBoard.sections(b, assignee: "").flatMap(\.tasks).map(\.id), ["c", "d", "f"], "nobody's tasks")
    }

    func testOnlyMovesHermesAllows() {
        let b = board([])
        let running = KanbanCard(id: "r", title: "x", status: "running")
        XCTAssertEqual(KanbanBoard.moves(for: running, in: b), ["ready", "blocked", "done", "archived"])
        let archived = KanbanCard(id: "z", title: "x", status: "archived")
        XCTAssertEqual(KanbanBoard.moves(for: archived, in: b), ["triage", "todo", "ready"])
        XCTAssertEqual(KanbanBoard.moveTitle("todo", from: "archived", in: b), "Restore to Todo")
        XCTAssertEqual(KanbanBoard.moveTitle(KanbanBoard.archived, from: "todo", in: b), "Archive")
        XCTAssertEqual(KanbanBoard.moves(for: KanbanCard(id: "n", title: "x", status: "review"), in: b), [], "nothing Hermes didn't say")
    }

    func testWords() {
        XCTAssertEqual(KanbanBoard.duration(30), "under a minute")
        XCTAssertEqual(KanbanBoard.duration(125 * 60), "2 h 5 min")
        XCTAssertEqual(KanbanBoard.duration(3 * 86_400), "3 days")
        let agents = [ProfileData(profile_id: "coder", name: "Coder", avatar: "terminal")]
        XCTAssertEqual(KanbanBoard.agentName("coder", among: agents), "Coder")
        XCTAssertEqual(KanbanBoard.agentName("gone", among: agents), "gone")
        XCTAssertNil(KanbanBoard.agentName(nil, among: agents))
    }

    @MainActor
    func testEveryActionAgainstTheInstance() async throws {
        let host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"],
                         ["profile_id": "coder", "name": "Coder", "avatar": "terminal"]]
        host.kanbanTasks = [["id": "t_old", "title": "Research", "status": "running", "assignee": "default",
                             "running_since": 1_794_700_000.0, "created_at": 1_794_600_000.0]]
        try await host.start()
        defer { host.stop() }
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()

        var b = try await gateway.kanbanBoard()
        XCTAssertEqual(b.tasks.map(\.title), ["Research"])
        XCTAssertEqual(b.tasks.first?.running_since, 1_794_700_000)

        let made = try await gateway.createTask(on: b.board, title: "Write it up", body: "Two pages", assignee: "coder", priority: 2)
        XCTAssertEqual(made.status, "todo")
        XCTAssertEqual(made.assignee, "coder")
        try await gateway.editTask(made.id, on: b.board, KanbanEdit(title: "Write it", body: "One page", priority: 3))
        try await gateway.commentOnTask(made.id, on: b.board, "Use the new numbers")
        let unassigned = try await gateway.assignTask(made.id, on: b.board, to: nil)
        XCTAssertNil(unassigned.assignee, "nobody")
        let sent = host.received.last { $0["type"] as? String == "kanban.assign" }?["data"] as? [String: Any]
        XCTAssertTrue(sent?.keys.contains("assignee") == true, "unassigning says so (null), not silence")
        let linked = try await gateway.linkTask(made.id, on: b.board, waitsOn: "t_old")
        XCTAssertEqual(linked.waits_on, 1)

        let detail = try await gateway.kanbanTask(made.id, board: b.board)
        XCTAssertEqual(detail.task.title, "Write it")
        XCTAssertEqual(detail.task.priority, 3)
        XCTAssertEqual(detail.comments.map(\.body), ["Use the new numbers"])
        XCTAssertEqual(detail.runs.first?.summary, "Did the thing")

        do {
            _ = try await gateway.moveTask(made.id, on: b.board, to: "done")
            XCTFail("Hermes doesn't allow todo → done")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "MOVE_REFUSED")
            XCTAssertEqual(error.localizedDescription, "It waits on tasks that aren't done", "Hermes' reason is shown")
        }
        try await gateway.moveTask(made.id, on: b.board, to: "ready")
        let done = try await gateway.moveTask(made.id, on: b.board, to: "done", note: "Sent it")
        XCTAssertEqual(done.status, "done")
        let note = host.received.last { $0["type"] as? String == "kanban.move" }?["data"] as? [String: Any]
        XCTAssertEqual(note?["note"] as? String, "Sent it")

        let stopped = try await gateway.stopTask("t_old", on: b.board)
        XCTAssertEqual(stopped.status, "blocked")
        try await gateway.moveTask(made.id, on: b.board, to: KanbanBoard.archived)
        b = try await gateway.kanbanBoard()
        XCTAssertEqual(b.tasks.map(\.id), ["t_old"], "archived ones are hidden")
        b = try await gateway.kanbanBoard(archived: true)
        XCTAssertEqual(b.tasks.count, 2)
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
        let before = gateway.kanbanChanges
        host.sendKanbanChanged(["t_9"])
        for _ in 0..<50 where gateway.kanbanChanges == before {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(gateway.kanbanChanges, before + 1)
        XCTAssertEqual(gateway.lastKanbanChange, KanbanChangedData(board: "default", task_ids: ["t_9"]))
    }

    // MARK: - At a glance

    func testLanes() {
        let agents: Set<String> = ["coder"]
        func lane(_ status: String, for assignee: String? = nil) -> KanbanBoard.Lane? {
            KanbanBoard.lane(KanbanCard(id: "x", title: "x", status: status, assignee: assignee), agents: agents)
        }
        XCTAssertEqual(lane("blocked", for: "coder"), .needsYou)
        XCTAssertEqual(lane("triage"), .needsYou)
        XCTAssertEqual(lane("review", for: "coder"), .working, "an agent here is reviewing it")
        XCTAssertEqual(lane("review", for: "mobile"), .needsYou, "whoever that is, it isn't an agent here")
        XCTAssertEqual(lane("review"), .needsYou)
        XCTAssertEqual(lane("running", for: "coder"), .working)
        for status in ["todo", "scheduled", "ready", "someday"] { XCTAssertEqual(lane(status), .next, status) }
        XCTAssertEqual(lane("done"), .done)
        XCTAssertNil(lane("archived"))
    }

    func testOrderWithinALane() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let tasks = [
            KanbanCard(id: "todo", title: "x", status: "todo", priority: 9, created_at: 5),
            KanbanCard(id: "ready-new", title: "x", status: "ready", created_at: 4),
            KanbanCard(id: "ready-old", title: "x", status: "ready", created_at: 1),
            KanbanCard(id: "ready-high", title: "x", status: "ready", priority: 1, created_at: 2),
            KanbanCard(id: "late", title: "x", status: "scheduled", created_at: 3, due_at: 999_999),
            KanbanCard(id: "old-done", title: "x", status: "done", completed_at: 10, due_at: 5),
            KanbanCard(id: "new-done", title: "x", status: "done", completed_at: 20),
        ]
        XCTAssertEqual(KanbanBoard.tasks(in: .next, of: tasks, now: now).map(\.id),
                       ["late", "ready-high", "ready-new", "ready-old", "todo"],
                       "overdue, then what's ready, then importance, then newest")
        XCTAssertEqual(KanbanBoard.tasks(in: .done, of: tasks, now: now).map(\.id), ["new-done", "old-done"])
        XCTAssertTrue(KanbanBoard.isOverdue(tasks[4], now: now))
        XCTAssertFalse(KanbanBoard.isOverdue(tasks[5], now: now), "finished: never late")
    }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    func testDueWords() {
        let noon = Date(timeIntervalSince1970: 1_798_113_600)  // 2026-12-24 12:00 UTC
        func label(_ hours: Double) -> String {
            KanbanBoard.dueLabel(noon.timeIntervalSince1970 + hours * 3600, now: noon, calendar: utc)
        }
        XCTAssertEqual(label(6), "Due today")
        XCTAssertEqual(label(-2), "Due today, late")
        XCTAssertEqual(label(24), "Due tomorrow")
        XCTAssertEqual(label(-24), "1 day late")
        XCTAssertEqual(label(-72), "3 days late")
        XCTAssertTrue(label(72).hasPrefix("Due ") && !label(72).contains(where: \.isNumber), "this week: the day's name")
        XCTAssertTrue(label(24 * 20).contains(where: \.isNumber), "further off: the date")
    }

    func testFinishedToday() {
        let noon = Date(timeIntervalSince1970: 1_798_113_600)
        let seconds = noon.timeIntervalSince1970
        let tasks = [KanbanCard(id: "a", title: "x", status: "done", completed_at: seconds - 3600),
                     KanbanCard(id: "b", title: "x", status: "done", completed_at: seconds - 86_400),
                     KanbanCard(id: "c", title: "x", status: "done"),
                     KanbanCard(id: "d", title: "x", status: "archived", completed_at: seconds)]
        XCTAssertEqual(KanbanBoard.finishedToday(tasks, now: noon, calendar: utc), 1)
    }

    func testMovesSeveralTasksShare() {
        let b = board([])
        let todo = KanbanCard(id: "a", title: "x", status: "todo"), done = KanbanCard(id: "b", title: "x", status: "done")
        XCTAssertEqual(KanbanBoard.sharedMoves(for: [todo], in: b), ["triage", "ready", "archived"])
        XCTAssertEqual(KanbanBoard.sharedMoves(for: [todo, done], in: b), ["ready", "archived"])
        XCTAssertEqual(KanbanBoard.sharedMoves(for: [], in: b), [])
    }

    func testFiltersAndNames() {
        let tasks = [KanbanCard(id: "a", title: "x", status: "todo", assignee: "coder"), KanbanCard(id: "b", title: "x", status: "todo")]
        XCTAssertEqual(KanbanBoard.filtered(tasks, assignee: nil).map(\.id), ["a", "b"])
        XCTAssertEqual(KanbanBoard.filtered(tasks, assignee: "coder").map(\.id), ["a"])
        XCTAssertEqual(KanbanBoard.filtered(tasks, assignee: "").map(\.id), ["b"])
        XCTAssertEqual([-5, -1, 0, 1, 2, 3, 50].map(KanbanBoard.priorityName),
                       ["Low", "Low", "Normal", "High", "High", "Urgent", "Urgent"])
    }

    // MARK: - What's sent

    private func sent<T: Encodable>(_ value: T) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    func testAnEditSendsOnlyWhatChanges() throws {
        let title = try sent(KanbanEditData(board: "default", task_id: "t_1", edit: KanbanEdit(title: "New")))
        XCTAssertEqual(Set(title.keys), ["board", "task_id", "title"])
        let cleared = try sent(KanbanEditData(board: nil, task_id: "t_1", edit: KanbanEdit(due: .some(nil), model: .some(nil), effort: .some(nil))))
        XCTAssertEqual(Set(cleared.keys), ["task_id", "due_at", "model", "effort"])
        for key in ["due_at", "model", "effort"] { XCTAssertTrue(cleared[key] is NSNull, "\(key): null clears it") }
        let set = try sent(KanbanEditData(board: nil, task_id: "t_1", edit: KanbanEdit(due: 1_800_000_000, model: "demo/fast", provider: "openrouter")))
        XCTAssertEqual(set["due_at"] as? Double, 1_800_000_000)
        XCTAssertEqual(set["model"] as? String, "demo/fast")
        XCTAssertEqual(set["provider"] as? String, "openrouter")
        XCTAssertNil(set["effort"])
    }

    func testSearchSaysNobodyOrLeavesItOut() throws {
        func search(_ assignee: String??) throws -> [String: Any] {
            try sent(KanbanSearchData(board: "default", query: "x", status: nil, assignee: assignee, offset: 0, limit: 60))
        }
        XCTAssertNil(try search(nil)["assignee"], "everyone's: not sent")
        XCTAssertTrue(try search(.some(nil))["assignee"] is NSNull, "nobody's: null")
        XCTAssertEqual(try search("coder")["assignee"] as? String, "coder")
    }

    // MARK: - Against the instance

    @MainActor
    private func connected(_ host: FakeHost) async throws -> GatewayClient {
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"],
                         ["profile_id": "coder", "name": "Coder", "avatar": "terminal"]]
        try await host.start()
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        return gateway
    }

    @MainActor
    private func refusal(_ action: () async throws -> Void) async -> HostError? {
        do { try await action() } catch { return error as? HostError }
        return nil
    }

    @MainActor
    func testSearchGoesThroughEveryTask() async throws {
        let host = try FakeHost()
        host.kanbanTasks = [["id": "t_1", "title": "Fix the porch light", "status": "done", "assignee": "coder", "completed_at": 5],
                            ["id": "t_2", "title": "Call the bank", "status": "todo", "body": "About the porch loan"],
                            ["id": "t_3", "title": "Water plants", "status": "todo", "assignee": "coder"],
                            ["id": "t_4", "title": "Old porch idea", "status": "archived"]]
        let gateway = try await connected(host)
        defer { host.stop() }
        let found = try await gateway.searchTasks("porch", on: "default")
        XCTAssertEqual(found.tasks.map(\.id), ["t_2", "t_1"], "open first, finished ones too, archived ones not")
        XCTAssertEqual(found.tasks[0].match, "About the porch loan")
        XCTAssertNil(found.tasks[1].match, "it's in the title")
        XCTAssertFalse(found.more)
        let nobodys = try await gateway.searchTasks("", on: "default", assignee: .some(nil))
        XCTAssertEqual(nobodys.tasks.map(\.id), ["t_2"])
        let archived = try await gateway.searchTasks("", on: "default", status: "archived")
        XCTAssertEqual(archived.tasks.map(\.id), ["t_4"])
        let page = try await gateway.searchTasks("", on: "default", offset: 1, limit: 1)
        XCTAssertEqual(page.tasks.count, 1)
        XCTAssertTrue(page.more)
        let counts = try await gateway.kanbanBoard().counts
        XCTAssertEqual(counts, ["done": 1, "todo": 2, "archived": 1])
    }

    @MainActor
    func testDetailsAreSetClearedAndLeftAlone() async throws {
        let host = try FakeHost()
        let gateway = try await connected(host)
        defer { host.stop() }
        let first = try await gateway.createTask(on: "default", title: "One", body: nil, assignee: nil, priority: 0)
        let made = try await gateway.createTask(on: "default", title: "Two", body: nil, assignee: "coder", priority: 0, waitsOn: [first.id],
                                                due: Date(timeIntervalSince1970: 1_800_000_000), model: "demo/fast", provider: "openrouter",
                                                effort: "high", goal: true, maxMinutes: 30, skills: ["notes"])
        XCTAssertEqual(made.due_at, 1_800_000_000)
        XCTAssertEqual(made.model, "demo/fast")
        XCTAssertEqual(made.steps, KanbanSteps(done: 0, total: 1))
        try await gateway.editTask(made.id, on: "default", KanbanEdit(priority: 3))
        var task = try await gateway.kanbanTask(made.id, board: "default").task
        XCTAssertEqual(task.priority, 3)
        XCTAssertEqual(task.title, "Two", "not sent: left alone")
        XCTAssertEqual(task.due_at, 1_800_000_000)
        XCTAssertEqual([task.effort, task.provider, task.created_by], ["high", "openrouter", "Phillip"])
        XCTAssertEqual(task.goal, true)
        XCTAssertEqual(task.max_minutes, 30)
        XCTAssertEqual(task.skills, ["notes"])
        try await gateway.editTask(made.id, on: "default", KanbanEdit(due: .some(nil), model: .some(nil), effort: .some(nil)))
        task = try await gateway.kanbanTask(made.id, board: "default").task
        XCTAssertNil(task.due_at)
        XCTAssertNil(task.model)
        XCTAssertNil(task.effort)
    }

    @MainActor
    func testAnsweringABlockedTaskSendsItOn() async throws {
        let host = try FakeHost()
        host.kanbanTasks = [["id": "t_1", "title": "Pick a venue", "status": "blocked", "needs": "Lakeside or Mill House?",
                             "block_kind": "needs_input"]]
        let gateway = try await connected(host)
        defer { host.stop() }
        let waiting = try await gateway.kanbanBoard().tasks.first
        XCTAssertEqual(waiting?.needs, "Lakeside or Mill House?")
        XCTAssertEqual(waiting?.block_kind, "needs_input")
        let answered = try await gateway.answerTask("t_1", on: "default", "Lakeside")
        XCTAssertEqual(answered.status, "ready")
        XCTAssertNil(answered.needs)
        let comments = try await gateway.kanbanTask("t_1", board: "default").comments
        XCTAssertEqual(comments.map(\.body), ["Lakeside"])
        let again = await refusal { try await gateway.answerTask("t_1", on: "default", "Again") }
        XCTAssertEqual(again?.code, "MOVE_REFUSED")
    }

    @MainActor
    func testFilesGoOnATaskAndComeBack() async throws {
        let host = try FakeHost()
        host.kanbanTasks = [["id": "t_1", "title": "x", "status": "todo"]]
        let gateway = try await connected(host)
        defer { host.stop() }
        let words = Data("the plan, longer than one piece".utf8)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try words.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let card = try await gateway.attachToTask("t_1", on: "default",
                                                  LKPendingAttachment(url: source, name: "plan.txt", mime: "text/plain", size: words.count))
        XCTAssertEqual(card.attachments, 1)
        let files = try await gateway.kanbanTask("t_1", board: "default").attachments
        let file = try XCTUnwrap(files?.first)
        XCTAssertEqual(file.name, "plan.txt")
        XCTAssertEqual(file.size, words.count)
        let url = try await gateway.taskFile(file, of: "t_1", on: "default")
        XCTAssertEqual(try Data(contentsOf: url), words, "all its pieces, in order")
        XCTAssertEqual(url.lastPathComponent, "plan.txt")
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        let without = try await gateway.removeTaskFile(file, from: "t_1", on: "default")
        XCTAssertEqual(without.attachments, 0)
        let gone = await refusal { _ = try await gateway.taskFile(file, of: "t_1", on: "default") }
        XCTAssertEqual(gone?.code, "UNKNOWN_FILE")
    }

    @MainActor
    func testLogModelsAndHelpers() async throws {
        let host = try FakeHost()
        host.kanbanTasks = [["id": "t_1", "title": "x", "status": "running", "assignee": "coder"], ["id": "t_2", "title": "Vague", "status": "triage"]]
        host.kanbanLogs = ["t_1": "Reading the brief\n"]
        host.kanbanWarnings = ["t_1": [["title": "Running late", "detail": NSNull(), "severity": "error"]]]
        let gateway = try await connected(host)
        defer { host.stop() }
        let detail = try await gateway.kanbanTask("t_1", board: "default")
        XCTAssertEqual(detail.has_log, true)
        XCTAssertEqual(detail.warnings, [KanbanWarning(title: "Running late", detail: nil, severity: "error")])
        let log = try await gateway.taskLog("t_1", on: "default")
        XCTAssertEqual(log, KanbanLogResult(text: "Reading the brief\n", truncated: false))
        let none = await refusal { _ = try await gateway.taskLog("t_2", on: "default") }
        XCTAssertEqual(none?.code, "NO_LOG")
        let models = try await gateway.taskModels()
        XCTAssertEqual(models.first?.models, ["demo/fast", "demo/smart"])

        let size = try await gateway.assistTask("t_1", on: "default", "estimate")
        XCTAssertEqual(size.tokens, 45_000)
        XCTAssertEqual(size.size, "S")
        let split = try await gateway.assistTask("t_2", on: "default", "decompose")
        XCTAssertEqual(split.made, 2)
        let late = await refusal { _ = try await gateway.assistTask("t_2", on: "default", "specify") }
        XCTAssertEqual(late?.code, "MOVE_REFUSED", "only while it's in “To Sort Out”")
    }

    @MainActor
    func testDeletingAndChangingSeveral() async throws {
        let host = try FakeHost()
        host.kanbanTasks = [["id": "t_1", "title": "a", "status": "todo"], ["id": "t_2", "title": "b", "status": "blocked"],
                            ["id": "t_3", "title": "c", "status": "running", "assignee": "coder"]]
        let gateway = try await connected(host)
        defer { host.stop() }
        let moved = try await gateway.moveTasks(["t_1", "t_3", "t_9"], on: "default", to: "ready")
        XCTAssertEqual(moved.results.map(\.ok), [true, true, false])
        XCTAssertEqual(moved.results.last?.reason, "That task isn't on this board any more")
        let assigned = try await gateway.assignTasks(["t_1", "t_2"], on: "default", to: nil)
        XCTAssertTrue(assigned.results.allSatisfy(\.ok))
        let fields = (host.received.last { $0["type"] as? String == "kanban.bulk" }?["data"] as? [String: Any])?["fields"] as? [String: Any]
        XCTAssertTrue(fields?["assignee"] is NSNull, "nobody: said, not left out")
        try await gateway.deleteTask("t_1", on: "default")
        XCTAssertEqual(host.kanbanDeleted.count, 1, "a copy is kept")
        let deleted = try await gateway.deleteTasks(["t_2"], on: "default")
        XCTAssertEqual(deleted.results.map(\.ok), [true])
        let left = try await gateway.kanbanBoard().tasks
        XCTAssertEqual(left.map(\.id), ["t_3"])
    }

    @MainActor
    func testARunningTaskIsStoppedBeforeItChangesHands() async throws {
        let host = try FakeHost()
        host.kanbanTasks = [["id": "t_1", "title": "x", "status": "running", "assignee": "default"]]
        let gateway = try await connected(host)
        defer { host.stop() }
        let refused = await refusal { try await gateway.assignTask("t_1", on: "default", to: "coder") }
        XCTAssertEqual(refused?.code, "MOVE_REFUSED")
        let card = try await gateway.assignTask("t_1", on: "default", to: "coder", stopFirst: true)
        XCTAssertEqual(card.assignee, "coder")
        XCTAssertEqual(card.status, "ready")
    }

    @MainActor
    func testBoardsAreMadeChangedUsedAndPutAway() async throws {
        let host = try FakeHost()
        let gateway = try await connected(host)
        defer { host.stop() }
        let made = try await gateway.createBoard(name: "House Work", description: "Jobs at home", icon: "🏠", color: "#22c55e")
        XCTAssertEqual(made.board, "house-work")
        try await gateway.createTask(on: made.board, title: "Paint", body: nil, assignee: nil, priority: 0)
        let edited = try await gateway.editBoard(made.board, name: "House", description: "", icon: "🏠", color: nil)
        let house = try XCTUnwrap(edited.boards.first { $0.slug == "house-work" })
        XCTAssertEqual(house.name, "House")
        XCTAssertNil(house.description)
        XCTAssertNil(house.color, "cleared")
        XCTAssertEqual(house.icon, "🏠")
        XCTAssertEqual(house.open, 1)
        let used = try await gateway.useBoard(made.board)
        XCTAssertEqual(used.boards.first { $0.current }?.slug, "house-work")
        let shown = try await gateway.kanbanBoard()
        XCTAssertEqual(shown.board, "house-work", "the main board opens first")
        XCTAssertEqual(shown.tasks.map(\.title), ["Paint"])
        let left = try await gateway.archiveBoard(made.board)
        XCTAssertEqual(left.boards.map(\.slug), ["default"])
        let refused = await refusal { _ = try await gateway.archiveBoard("default") }
        XCTAssertEqual(refused?.code, "INVALID_BOARD")
    }

    @MainActor
    func testAnOlderPluginsBoardStillShows() async throws {
        let host = try FakeHost()
        host.olderBoardPlugin = true
        host.kanbanTasks = [["id": "t_1", "title": "Pick a venue", "status": "blocked", "needs": "not sent"]]
        let gateway = try await connected(host)
        defer { host.stop() }
        let b = try await gateway.kanbanBoard()
        XCTAssertNil(b.counts)
        XCTAssertNil(b.boards.first?.open)
        XCTAssertEqual(b.tasks.map(\.title), ["Pick a venue"])
        XCTAssertNil(b.tasks.first?.needs)
        XCTAssertNil(b.tasks.first?.attachments)
        XCTAssertEqual(KanbanBoard.tasks(in: .needsYou, of: b.tasks).map(\.id), ["t_1"])
        let detail = try await gateway.kanbanTask("t_1", board: b.board)
        XCTAssertNil(detail.attachments)
        XCTAssertNil(detail.warnings)
        XCTAssertNil(detail.has_log)
        let search = await refusal { _ = try await gateway.searchTasks("x", on: b.board) }
        XCTAssertEqual(search?.code, "INVALID_MESSAGE", "how the app knows to look only through what's here")
    }

    // MARK: - Laying out

    /// "Add Files" once hung out of its card: measured on one line, placed on two, a fraction of a point apart.
    @MainActor
    func testWhatIsMeasuredIsWhatIsPlaced() {
        final class Seen { var flow = CGRect.zero; var items: [Int: CGRect] = [:] }
        for step in 0..<60 {
            let seen = Seen()
            let widths = [120 + CGFloat(step) * 0.137, 101 + CGFloat(step) * 0.071, 60 + CGFloat(step) * 0.213]
            let view = VStack(alignment: .leading) {
                LKFlow(spacing: 8, lineSpacing: 2) {
                    ForEach(widths.indices, id: \.self) { i in
                        Color.red.frame(width: widths[i], height: 44)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { seen.items[i] = $0 }
                    }
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { seen.flow = $0 }
            }
            .frame(width: step.isMultiple(of: 2) ? 354 : 250, alignment: .leading)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.rootViewController = UIHostingController(rootView: view)
            window.isHidden = false
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            XCTAssertEqual(seen.items.count, 3)
            for (i, frame) in seen.items {
                XCTAssertLessThanOrEqual(frame.maxY, seen.flow.maxY + 0.5, "item \(i), widths \(widths)")
            }
            window.isHidden = true
        }
    }

    func testItemsGoToTheNextLineOnlyWithoutRoom() {
        XCTAssertEqual(LKFlow.lines([100, 92], in: 200, spacing: 8), [[0, 1]])
        XCTAssertEqual(LKFlow.lines([100, 92.4], in: 200, spacing: 8), [[0, 1]], "a rounded width is still the same width")
        XCTAssertEqual(LKFlow.lines([100, 94], in: 200, spacing: 8), [[0], [1]])
        XCTAssertEqual(LKFlow.lines([300, 40, 50], in: 200, spacing: 8), [[0], [1, 2]])
        XCTAssertEqual(LKFlow.lines([], in: 200, spacing: 8), [])
    }

    // MARK: - Trying again (docs/protocol.md)

    @MainActor
    func testATaskWhoseReplyWasLostIsNotAddedTwice() async throws {
        let host = try FakeHost()
        let gateway = try await connected(host)
        defer { host.stop() }
        host.kanbanTasks = [["id": "t_1", "title": "Water the plants", "status": "todo", "created_at": 1_794_800_000]]
        let before = try await gateway.kanbanBoard("default").tasks
        let form = OneAdd()
        func tap() async throws -> KanbanCard {
            try await form.add(on: gateway) {
                KanbanBoard.added("Water the plants", for: nil, priority: 0, among: try await gateway.kanbanBoard("default").tasks, before: before)
            } send: { id in
                try await gateway.createTask(on: "default", title: "Water the plants", body: nil, assignee: nil, priority: 0, requestId: id)
            }
        }
        host.loseReplies = ["kanban.create"]
        let lost = await refusal { _ = try await tap() }
        XCTAssertNotNil(lost)
        XCTAssertTrue(form.unsure, "it may have been added")
        let offline = await refusal { _ = try await tap() }
        XCTAssertNotNil(offline)
        XCTAssertTrue(form.unsure, "still not known while there's no connection")
        let back = await gateway.comesBack()
        XCTAssertTrue(back)
        let found = try await tap()
        XCTAssertEqual(found.id, "t_2", "the one the first try added, not the older one with the same words")
        XCTAssertFalse(form.unsure)
        XCTAssertEqual(host.kanbanTasks.count, 2)
        XCTAssertEqual(host.received(type: "kanban.create").count, 1)
    }

    @MainActor
    func testATryThatNeverArrivedIsSentAgainWithTheSameId() async throws {
        let host = try FakeHost()
        let gateway = try await connected(host)
        defer { host.stop() }
        let form = OneAdd()
        var sent: [String] = []
        for lose in [true, false] {
            _ = try? await form.add(on: gateway) { () -> Int? in nil } send: { id in
                sent.append(id)
                if lose { throw HostError(code: "TIMEOUT", reason: "") }
                return 1
            }
        }
        XCTAssertEqual(sent, [form.id, form.id])
        _ = try? await form.add(on: gateway) { () -> Int? in XCTFail("nothing to look for"); return nil } send: { _ in
            throw HostError(code: "INVALID_TASK", reason: "")
        }
        XCTAssertFalse(form.unsure, "a refusal is a plain no")
    }

    @MainActor
    func testACommentAndAnAnswerWhoseReplyWasLostAreSaidOnce() async throws {
        let host = try FakeHost()
        let gateway = try await connected(host)
        defer { host.stop() }
        host.kanbanTasks = [["id": "t_1", "title": "Pick a venue", "status": "blocked", "created_at": 1_794_800_000]]
        host.kanbanComments = ["t_1": [["id": 1, "author": "user", "body": "Lakeside", "created_at": 1_794_800_000]]]
        for (type, words) in [("kanban.comment", TaskWords("Lakeside", continues: false)), ("kanban.answer", TaskWords("Mill House", continues: true))] {
            host.loseReplies = [type]
            let lost = await refusal { try await words.send(to: "t_1", on: "default", through: gateway) }
            XCTAssertNotNil(lost)
            XCTAssertTrue(words.unsure)
            host.kanbanComments["t_1"]?.indices.forEach { host.kanbanComments["t_1"]?[$0]["author"] = "user" }
            let back = await gateway.comesBack()
            XCTAssertTrue(back)
            try await words.send(to: "t_1", on: "default", through: gateway)
            XCTAssertEqual(host.received(type: type).count, 1)
        }
        XCTAssertEqual(host.kanbanComments["t_1"]?.map { $0["body"] as? String }, ["Lakeside", "Lakeside", "Mill House"],
                       "an old comment with the same words isn't taken for the new one")
        XCTAssertEqual(host.kanbanTasks.first?["status"] as? String, "ready")
    }

    /// A task, its comments and its history, as an opened task shows them.
    private func opened(_ status: String, comments: [KanbanComment] = [], events: [KanbanEvent] = []) -> KanbanTaskResult {
        KanbanTaskResult(board: "default", task: KanbanCard(id: "t_1", title: "Pick a venue", status: status), comments: comments,
                         runs: [], parents: [], children: [], events: events)
    }

    func testATaskWentOnOnlyAfterTheAnswer() {
        let answer = KanbanComment(id: 2, author: "user", body: "Yes", created_at: 100)
        func event(_ kind: String, _ at: Double) -> KanbanEvent { KanbanEvent(id: 1, kind: kind, created_at: at, summary: "") }
        XCTAssertTrue(TaskWords.wentOn(opened("running"), since: answer))
        XCTAssertTrue(TaskWords.wentOn(opened("blocked", events: [event("unblocked", 100), event("blocked", 160)]), since: answer))
        XCTAssertFalse(TaskWords.wentOn(opened("blocked", events: [event("unblocked", 40), event("blocked", 60), event("commented", 100)]), since: answer),
                       "it went on before, not since")
        XCTAssertTrue(TaskWords.wentOn(opened("review", events: [event("review_reopened", 101)]), since: answer))
    }

    @MainActor
    func testTheSameWordsDontAnswerTheNextQuestion() async throws {
        let host = try FakeHost()
        let gateway = try await connected(host)
        defer { host.stop() }
        host.kanbanTasks = [["id": "t_1", "title": "Pick a venue", "status": "blocked", "needs": "Lakeside?", "created_at": 1_794_800_000]]
        let words = TaskWords("Yes", continues: true)
        host.loseReplies = ["kanban.answer"]
        let lost = await refusal { try await words.send(to: "t_1", on: "default", through: gateway) }
        XCTAssertNotNil(lost)
        // It arrived, the agent went on, and stopped with another question.
        host.kanbanComments["t_1"]?[0]["author"] = "user"
        host.kanbanTasks[0]["status"] = "blocked"
        host.kanbanTasks[0]["needs"] = "Pay the deposit?"
        host.kanbanEvents["t_1"] = [["id": 2, "kind": "unblocked", "created_at": 1_794_800_000, "summary": "Ready again"],
                                    ["id": 3, "kind": "blocked", "created_at": 1_794_800_060, "summary": "Waiting"]]
        let back = await gateway.comesBack()
        XCTAssertTrue(back)
        let now = try await gateway.kanbanTask("t_1", board: "default")
        XCTAssertTrue(words.settled(by: now, on: gateway), "an open task clears them from the field")
        let card = try await words.send(to: "t_1", on: "default", through: gateway)
        XCTAssertTrue(words.askedAgain)
        XCTAssertEqual(card.needs, "Pay the deposit?")
        XCTAssertEqual(host.kanbanTasks.first?["status"] as? String, "blocked", "the new question still waits")
        XCTAssertEqual(host.received(type: "kanban.move").count, 0)

        // Meant for this one too: a new answer.
        try await TaskWords("Yes", continues: true).send(to: "t_1", on: "default", through: gateway)
        XCTAssertEqual(host.kanbanComments["t_1"]?.count, 2)
        XCTAssertEqual(host.kanbanTasks.first?["status"] as? String, "ready")
    }

    @MainActor
    func testAnAnswerThatNeverMovedTheTaskOnStillDoes() async throws {
        let host = try FakeHost()
        let gateway = try await connected(host)
        defer { host.stop() }
        host.kanbanTasks = [["id": "t_1", "title": "Pick a venue", "status": "blocked", "created_at": 1_794_800_000]]
        let words = TaskWords("Yes", continues: true)
        host.loseReplies = ["kanban.answer"]
        _ = await refusal { try await words.send(to: "t_1", on: "default", through: gateway) }
        host.kanbanComments["t_1"]?[0]["author"] = "user"
        host.kanbanTasks[0]["status"] = "blocked"
        let back = await gateway.comesBack()
        XCTAssertTrue(back)
        let now = try await gateway.kanbanTask("t_1", board: "default")
        XCTAssertFalse(words.settled(by: now, on: gateway))
        try await words.send(to: "t_1", on: "default", through: gateway)
        XCTAssertFalse(words.askedAgain)
        XCTAssertEqual(host.kanbanTasks.first?["status"] as? String, "ready")
        XCTAssertEqual(host.kanbanComments["t_1"]?.count, 1)
    }

    @MainActor
    func testAnOpenTaskLoadsAgainWhenTheConnectionReturns() async throws {
        let host = try FakeHost()
        let gateway = try await connected(host)
        defer { host.stop() }
        host.kanbanTasks = [["id": "t_1", "title": "Pick a venue", "status": "todo", "created_at": 1_794_800_000]]
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            TaskDetailView(gateway: gateway, boardSlug: "default", taskId: "t_1", board: nil)
        })
        window.isHidden = false
        defer { window.isHidden = true }
        let loaded = await waitUntil { host.received(type: "kanban.task").count == 1 }
        XCTAssertTrue(loaded)
        host.loseReplies = ["kanban.models"]
        _ = try? await gateway.taskModels()
        let back = await gateway.comesBack()
        XCTAssertTrue(back)
        let again = await waitUntil { host.received(type: "kanban.task").count >= 2 }
        XCTAssertTrue(again)
    }

    // MARK: - Changed on both sides

    func testOnlyWhatYouChangedIsSent() {
        let opened = TaskWordsEdit(title: "Venue", body: "Find one"), now = TaskWordsEdit(title: "Venue", body: "Lakeside or Mill House")
        let mine = TaskWordsEdit(title: "Pick a venue", body: "Find one ")
        XCTAssertEqual(mine.edit(from: opened), KanbanEdit(title: "Pick a venue"), "the agent's newer description isn't touched")
        XCTAssertEqual(mine.clashes(opened: opened, now: now), [])
    }

    func testTheSameWordsChangedOnBothSidesAreAskedAbout() {
        let opened = TaskWordsEdit(title: "Venue", body: "Find one"), now = TaskWordsEdit(title: "Wedding venue", body: "Theirs")
        let mine = TaskWordsEdit(title: "Venue", body: "Mine")
        XCTAssertEqual(mine.clashes(opened: opened, now: now).map(\.id), ["body"])
        let keptMine = mine.onto(now, opened: opened, newer: [])
        XCTAssertEqual(keptMine, TaskWordsEdit(title: "Wedding venue", body: "Mine"))
        XCTAssertEqual(keptMine.edit(from: now), KanbanEdit(body: "Mine"))
        XCTAssertEqual(mine.onto(now, opened: opened, newer: ["body"]).edit(from: now), KanbanEdit(), "nothing left to send")
        XCTAssertEqual(TaskWordsEdit(title: "Venue", body: "Theirs").clashes(opened: opened, now: now), [], "both made the same change")
    }

    func testYourOwnLostSaveIsntSomeoneElsesChange() {
        let start = TaskWordsEdit(title: "Venue", body: "Find one"), sent = TaskWordsEdit(title: "Venue", body: "Mine")
        XCTAssertEqual(start.after(nil, now: sent), start)
        // It arrived: a further change is on top of it, and going back to the old words is one too.
        let base = start.after(sent, now: sent)
        XCTAssertEqual(TaskWordsEdit(title: "Venue", body: "Mine, again").clashes(opened: base, now: sent), [])
        XCTAssertEqual(start.edit(from: base), KanbanEdit(body: "Find one"))
        XCTAssertEqual(sent.edit(from: base), KanbanEdit(), "nothing left to send")
        // It didn't.
        XCTAssertEqual(start.after(sent, now: start), start)
        // Someone wrote over it: still asked about.
        let theirs = TaskWordsEdit(title: "Venue", body: "Theirs")
        XCTAssertEqual(sent.clashes(opened: start.after(sent, now: theirs), now: theirs).map(\.id), ["body"])
        // A newer description you never touched isn't put back.
        let renamed = TaskWordsEdit(title: "Pick a venue", body: "Find one"), now = TaskWordsEdit(title: "Pick a venue", body: "Theirs")
        XCTAssertEqual(renamed.edit(from: start.after(renamed, now: now)), KanbanEdit())
    }

    func testATitleIsComparedAsTheBoardKeepsIt() {
        XCTAssertEqual(TaskWordsEdit(title: " Pick  a\nvenue ", body: ""), TaskWordsEdit(title: "Pick a venue", body: ""))
    }

    // MARK: - A task's model

    func testAModelIsTickedWithItsProvider() {
        let providers = [KanbanModelProvider(slug: "openrouter", name: "OpenRouter", models: ["gpt-x", "claude-y"]),
                         KanbanModelProvider(slug: "openai", name: "OpenAI", models: ["gpt-x"])]
        XCTAssertNil(TaskModelChoice(nil, provider: "openai"), "the agent's own")
        XCTAssertNil(TaskModelChoice("", provider: ""))
        XCTAssertEqual(TaskModelChoice("gpt-x", provider: "openai")?.isListed(in: providers), true)
        XCTAssertNotEqual(TaskModelChoice("gpt-x", provider: "openai"), TaskModelChoice(model: "gpt-x", provider: "openrouter"))
        XCTAssertEqual(TaskModelChoice("claude-y", provider: "openai")?.isListed(in: providers), false, "another provider has it")
        XCTAssertEqual(TaskModelChoice("gpt-x", provider: nil)?.isListed(in: providers), false, "shown as it is, and it stays")
    }

    // MARK: - Stopping an agent's work

    func testMovingOrArchivingARunningTaskAsksFirst() {
        func name(_ id: String?) -> String? { id.map { $0.capitalized } }
        let running = KanbanCard(id: "1", title: "Pick a venue", status: "running", assignee: "ada")
        let other = KanbanCard(id: "2", title: "Book it", status: "running", assignee: "bo")
        let waiting = KanbanCard(id: "3", title: "Pay", status: "todo", assignee: "cy")
        func ask(_ tasks: [KanbanCard], _ status: String) -> TaskStop? { TaskStop.question(tasks, to: status, in: board([]), name: name) }
        XCTAssertNil(ask([waiting], "ready"), "nobody is stopped")
        XCTAssertNil(ask([waiting], KanbanBoard.archived))
        XCTAssertNil(ask([running], "running"))
        let move = ask([running], "ready")
        XCTAssertEqual(move, TaskStop(title: "Stop Ada?", words: "Ada is working on “Pick a venue” now. Moving it to Ready stops that work.",
                                      button: "Stop and Move"))
        let archive = ask([waiting, running, other], KanbanBoard.archived)
        XCTAssertTrue(archive?.title.contains("Ada") == true && archive?.title.contains("Bo") == true)
        XCTAssertTrue(archive?.words.contains("2 of these tasks") == true && archive?.words.contains("Archiving them stops that work.") == true)
        XCTAssertEqual(archive?.button, "Stop and Archive")
        // What it waits for is asked in the same question.
        XCTAssertEqual(TaskStop.waitingTitle(move), "Stop Ada?")
        XCTAssertEqual(TaskStop.waitingTitle(nil), "What Is It Waiting For?")
        XCTAssertEqual(KanbanBoard.moveTitle("ready", from: "running", in: board([])), "Move to Ready…")
        XCTAssertEqual(KanbanBoard.moveTitle(KanbanBoard.archived, from: "running", in: board([])), "Archive…")
    }

    // MARK: - Giving a task to someone else

    @MainActor
    func testTakingWorkFromAnAgentSaysWhoIsStopped() {
        func name(_ id: String?) -> String? { id.map { $0.capitalized } }
        let running = KanbanCard(id: "1", title: "Pick a venue", status: "running", assignee: "ada")
        let other = KanbanCard(id: "2", title: "Book it", status: "running", assignee: "bo")
        let waiting = KanbanCard(id: "3", title: "Pay", status: "todo", assignee: "ada")
        XCTAssertNil(TaskAgentSheet.handover([waiting], to: "bo", name: name))
        XCTAssertNil(TaskAgentSheet.handover([running], to: "ada", name: name), "it has it already")
        let one = TaskAgentSheet.handover([running], to: "bo", name: name)
        XCTAssertEqual(one?.title, "Stop Ada?")
        XCTAssertTrue(one?.words.contains("Ada is working on “Pick a venue”") == true)
        let several = TaskAgentSheet.handover([running, other, waiting], to: nil, name: name)
        XCTAssertTrue(several?.words.contains("2 of these tasks") == true && several?.words.contains("Ada and Bo") == true)
    }

    func testStatusesHaveOneNameEverywhere() {
        XCTAssertEqual(["triage", "blocked", "review", "ready"].map { KanbanBoard.label($0) },
                       ["To Sort Out", "Waiting for Your Answer", "To Review", "Ready"])
        XCTAssertEqual(KanbanBoard.place("review"), "“To Review”")
    }
}
