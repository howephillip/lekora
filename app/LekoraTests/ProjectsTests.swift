import XCTest
@testable import Lekora

/// Projects (docs/projects.md, protocol.md §33). Made-up data only.
@MainActor
final class ProjectsTests: XCTestCase {
    private let now = 1_800_000_000.0

    private func chat(_ id: String, _ title: String, current: Bool = false, profile: String = "default") -> [String: Any] {
        ["session_id": id, "title": title, "preview": "Words about \(title)", "source": "lekora", "source_label": "Lekora",
         "started_at": now - 600, "last_at": now, "messages": 3, "current": current, "profile_id": profile]
    }

    private func project(_ id: String, _ name: String, chats: [[String: String]] = [], added: [String] = []) -> [String: Any] {
        ["project_id": id, "name": name, "icon": "🛠", "goal": "Finished before spring", "chats": chats, "added": added,
         "updated_at": now]
    }

    private func ref(_ session: String, _ profile: String = "default") -> [String: String] {
        ["profile_id": profile, "session_id": session]
    }

    private func makeHost() throws -> FakeHost {
        let host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"],
                         ["profile_id": "juniper", "name": "Juniper", "avatar": "sparkles"]]
        host.history = []
        host.chats = [chat("s_now", "Lumber prices", current: true), chat("s_old", "Permit rules")]
        host.currentChat = "s_now"
        host.kanbanTasks = [["id": "t_roof", "title": "Pick a roof", "status": "blocked", "assignee": "juniper"],
                            ["id": "t_floor", "title": "Pour footings", "status": "done", "assignee": "default"]]
        return host
    }

    private func connect(_ host: FakeHost, cache: ChatCacheStore? = nil) async throws -> (GatewayClient, InMemoryCredentialStore) {
        try await host.start()
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default", "juniper"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false, cacheStore: cache)
        await gateway.resumeSavedSession()
        return (gateway, store)
    }

    /// What the phone sent in each message of this type.
    private func payloads(_ type: String, to host: FakeHost) -> [[String: Any]] {
        host.received(type: type).compactMap { $0["data"] as? [String: Any] }
    }

    private func loaded(_ gateway: GatewayClient) async -> Bool {
        await waitUntil { gateway.projects != nil }
    }

    /// The side menu's Projects page belongs to one instance, like the Board.
    func testTheMenusProjectsPage() {
        XCTAssertEqual(SideMenuView.Place.projects("i").instance, "i")
        XCTAssertNotEqual(SideMenuView.Place.projects("i").id, SideMenuView.Place.board("i").id)
        XCTAssertTrue(SideMenuView.isStranded(.projects("gone"), of: ["i"]))
    }

    func testListAndWhatHomeSays() async throws {
        let host = try makeHost()
        host.projects = [project("pr_1", "Garden Shed", chats: [ref("s_now")], added: ["t_roof", "t_floor"]),
                         project("pr_2", "Japan Trip")]
        host.projectNeeds = ["pr_1": [["kind": "task", "board": "default", "task_id": "t_roof", "title": "Pick a roof"]]]
        defer { host.stop() }
        let (gateway, _) = try await connect(host)
        let arrived = await loaded(gateway)
        XCTAssertTrue(arrived)
        XCTAssertEqual(gateway.projects?.map(\.name), ["Garden Shed", "Japan Trip"])
        let shed = try XCTUnwrap(gateway.projects?.first)
        XCTAssertEqual(shed.statusLine, "1 needs you")
        XCTAssertEqual(shed.progress, 0.5)
        XCTAssertEqual(gateway.projects?.last?.statusLine, "No tasks yet")

        await gateway.loadChats(for: "default")
        let chats = try XCTUnwrap(gateway.pastChats["default"])
        func card(_ id: String) throws -> String? {
            var chat = try XCTUnwrap(chats.first { $0.session_id == id })
            chat.profile_id = "default"
            return HomeFeed.card(chat, agentName: "Default", on: gateway).project
        }
        XCTAssertEqual(try card("s_now"), "🛠 Garden Shed", "its row carries the chip")
        XCTAssertNil(try card("s_old"))
        XCTAssertEqual(gateway.project(for: "default", session: "s_now")?.id, "pr_1")
        XCTAssertNil(gateway.project(for: "juniper", session: "s_now"), "another agent's chat of the same id")
    }

    func testMadeFromAChatThenMovedAndTakenOut() async throws {
        let host = try makeHost()
        host.projects = []
        defer { host.stop() }
        let (gateway, _) = try await connect(host)
        let arrived = await loaded(gateway)
        XCTAssertTrue(arrived)

        let shed = try await gateway.createProject(name: "Garden Shed", icon: "🛠", goal: nil,
                                                   chat: ProjectChatRef(profile_id: "default", session_id: "s_old"))
        XCTAssertEqual(shed.chats.map(\.session_id), ["s_old"])
        XCTAssertEqual(gateway.project(for: "default", session: "s_old")?.id, shed.id)
        let sent = try XCTUnwrap(payloads("projects.create", to: host).first)
        XCTAssertNil(sent["goal"], "an empty goal isn't sent")

        let trip = try await gateway.createProject(name: "Japan Trip", icon: nil, goal: "Two weeks")
        XCTAssertEqual(trip.icon, "📁")
        try await gateway.assignChat("s_old", in: "default", to: trip.id)
        XCTAssertEqual(gateway.project(for: "default", session: "s_old")?.id, trip.id, "a chat is in one project only")
        XCTAssertEqual(gateway.projects?.first { $0.id == shed.id }?.chats, [])

        try await gateway.assignChat("s_old", in: "default", to: nil)
        XCTAssertNil(gateway.project(for: "default", session: "s_old"))
        let last = try XCTUnwrap(payloads("projects.assign", to: host).last)
        XCTAssertTrue(last["project_id"] is NSNull, "taking a chat out says null, not nothing")

        do {
            _ = try await gateway.createProject(name: "", icon: nil, goal: nil)
            XCTFail("an empty name is refused")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "INVALID_REQUEST")
        }
    }

    func testNewChatInAProject() async throws {
        let host = try makeHost()
        host.projects = [project("pr_1", "Garden Shed", chats: [ref("s_now")])]
        host.newChatSession = "s_fresh"
        host.projectCurrent = ["default": "s_fresh"]
        defer { host.stop() }
        let (gateway, _) = try await connect(host)
        let arrived = await loaded(gateway)
        XCTAssertTrue(arrived)

        try await gateway.startNewChat(in: "default", project: "pr_1")
        XCTAssertEqual(gateway.currentChat["default"], "s_fresh")
        XCTAssertEqual(host.received(type: "settings.action").count, 1, "Hermes' own New Chat")
        XCTAssertEqual(payloads("projects.assign", to: host).first?["session_id"] as? String, "current")
        XCTAssertEqual(gateway.project(for: "default", session: "s_fresh")?.id, "pr_1", "the header finds it")
    }

    func testNothingGoesInWhenTheNewChatDoesNotStart() async throws {
        let host = try makeHost()
        host.projects = [project("pr_1", "Garden Shed"), project("pr_2", "Japan Trip", chats: [ref("s_now")])]
        defer { host.stop() }
        let (gateway, _) = try await connect(host)
        let arrived = await loaded(gateway)
        XCTAssertTrue(arrived)

        do {
            try await gateway.startNewChat(in: "default", project: "pr_1")
            XCTFail("the chat didn't move on")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "NEW_CHAT")
        }
        XCTAssertEqual(host.received(type: "projects.assign").count, 0, "the old chat isn't moved")
        XCTAssertEqual(gateway.project(for: "default", session: "s_now")?.id, "pr_2")
    }

    func testNothingGoesInWhenTheCurrentChatCannotBeLearnt() async throws {
        let host = try makeHost()
        host.projects = [project("pr_1", "Garden Shed")]
        host.refusesChatsList = true
        defer { host.stop() }
        let (gateway, _) = try await connect(host)
        let arrived = await loaded(gateway)
        XCTAssertTrue(arrived)

        do {
            try await gateway.startNewChat(in: "default", project: "pr_1")
            XCTFail("which chat it's on isn't known")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "NEW_CHAT")
        }
        XCTAssertEqual(host.received(type: "settings.action").count, 0, "no new chat is started either")
        XCTAssertEqual(host.received(type: "projects.assign").count, 0)
    }

    func testOpeningAChatFromItsProject() {
        let shed = ProjectKey(instanceId: "i", projectId: "pr_1")
        let juniper = AgentKey(instanceId: "i", profileId: "juniper")
        let atlas = AgentKey(instanceId: "i", profileId: "atlas")
        func open(_ chat: AgentKey, _ path: [AgentsHomeView.Route]) -> [AgentsHomeView.Route] {
            AgentsHomeView.path(path, opening: chat, fromProject: shed)
        }
        XCTAssertEqual(open(juniper, [.project(shed)]), [.project(shed), .chat(juniper)])
        XCTAssertEqual(open(juniper, [.chat(juniper), .project(shed)]), [.chat(juniper)], "back to it, not a second copy")
        XCTAssertEqual(open(atlas, [.chat(juniper), .project(shed)]), [.chat(atlas)], "one chat at a time, in its place")
        XCTAssertEqual(open(atlas, [.agent(juniper), .chat(juniper), .project(shed)]), [.agent(juniper), .chat(atlas)])
        XCTAssertEqual(open(juniper, []), [], "the page was left while the new chat started")
        XCTAssertEqual(open(juniper, [.project(shed), .agent(atlas)]), [.project(shed), .agent(atlas)])
    }

    func testThePageAndItsBoardTasks() async throws {
        let host = try makeHost()
        host.projects = [project("pr_1", "Garden Shed", chats: [ref("s_now")])]
        host.projectHandoffs = ["pr_1": [["board": "default", "task_id": "t_hw", "title": "Find hardware", "status": "working",
                                          "profile_id": "juniper", "added": "handoff"]]]
        host.projectFiles = ["pr_1": [["file_id": "f_1", "name": "Cut list.pdf", "mime": "application/pdf", "size": 1200,
                                       "profile_id": "default", "session_id": "s_now", "at": now]]]
        defer { host.stop() }
        let (gateway, _) = try await connect(host)
        let arrived = await loaded(gateway)
        XCTAssertTrue(arrived)

        var detail = try await gateway.projectDetail("pr_1")
        XCTAssertEqual(detail.chats.map(\.title), ["Lumber prices"])
        XCTAssertEqual(detail.chats.first?.instance_id, host.instanceId)
        XCTAssertEqual(detail.tasks.map(\.removable), [false], "a hand-off can't be removed")
        XCTAssertEqual(detail.files.first?.file.kind, "document")

        try await gateway.setProjectTask("pr_1", board: "default", taskId: "t_floor", on: true)
        XCTAssertEqual(gateway.projects?.first?.tasks_total, 2)
        XCTAssertEqual(gateway.projects?.first?.tasks_done, 1)
        detail = try await gateway.projectDetail("pr_1")
        XCTAssertEqual(detail.tasks.map(\.task_id), ["t_floor", "t_hw"])
        XCTAssertEqual(detail.tasks.first?.removable, true)

        try await gateway.setProjectTask("pr_1", board: "default", taskId: "t_floor", on: false)
        XCTAssertEqual(gateway.projects?.first?.tasks_total, 1)
        let sent = try XCTUnwrap(payloads("projects.task", to: host).last)
        XCTAssertEqual(sent["on"] as? Bool, false)

        do {
            try await gateway.setProjectTask("pr_1", board: "default", taskId: "t_nope", on: true)
            XCTFail("no such task")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "UNKNOWN_TASK")
        }
    }

    func testRenameDeleteAndNewsFromAnotherPhone() async throws {
        let host = try makeHost()
        host.projects = [project("pr_1", "Garden Shed", chats: [ref("s_now")])]
        defer { host.stop() }
        let (gateway, _) = try await connect(host)
        let arrived = await loaded(gateway)
        XCTAssertTrue(arrived)

        try await gateway.updateProject("pr_1", name: "Shed", icon: "🏠", goal: "")
        XCTAssertEqual(gateway.projects?.first?.name, "Shed")
        XCTAssertEqual(gateway.projects?.first?.goal, "")

        host.projects?.append(project("pr_2", "Japan Trip"))
        host.announceProjectsChanged()
        let heard = await waitUntil { gateway.projects?.count == 2 }
        XCTAssertTrue(heard, "projects.changed asks again")
        XCTAssertGreaterThan(gateway.projectChanges, 0)

        try await gateway.deleteProject("pr_1")
        XCTAssertEqual(gateway.projects?.map(\.id), ["pr_2"])
        XCTAssertNil(gateway.project(for: "default", session: "s_now"))
        do {
            _ = try await gateway.projectDetail("pr_1")
            XCTFail("it's gone")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "UNKNOWN_PROJECT")
        }
    }

    func testAnOlderPluginShowsNothing() async throws {
        let host = try makeHost()  // `projects` nil: it doesn't know the messages
        defer { host.stop() }
        let (gateway, _) = try await connect(host)
        let asked = await waitUntil { !host.received(type: "projects.list").isEmpty }
        XCTAssertTrue(asked)
        try await Task.sleep(nanoseconds: 300_000_000)
        await gateway.loadProjects()
        XCTAssertNil(gateway.projects)
        XCTAssertEqual(host.received(type: "projects.list").count, 1, "not asked again on this connection")
        XCTAssertTrue(gateway.isOnline, "and the connection is fine")
        await gateway.loadChats(for: "default")
        var chat = try XCTUnwrap(gateway.pastChats["default"]?.first)
        chat.profile_id = "default"
        XCTAssertNil(HomeFeed.card(chat, agentName: "Default", on: gateway).project)
    }

    func testKeptForTheNextLaunch() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("projects-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = ChatCacheStore(directory: folder)
        let host = try makeHost()
        host.projects = [project("pr_1", "Garden Shed", chats: [ref("s_now")])]
        let (gateway, store) = try await connect(host, cache: cache)
        let arrived = await loaded(gateway)
        XCTAssertTrue(arrived)
        let kept = await waitUntil { cache.load(instanceId: host.instanceId)?.projects?.first?.name == "Garden Shed" }
        XCTAssertTrue(kept)
        host.stop()
        let next = GatewayClient(keychain: store, requireTLS: false, cacheStore: cache)
        XCTAssertEqual(next.projects?.map(\.name), ["Garden Shed"], "there before connecting")
    }

    func testWhatIsSent() throws {
        let summary = ProjectSummary(project_id: "pr_1", name: "Garden Shed", icon: "🛠", goal: "Finished before spring",
                                     agents: ["juniper"], chats: [], tasks_done: 1, tasks_total: 2, needs_you: 0, working: 1)
        let detail = ProjectDetail(
            project: summary,
            chats: [ChatSessionInfo(profile_id: "juniper", session_id: "s", title: "Lumber prices")],
            tasks: [ProjectTask(board: "default", task_id: "a", title: "Pour footings", profile_id: "juniper",
                                status: "done", detail: nil, added: "board"),
                    ProjectTask(board: "default", task_id: "b", title: "Pick a roof", profile_id: nil,
                                status: "blocked", detail: nil, added: "board")],
            files: [ProjectFile(file_id: "f", name: "Cut list.pdf", mime: "application/pdf", size: 1, kind: nil,
                                profile_id: "juniper", session_id: "s", at: nil)],
            needs: [])
        let text = ProjectSharing.summary(of: detail) { $0.capitalized }
        XCTAssertEqual(text, """
        🛠 Garden Shed
        Finished before spring

        Tasks (1 of 2 done)
        - Done: Pour footings (Juniper)
        - Needs you: Pick a roof

        Chats
        - Lumber prices (Juniper)

        Files
        - Cut list.pdf

        """)
        var untitled = detail
        untitled.chats = [ChatSessionInfo(profile_id: "juniper", session_id: "s", preview: "my private words")]
        let without = ProjectSharing.summary(of: untitled, without: ["f"]) { $0.capitalized }
        XCTAssertFalse(without.contains("private"), "never a message's words")
        XCTAssertTrue(without.contains("- Untitled chat (Juniper)"))
        XCTAssertFalse(without.contains("Cut list.pdf"), "a file that isn't being sent isn't listed")
        XCTAssertFalse(without.contains("Files"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("send-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try ProjectSharing.summaryFile(text, named: "../Shed: 8/10", in: folder)
        XCTAssertEqual(file.lastPathComponent, "-Shed- 8-10.txt")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
        XCTAssertTrue(ProjectSummaryItem.wantsWords(.mail))
        XCTAssertFalse(ProjectSummaryItem.wantsWords(.airDrop), "everything else gets the text file")
    }

    func testDocumentsAreSentAsFilesNamedAfterThem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("docs-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try ProjectSharing.documentsFolder(in: root)

        func file(_ title: String, _ kind: String = "markdown", language: String? = nil,
                  content: String = "words") throws -> String {
            let document = ArtifactDetail(artifact_id: "a", title: title, kind: kind, language: language, version: 2,
                                          shown_version: 2, content: content, versions: [])
            let url = try ProjectSharing.documentFile(document, in: folder)
            XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, folder.lastPathComponent, "never elsewhere")
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), content)
            return url.lastPathComponent
        }

        XCTAssertEqual(try file("Cut list"), "Cut list.md")
        XCTAssertEqual(try file("Cut list", content: "other words"), "Cut list 2.md", "the first one isn't written over")
        XCTAssertEqual(try file("cut LIST"), "cut LIST 3.md")
        XCTAssertEqual(try file("Cut list", "html"), "Cut list.html")
        XCTAssertEqual(try file("notes.md"), "notes.md", "the ending isn't doubled")
        XCTAssertEqual(try file("Build", "code", language: "dockerfile"), "Dockerfile")
        XCTAssertEqual(try file("Run", "code", language: "dockerfile"), "Dockerfile 2")
        XCTAssertEqual(try file("../Shed: 8/10"), "-Shed- 8-10.md")
        XCTAssertEqual(try file(".env"), "env.md", "not hidden")
        XCTAssertEqual(try file("Two\nlines"), "Two lines.md")
        XCTAssertEqual(try file("   "), "Artifact.md")
        let long = try file(String(repeating: "👨‍👩‍👧‍👦", count: 80))
        XCTAssertLessThan(long.utf8.count, 255)
        XCTAssertTrue(long.hasSuffix(".md"))

        _ = try ProjectSharing.documentsFolder(in: root)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], "emptied for each send")
    }

    func testOneEmojiForAnIcon() {
        XCTAssertEqual(ProjectText.emoji(in: "🛠️"), "🛠️")
        XCTAssertEqual(ProjectText.emoji(in: "📁✈️"), "✈️", "the newest one")
        XCTAssertEqual(ProjectText.emoji(in: "\u{1F6E0}"), "\u{1F6E0}", "a hammer saved without the picture mark is kept")
        XCTAssertNil(ProjectText.emoji(in: "a1#©"))
        XCTAssertEqual(ProjectText.emoji(in: "x🏠y"), "🏠")
    }
}
