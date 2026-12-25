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

    /// Hermes stops a working agent for `/new` without asking (gateway/run_busy.py), so the app must ask.
    func testNewChatStopsWorkOnlyWhenTheUserSaysSo() async throws {
        let host = try FakeHost()
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        XCTAssertFalse(gateway.isBusy("assistant"))
        host.streamReply(profile: "assistant", words: ["Hm"], status: "Searching the web", seal: false)
        await eventually { gateway.isBusy("assistant") }
        do {
            try await gateway.startNewChat(in: "assistant")
            XCTFail("must ask first")
        } catch is NewChatWouldStopWork {}
        XCTAssertTrue(host.received(type: "settings.action").isEmpty, "nothing sent: the work goes on")
        let start = Task { try await gateway.startNewChat(in: "assistant", stoppingWork: true) }
        await eventually { !host.received(type: "settings.action").isEmpty }
        host.pushMessage(["seq": 900, "role": "system", "text": "New session started.", "rev": 9000, "session": "s_fresh"],
                         profile: "assistant")
        try await start.value
    }

    /// The instance would use OpenAI's own address instead, and send it another service's key.
    func testAnAddressWithoutHttpIsCaught() {
        func settings(_ source: String, _ address: String) -> DirectVoiceSettings {
            .init(source: source, fish: .init(voice_id: "", model: "", speed: 1), elevenlabs: .init(voice_id: "", model_id: ""),
                  openai: .init(base_url: address, model: "", voice: ""))
        }
        XCTAssertNotNil(DirectVoiceWords.addressProblem(settings("openai", "192.168.1.10:8880/v1")))
        XCTAssertNil(DirectVoiceWords.addressProblem(settings("openai", " http://192.168.1.10:8880/v1")))
        XCTAssertNil(DirectVoiceWords.addressProblem(settings("openai", "")), "OpenAI's own")
        XCTAssertNil(DirectVoiceWords.addressProblem(settings("fish", "nonsense")), "not used")
    }

    /// Waiting for an approval is work too, though Hermes sends no signs of life meanwhile.
    func testAnOpenQuestionCountsAsWork() async throws {
        let host = try FakeHost()
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        host.pushMessage(["seq": 901, "role": "approval", "text": "Run it?", "rev": 9001,
                          "card": ["kind": "approval", "id": "a1", "status": "pending", "title": "Run it?",
                                   "choices": ["once", "deny"]]], profile: "assistant")
        await eventually { gateway.openPrompt(for: "assistant") != nil }
        XCTAssertNil(gateway.agentActivity["assistant"])
        XCTAssertTrue(gateway.isBusy("assistant"))
    }

    /// The app has asked: Hermes' own "Confirm /undo" doesn't ask a second time.
    func testUndoAnswersHermesQuestionItself() async throws {
        let host = try FakeHost()
        host.asksBeforeNewChat = true
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        try await gateway.undoLastTurn(in: "assistant")
        await eventually { !host.received(type: "prompt.respond").isEmpty }
        let replies = host.received(type: "prompt.respond").compactMap { ($0["data"] as? [String: Any])?["choice"] as? String }
        XCTAssertEqual(replies, ["once"])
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

    // MARK: - What the page says (2026-12-24)

    private func usage(_ used: Int?, of total: Int?, cost: Double? = nil) -> ChatSettingsData.Usage {
        .init(input_tokens: nil, output_tokens: nil, total_tokens: nil, context_tokens: used, context_length: total, cost_usd: cost)
    }

    func testHowFullAndTheCost() {
        typealias Words = ChatSettingsWords
        XCTAssertEqual(Words.full(Words.fullness(usage(36_000, of: 200_000))), "This chat is 18% full")
        XCTAssertEqual(Words.full(Words.fullness(usage(0, of: 200_000))), "This chat is 0% full")
        XCTAssertEqual(Words.full(Words.fullness(usage(300, of: 200_000))), "This chat is less than 1% full")
        XCTAssertEqual(Words.fullness(usage(300_000, of: 200_000)), 1, "never past the end of the bar")
        for unknown in [nil, usage(nil, of: 200_000), usage(5, of: nil), usage(5, of: 0)] {
            XCTAssertNil(Words.fullness(unknown), "no bar")
        }
        XCTAssertEqual(Words.full(nil), "How full: —")
        XCTAssertEqual(Words.cost(usage(nil, of: nil, cost: 0.42)), "$0.42 so far")
        XCTAssertEqual(Words.cost(usage(nil, of: nil, cost: 0.004)), "<$0.01 so far")
        XCTAssertEqual(Words.cost(nil), "Cost: —")
    }

    func testTheModelSaysWhetherItIsForThisChatOnly() {
        typealias Words = ChatSettingsWords
        let chosen = ChatSettingsData.Model(model: "anthropic/claude-opus-5-5", provider: nil, this_chat: true)
        XCTAssertEqual(Words.modelName(chosen), "claude-opus-5-5")
        XCTAssertEqual(Words.modelScope(chosen), "Model, this chat only")
        XCTAssertEqual(Words.modelScope(.init(model: "local", provider: nil, this_chat: nil)), "Default model")
        XCTAssertNil(Words.modelName(nil))
        XCTAssertEqual(Words.modelScope(nil), "Model")
    }

    func testChoicesKeepAValueTheAppDoesNotKnow() {
        typealias Words = ChatSettingsWords
        XCTAssertEqual(Words.reasoning("xhigh"), "Extra High")
        XCTAssertEqual(Words.reasoningChoices(current: "high").count, 6)
        XCTAssertEqual(Words.reasoningChoices(current: "ultra").last, .init("ultra", "Ultra"))
        XCTAssertEqual(Words.approvals("smart"), "Smart")
        XCTAssertEqual(Words.approvals("off"), "Never Ask")
        XCTAssertEqual(Words.voiceReplies("voice_notes"), "To My Voice Notes")
        XCTAssertEqual(Words.personality("none"), "None")
        let options: [ChatSettingsData.Personality.Option] = [.init(name: "none", description: nil), .init(name: "pirate", description: nil)]
        XCTAssertEqual(Words.personalityChoices(.init(current: "pirate", options: options)).map(\.title), ["None", "Pirate"])
    }

    func testTheVoiceRowSaysWhatIsHeardAndWhereItLeads() {
        typealias Heard = ChatSettingsWords.Heard
        let hermes = HermesVoiceInfo(available: true, provider: "elevenlabs")
        let quiet = Heard(hermes: hermes, direct: "auto", settings: .init(speak: "off", engine: "iphone"), iphoneVoice: "Samantha")
        XCTAssertEqual(quiet.name, "ElevenLabs", "voice replies use Hermes' voice whatever the speaker uses")
        XCTAssertTrue(quiet.isHermes)
        XCTAssertEqual(quiet.note(agentName: "Juniper"),
                       "Voice replies use ElevenLabs. The speaker under a text reply uses the iPhone voice.")
        let chosen = Heard(hermes: hermes, direct: "auto", settings: .init(voice: "com.apple.samantha"), iphoneVoice: "Samantha")
        XCTAssertEqual(chosen.listen, "the iPhone voice (Samantha)")

        let same = Heard(hermes: hermes, direct: "auto", settings: .init(engine: "hermes"), iphoneVoice: "Samantha")
        XCTAssertNil(same.listen)

        let direct = Heard(hermes: hermes, direct: "fish", settings: .init(engine: "hermes"), iphoneVoice: "Samantha")
        XCTAssertEqual(direct.name, "Fish Audio", "the service Direct Voice talks to")
        XCTAssertEqual(direct.listen, "its Hermes voice (ElevenLabs)", "the speaker still uses Hermes' own")
        let twin = Heard(hermes: hermes, direct: "elevenlabs", settings: .init(engine: "hermes"), iphoneVoice: "Samantha")
        XCTAssertNotNil(twin.listen, "the same service can still be another voice")
        XCTAssertNil(Heard(hermes: hermes, direct: nil, settings: .init(), iphoneVoice: "Samantha").name, "not known yet")

        let none = Heard(hermes: .init(available: false, provider: nil), direct: "fish", settings: .init(engine: "hermes"),
                         iphoneVoice: "Samantha")
        XCTAssertEqual(none.name, "Samantha")
        XCTAssertFalse(none.isHermes, "leads to the iPhone voices")
        let off = Heard(hermes: .init(available: false, provider: nil), direct: nil, settings: .init(speak: "off"), iphoneVoice: "Samantha")
        XCTAssertEqual(off.note(agentName: "Juniper"), "Tap the speaker under a reply to hear it in the iPhone voice.")
    }

    /// Chat Settings and a group's settings save it the same way, and say when it didn't work.
    func testSavingStatusUpdatesSaysWhatWentWrong() async throws {
        let host = try FakeHost()
        try await host.start()
        defer { host.stop() }
        let gateway = try await connected(host)
        let same = await gateway.saveStatusUpdates("minimal", for: "assistant")
        XCTAssertNil(same)
        XCTAssertTrue(host.statusUpdateChanges.isEmpty, "already so: nothing to send")
        let saved = await gateway.saveStatusUpdates("all", for: "assistant")
        XCTAssertNil(saved)
        XCTAssertEqual(host.statusUpdateChanges.last?.value, "all")
        let refused = await gateway.saveStatusUpdates("loud", for: "assistant")
        XCTAssertTrue(refused?.hasPrefix("Couldn't change that: ") == true)
        XCTAssertEqual(gateway.statusUpdates(for: "assistant"), "all")
    }

    func testUnknownPartsDecode() throws {
        let json = #"{"model": null, "reasoning": null, "show_reasoning": null, "fast": null, "yolo": null,"#
            + #" "personality": null, "approvals": null, "title": null, "usage": null}"#
        let settings = try JSONDecoder().decode(ChatSettingsData.self, from: Data(json.utf8))
        XCTAssertNil(settings.model)
        XCTAssertFalse(settings.runsWithoutAsking)
    }
}
