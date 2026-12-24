import XCTest
@testable import Lekora

/// Per-chat settings (docs/chat-settings.md).
@MainActor
final class ChatSettingsTests: XCTestCase {
    private func connected(_ host: FakeHost) async throws -> GatewayClient {
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["assistant"], activeProfileId: "assistant").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        return gateway
    }

    func testSettingsLoadFromTheHost() async throws {
        let host = try FakeHost()
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        await gateway.loadSettings(for: "assistant")
        let settings = try XCTUnwrap(gateway.chatSettings["assistant"])
        XCTAssertEqual(settings.model?.model, "anthropic/claude-opus-5-5")
        XCTAssertEqual(settings.reasoning?.effort, "medium")
        XCTAssertEqual(settings.title, "Ramen plans")
        XCTAssertEqual(settings.personality?.options.map(\.name), ["pirate"])
        XCTAssertEqual(settings.usage?.context_length, 200000)
        XCTAssertEqual(settings.runsWithoutAsking, false)
        XCTAssertEqual(host.received(type: "settings.get").last?["profile_id"] as? String, "assistant")
    }

    func testAutoApproveShowsStraightAway() async throws {
        let host = try FakeHost()
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        await gateway.loadSettings(for: "assistant")
        try await gateway.changeSetting("yolo", to: .flag(true), in: "assistant")
        XCTAssertEqual(gateway.chatSettings["assistant"]?.runsWithoutAsking, true, "the amber badge shows")
        let sent = try XCTUnwrap(host.received(type: "settings.set").last?["data"] as? [String: Any])
        XCTAssertEqual(sent["key"] as? String, "yolo")
        XCTAssertEqual(sent["value"] as? Bool, true)

        try await gateway.changeSetting("yolo", to: .flag(false), in: "assistant")
        try await gateway.changeSetting("approvals", to: .text("off"), in: "assistant")
        XCTAssertEqual(gateway.chatSettings["assistant"]?.runsWithoutAsking, true, "approvals off also runs without asking")
    }

    func testARefusedChangeKeepsTheOldValue() async throws {
        let host = try FakeHost()
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        await gateway.loadSettings(for: "assistant")
        do {
            try await gateway.changeSetting("fast", to: .text("warp"), in: "assistant")
            XCTFail("should be refused")
        } catch {}
        XCTAssertEqual(gateway.chatSettings["assistant"]?.fast, "normal")
    }

    func testActionsGoToTheHost() async throws {
        let host = try FakeHost()
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        try await gateway.runChatAction("compress", in: "assistant")
        let sent = try XCTUnwrap(host.received(type: "settings.action").last?["data"] as? [String: Any])
        XCTAssertEqual(sent["action"] as? String, "compress")
    }

    /// New Chat is one tap (owner, 2026-12-24): choosing the agent answers Hermes' "Confirm /new", once.
    func testNewChatAnswersHermesQuestionItself() async throws {
        let host = try FakeHost()
        host.asksBeforeNewChat = true
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        let start = Task { try await gateway.startNewChat(in: "assistant") }
        let answered = await waitUntil { !host.received(type: "prompt.respond").isEmpty }
        XCTAssertTrue(answered, "no second question for the user")
        host.pushMessage(["seq": 900, "role": "system", "text": "New session started.", "rev": 9000, "session": "s_fresh"],
                         profile: "assistant")
        try await start.value
        XCTAssertEqual(gateway.currentChat["assistant"], "s_fresh", "returns on the fresh chat")
        let replies = host.received(type: "prompt.respond").compactMap { ($0["data"] as? [String: Any])?["choice"] as? String }
        XCTAssertEqual(replies, ["once"], "this once: Hermes' own setting stays as it is")
    }

    func testNewChatLeavesTheQuestionWhileTheAgentIsWorking() async throws {
        let host = try FakeHost()
        host.asksBeforeNewChat = true
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        host.streamReply(profile: "assistant", words: ["Hm"], status: "Searching the web", seal: false)
        await eventually { gateway.agentActivity["assistant"] != nil }
        try await gateway.startNewChat(in: "assistant")
        await eventually { gateway.openPrompt(for: "assistant")?.kind == .confirm }
        XCTAssertTrue(host.received(type: "prompt.respond").isEmpty, "a new chat would cut its work off: the user decides")
    }

    // MARK: - Status Updates (docs/status-updates.md)

    private func eventually(file: StaticString = #filePath, line: UInt = #line,
                            _ condition: () -> Bool) async {
        let ok = await waitUntil(condition)
        XCTAssertTrue(ok, "never happened", file: file, line: line)
    }

    func testMinimalHidesBoardUpdatesButKeepsWhatNeedsYou() async throws {
        let host = try FakeHost()
        host.readMarkers["assistant"] = 2  // everything so far is read
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        XCTAssertEqual(gateway.statusUpdates(for: "assistant"), "minimal", "the default, also with older plugins")

        host.sendNotice("✔ [default] @ashlyn Kanban t_bc26c19f done — Audit howeitsdone.com", group: "board")
        host.sendNotice("👁️ Hindsight — recalled 166 memories", group: "memory")
        let shown = { gateway.visibleEntries(for: "assistant").map(\.text) }
        await eventually { gateway.timeline.entries(for: "assistant").count == 4 }
        XCTAssertEqual(shown(), ["Hello from earlier", "Hi! Welcome back."], "hidden, but kept")
        XCTAssertFalse(gateway.hasUnread("assistant"), "a hidden update never shows the unread dot")

        host.sendNotice("🛑 [default] @ashlyn Kanban t_b9ae9bfe routed to TRIAGE — needs a human decision",
                        group: "important")
        await eventually { gateway.visibleEntries(for: "assistant").count == 3 }
        XCTAssertEqual(gateway.visibleEntries(for: "assistant").last?.role, .system)
        XCTAssertTrue(gateway.hasUnread("assistant"), "what needs you counts as new")
    }

    func testAllShowsEverythingAndIsSavedOnTheInstance() async throws {
        let host = try FakeHost()
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        host.sendNotice("⚡ Interrupting current task (iteration 2/90)…", group: "busy")
        await eventually { gateway.timeline.entries(for: "assistant").count == 3 }
        XCTAssertEqual(gateway.visibleEntries(for: "assistant").count, 2)

        try await gateway.setStatusUpdates("all", for: "assistant")
        XCTAssertEqual(host.statusUpdateChanges.last?.chat, "assistant")
        XCTAssertEqual(host.statusUpdateChanges.last?.value, "all")
        XCTAssertEqual(gateway.visibleEntries(for: "assistant").count, 3, "earlier updates show again")

        host.changeStatusUpdatesElsewhere("minimal", chat: "assistant")
        await eventually { gateway.statusUpdates(for: "assistant") == "minimal" }
        XCTAssertEqual(gateway.visibleEntries(for: "assistant").count, 2)

        do {
            try await gateway.setStatusUpdates("loud", for: "assistant")
            XCTFail("should be refused")
        } catch {}
        XCTAssertEqual(gateway.statusUpdates(for: "assistant"), "minimal", "a refused change keeps the old value")
    }

    func testTheInstanceSaysEachChatsSetting() async throws {
        let host = try FakeHost()
        host.statusUpdates = ["assistant": "all"]
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        await eventually { gateway.statusUpdates(for: "assistant") == "all" }
    }

    func testAnOldBoardPingSavedAsAReplyTidiesUp() async throws {
        let host = try FakeHost()
        host.history.append((3, "assistant", "✔ [default] @carl Kanban t_2eff9010 done — Research", "assistant"))
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        await eventually { gateway.visibleEntries(for: "assistant").count == 3 }
        XCTAssertEqual(gateway.visibleEntries(for: "assistant").last?.role, .agent)

        host.retagAsNotice(seq: 3, group: "board")  // the plugin recognised it
        await eventually { gateway.visibleEntries(for: "assistant").count == 2 }
        XCTAssertEqual(gateway.timeline.entries(for: "assistant").last?.role, .system)
        XCTAssertEqual(gateway.timeline.entries(for: "assistant").last?.notice, "board")
    }

    func testUnknownPartsDecode() throws {
        let json = #"{"model": null, "reasoning": null, "show_reasoning": null, "fast": null, "yolo": null,"#
            + #" "personality": null, "approvals": null, "title": null, "usage": null}"#
        let settings = try JSONDecoder().decode(ChatSettingsData.self, from: Data(json.utf8))
        XCTAssertNil(settings.model)
        XCTAssertFalse(settings.runsWithoutAsking)
    }
}
