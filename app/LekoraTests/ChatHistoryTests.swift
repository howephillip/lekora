import Combine
import XCTest
@testable import Lekora

/// Chat history kept on the phone, older pages, and unread dots (docs/chat-history.md).
@MainActor
final class ChatHistoryTests: XCTestCase {
    private var host: FakeHost!
    private var cacheDir: URL!

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [
            ["profile_id": "default", "name": "Home", "avatar": "sparkles"],
            ["profile_id": "bruce", "name": "Bruce", "avatar": "sparkles"],
        ]
        host.history = [
            (1, "user", "Plan my weekend", "default"),
            (2, "assistant", "How about a hike?", "default"),
            (3, "assistant", "Bruce here, the report is done.", "bruce"),
        ]
        try await host.start()
        cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("lekora-cache-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        host.stop()
        host = nil
        try? FileManager.default.removeItem(at: cacheDir)
    }

    private var cacheStore: ChatCacheStore { ChatCacheStore(directory: cacheDir) }

    private func savedStore(active: String = "default") throws -> InMemoryCredentialStore {
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default", "bruce"], activeProfileId: active).save(to: store)
        return store
    }

    private func connected(_ store: InMemoryCredentialStore, cache: Bool = true) async -> GatewayClient {
        let gateway = GatewayClient(keychain: store, requireTLS: false, cacheStore: cache ? cacheStore : nil)
        await gateway.resumeSavedSession()
        return gateway
    }

    private func lastHello() -> [String: Any] {
        host.received(type: "hello").last?["data"] as? [String: Any] ?? [:]
    }

    private func reads() -> [(String, Int)] {
        host.received(type: "chat.read").compactMap { env in
            guard let profile = env["profile_id"] as? String,
                  let seq = (env["data"] as? [String: Any])?["seq"] as? Int else { return nil }
            return (profile, seq)
        }
    }

    // MARK: - Kept on the phone

    func testChatsShowOnLaunchBeforeConnectingAndOnlyChangesAreFetched() async throws {
        let store = try savedStore()
        let first = await connected(store)
        _ = await waitUntil { first.timeline.entries.count == 3 }
        first.saveCacheNow()
        first.disconnect()

        let relaunched = GatewayClient(keychain: store, requireTLS: false, cacheStore: cacheStore)
        XCTAssertEqual(relaunched.timeline.entries(for: "default").map(\.text),
                       ["Plan my weekend", "How about a hike?"], "shown before the host answers")
        XCTAssertTrue(relaunched.hasCachedChats)
        XCTAssertEqual(relaunched.activeProfile?.name, "Home")

        await relaunched.resumeSavedSession()
        XCTAssertEqual(lastHello()["since_rev"] as? Int, 30, "asks only for what changed")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(relaunched.timeline.entries.count, 3, "nothing duplicated")
    }

    func testMessagesCachedWithoutTimesGetThemOnceTheHostSendsTimes() async throws {
        host.messageTime = nil  // a host from before message times
        let store = try savedStore()
        let first = await connected(store)
        _ = await waitUntil { first.timeline.entries.count == 3 }
        await first.sendMessage("Mine")  // sent from here: keeps the phone's own time
        _ = await waitUntil { first.timeline.entries.count == 5 }
        first.saveCacheNow()
        first.disconnect()

        let offline = GatewayClient(keychain: store, requireTLS: false, cacheStore: cacheStore)
        XCTAssertNotNil(offline.timeline.entries.first { $0.text == "Mine" }?.date, "own times survive a relaunch")

        host.messageTime = "2026-11-08T12:00:00Z"  // the host is updated
        let relaunched = await connected(store)
        XCTAssertEqual(lastHello()["since_rev"] as? Int, 50, "only what changed: nothing is thrown away")
        let dated = await waitUntil { relaunched.timeline.entries.allSatisfy { $0.date != nil } }
        XCTAssertTrue(dated, "times filled in")
        XCTAssertEqual(relaunched.timeline.entries.count, 5)
    }

    func testCorrectionMadeWhileAwayArrives() async throws {
        let store = try savedStore()
        let first = await connected(store)
        _ = await waitUntil { first.timeline.entries.count == 3 }
        first.saveCacheNow()
        first.disconnect()

        host.correct(seq: 2, text: "How about a hike? Bring water.")
        let relaunched = await connected(store)
        let updated = await waitUntil {
            relaunched.timeline.entries.first { $0.seq == 2 }?.text == "How about a hike? Bring water."
        }
        XCTAssertTrue(updated)
        XCTAssertEqual(relaunched.timeline.entries.count, 3)
    }

    func testOwnMessageGetsItsNumberAndIsKept() async throws {
        let store = try savedStore()
        let gateway = await connected(store)
        _ = await waitUntil { gateway.timeline.entries.count == 3 }
        await gateway.sendMessage("Thanks!")
        let numbered = await waitUntil { gateway.timeline.entries.first { $0.text == "Thanks!" }?.seq == 4 }
        XCTAssertTrue(numbered, "matched by client_id")
        XCTAssertEqual(gateway.timeline.entries.filter { $0.text == "Thanks!" }.count, 1)
        let answered = await waitUntil { gateway.timeline.entries.last?.text == "default says: Thanks!" }
        XCTAssertTrue(answered)
        gateway.saveCacheNow()
        XCTAssertEqual(cacheStore.load(instanceId: host.instanceId)?.entries.last?.text, "default says: Thanks!")
    }

    func testForgetHostDeletesTheCache() async throws {
        let gateway = await connected(try savedStore())
        _ = await waitUntil { gateway.timeline.entries.count == 3 }
        gateway.saveCacheNow()
        XCTAssertNotNil(cacheStore.load(instanceId: host.instanceId))
        await gateway.forgetHost()
        XCTAssertNil(cacheStore.load(instanceId: host.instanceId))
    }

    // MARK: - Recent replay and older pages

    func testNewPhoneGetsRecentMessagesThenOlderOnesWhenScrollingUp() async throws {
        host.history = (1...7).map { ($0, $0 % 2 == 0 ? "assistant" : "user", "m\($0)", "default") }
        host.recentLimit = 3
        let gateway = await connected(try savedStore(), cache: false)
        XCTAssertEqual(lastHello()["since_rev"] as? Int, 0)
        _ = await waitUntil { gateway.timeline.entries.count == 3 }
        XCTAssertEqual(gateway.timeline.entries.map(\.text), ["m5", "m6", "m7"])
        XCTAssertTrue(gateway.canLoadOlder("default"))

        let older = await gateway.fetchOlderPage("default")
        gateway.applyOlderPage(try XCTUnwrap(older), for: "default")
        XCTAssertEqual(gateway.timeline.entries.map(\.text), (1...7).map { "m\($0)" }, "inserted above, in order")
        XCTAssertFalse(gateway.canLoadOlder("default"), "whole history is here")
        let fetch = try XCTUnwrap(host.received(type: "history.fetch").last)
        XCTAssertEqual(fetch["profile_id"] as? String, "default")
        XCTAssertEqual((fetch["data"] as? [String: Any])?["before_seq"] as? Int, 5)
    }

    func testRecentReplayReplacesWhatWasCached() {
        var timeline = ChatTimeline()
        timeline.applyIncoming(seq: 1, profileId: "default", role: "assistant", text: "old")
        timeline.addOutgoing(id: "local", profileId: "default", text: "unsent")
        timeline.replaceSavedWithRecent()
        XCTAssertEqual(timeline.entries.map(\.text), ["unsent"])
    }

    // MARK: - Unread dots

    func testOtherAgentsRepliesShowAsUnreadAndClearWhenOpened() async throws {
        let gateway = await connected(try savedStore())
        _ = await waitUntil { gateway.timeline.entries.count == 3 }
        gateway.setChatVisible(true)

        XCTAssertFalse(gateway.hasUnread("default"), "the open chat is read")
        XCTAssertTrue(gateway.hasUnread("bruce"))
        XCTAssertTrue(gateway.otherAgentsHaveUnread)
        _ = await waitUntil { self.reads().contains { $0 == ("default", 2) } }

        gateway.switchToProfile("bruce")
        XCTAssertFalse(gateway.hasUnread("bruce"))
        XCTAssertFalse(gateway.otherAgentsHaveUnread)
        let told = await waitUntil { self.reads().contains { $0 == ("bruce", 3) } }
        XCTAssertTrue(told, "the host (and so the other phones) hear about it")
    }

    func testNothingIsMarkedReadWhileTheChatIsNotOnScreen() async throws {
        let gateway = await connected(try savedStore())
        _ = await waitUntil { gateway.timeline.entries.count == 3 }
        XCTAssertTrue(gateway.hasUnread("default"))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(reads().isEmpty)
    }

    func testReadingOnAnotherPhoneClearsTheDot() async throws {
        let gateway = await connected(try savedStore())
        _ = await waitUntil { gateway.timeline.entries.count == 3 }
        XCTAssertTrue(gateway.hasUnread("bruce"))
        host.readElsewhere(profile: "bruce", seq: 3)
        let cleared = await waitUntil { !gateway.hasUnread("bruce") }
        XCTAssertTrue(cleared)
    }

    func testHostsReadMarkersAreUsedOnConnect() async throws {
        host.readMarkers = ["bruce": 3]
        let gateway = await connected(try savedStore())
        _ = await waitUntil { gateway.timeline.entries.count == 3 }
        XCTAssertFalse(gateway.hasUnread("bruce"))
    }

    func testReplyArrivingInTheOpenChatIsReadStraightAway() async throws {
        let gateway = await connected(try savedStore(active: "bruce"))
        _ = await waitUntil { gateway.timeline.entries.count == 3 }
        gateway.setChatVisible(true)
        host.streamReply(profile: "bruce", words: ["All", "done."])
        _ = await waitUntil { gateway.timeline.entries.count == 4 }
        XCTAssertFalse(gateway.hasUnread("bruce"))
        let told = await waitUntil { self.reads().contains { $0 == ("bruce", 4) } }
        XCTAssertTrue(told)
    }

    func testOlderHostShowsNoDots() async throws {
        host.legacyHello = true
        let gateway = await connected(try savedStore())
        _ = await waitUntil { gateway.timeline.entries.count == 3 }
        XCTAssertFalse(gateway.hostTracksRead)
        XCTAssertFalse(gateway.hasUnread("bruce"))
    }

    // MARK: - Timeline rules

    func testCorrectionToAMessageOlderThanWhatsHeldIsSkippedUntilItsPageLoads() {
        var timeline = ChatTimeline()
        timeline.applyIncoming(seq: 10, profileId: "default", role: "assistant", text: "ten")
        timeline.applyIncoming(seq: 4, profileId: "default", role: "assistant", text: "four, corrected")
        XCTAssertEqual(timeline.entries.map(\.seq), [10], "no gap left in the history")
        timeline.applyPage(profileId: "default", messages: [ChatMessageData(seq: 4, role: "assistant", text: "four, corrected")],
                           hasMore: false)
        XCTAssertEqual(timeline.entries.map(\.seq), [4, 10])
        XCTAssertTrue(timeline.completeProfiles.contains("default"))
    }

    func testCacheKeepsSavedMessagesOnlyAndTrimsLongChats() {
        var timeline = ChatTimeline()
        for seq in 1...5 { timeline.applyIncoming(seq: seq, profileId: "default", role: "assistant", text: "m\(seq)") }
        timeline.applyPage(profileId: "default", messages: [], hasMore: false)
        timeline.applyDraft(draftId: "live-1", profileId: "default", text: "writing…")
        timeline.addOutgoing(id: "local", profileId: "default", text: "unsent")
        let kept = timeline.cacheSnapshot(perProfile: 3)
        XCTAssertEqual(kept.entries.map(\.text), ["m3", "m4", "m5"])
        XCTAssertFalse(kept.completeProfiles.contains("default"), "older ones now load from the host")
    }
}

/// Several live chats per agent (docs/multiple-chats.md, protocol.md §37): everything lands in the right one.
@MainActor
final class MultipleChatsTests: XCTestCase {
    private var host: FakeHost!
    private var cacheDir: URL!
    private let other = "default.c-aaaaaaaaaaaaaaaa"

    override func setUp() async throws {
        host = try FakeHost()
        host.multiChat = true
        host.profiles = [
            ["profile_id": "default", "name": "Home", "avatar": "sparkles"],
            ["profile_id": "bruce", "name": "Bruce", "avatar": "sparkles"],
        ]
        host.history = [
            (1, "user", "Plan my weekend", "default"),
            (2, "assistant", "How about a hike?", "default"),
            (3, "assistant", "The other chat speaking", other),
            (4, "assistant", "Bruce here", "bruce"),
        ]
        host.readMarkers = ["default": 2, "bruce": 4]
        try await host.start()
        cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("lekora-cache-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        host.stop()
        host = nil
        try? FileManager.default.removeItem(at: cacheDir)
    }

    /// The owner's report: voice turned on in one chat also answered aloud in the agent's other chats.
    func testVoiceRepliesAreSwitchedOnPerChat() async throws {
        let gateway = await connected(try savedStore())
        await gateway.loadVoiceSettings(for: "default")
        await gateway.loadVoiceSettings(for: other)

        var settings = try XCTUnwrap(gateway.voiceSettings[other])
        settings.speak = "always"
        settings.rate = 0.8
        try await gateway.setVoiceSettings(settings, for: other)

        XCTAssertEqual(gateway.voiceSettings[other]?.speak, "always")
        XCTAssertEqual(gateway.voiceSettings["default"]?.speak, "off", "the main chat keeps its own switch")
        XCTAssertEqual(gateway.voiceSettings["default"]?.rate, 0.8, "the voice itself is the agent's")
        XCTAssertEqual(host.chatSpeak[other], "always", "the request says which chat")

        await gateway.loadVoiceSettings(for: "default")
        XCTAssertEqual(gateway.voiceSettings[other]?.speak, "always", "reading one chat doesn't switch another")
        gateway.shutDown()
    }

    /// Private asks by agent, which may only ever have had one of its other chats read.
    func testTheAgentsVoiceIsKnownFromAnyOfItsChats() async throws {
        host.voiceSettings = ["speak": "always", "engine": "hermes", "rate": 0.8, "style": "personality"]
        host.chatSpeak[other] = "always"
        let gateway = await connected(try savedStore())
        await gateway.loadVoiceSettings(for: other)

        let shared = try XCTUnwrap(gateway.voiceSettings["default"])
        XCTAssertEqual(shared.engine, "hermes")
        XCTAssertEqual(shared.rate, 0.8)
        XCTAssertEqual(shared.speak, "off", "that switch was the other chat's")
        XCTAssertEqual(shared.style, "tts")
        XCTAssertEqual(gateway.voiceSettings[other]?.speak, "always")

        // The main chat's own, once read, takes its place, and another chat doesn't switch it off again.
        await gateway.loadVoiceSettings(for: "default")
        XCTAssertEqual(gateway.voiceSettings["default"]?.speak, "always")
        await gateway.loadVoiceSettings(for: other)
        XCTAssertEqual(gateway.voiceSettings["default"]?.speak, "always")
        gateway.shutDown()
    }

    private var cacheStore: ChatCacheStore { ChatCacheStore(directory: cacheDir) }

    private func savedStore() throws -> InMemoryCredentialStore {
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default", "bruce"], activeProfileId: "default").save(to: store)
        return store
    }

    private func client(_ store: InMemoryCredentialStore) -> GatewayClient {
        GatewayClient(keychain: store, requireTLS: false, cacheStore: cacheStore)
    }

    private func connected(_ store: InMemoryCredentialStore) async -> GatewayClient {
        let gateway = client(store)
        await gateway.resumeSavedSession()
        _ = await waitUntil { gateway.timeline.entries.count >= self.host.history.count }
        return gateway
    }

    private func texts(_ gateway: GatewayClient, _ chat: String) -> [String] {
        gateway.timeline.entries(for: chat).map(\.text)
    }

    private func sent(_ text: String) -> [String: Any]? {
        host.received(type: "chat.send").last { ($0["data"] as? [String: Any])?["text"] as? String == text }
    }

    func testEachChatHasItsOwnMessagesUnreadAndReplies() async throws {
        let gateway = await connected(try savedStore())
        let hello = host.received(type: "hello").last?["data"] as? [String: Any]
        XCTAssertEqual(hello?["multi_chat"] as? Bool, true)
        XCTAssertTrue(gateway.hasMultipleChats)
        XCTAssertEqual(Set(gateway.liveChats(of: "default").map(\.key)), ["default", other])
        XCTAssertEqual(texts(gateway, "default"), ["Plan my weekend", "How about a hike?"])
        XCTAssertEqual(texts(gateway, other), ["The other chat speaking"])
        XCTAssertFalse(gateway.hasUnread("default"))
        XCTAssertTrue(gateway.hasUnread(other))
        XCTAssertTrue(gateway.agentHasUnread("default"))
        XCTAssertEqual(gateway.otherAgentsWithUnread, 0, "the open agent's other chat isn't another agent")

        gateway.setChatVisible(true)
        gateway.showChat(other)
        XCTAssertEqual(gateway.activeProfileId, other)
        XCTAssertEqual(gateway.activeAgentId, "default")
        XCTAssertEqual(gateway.activeProfile?.name, "Home")
        XCTAssertEqual(gateway.agentName(other), "Home")
        XCTAssertEqual(gateway.avatarPalettes[other], gateway.avatarPalettes["default"])
        XCTAssertFalse(gateway.agentHasUnread("default"))
        let read = await waitUntil { self.host.readMarkers[self.other] == 3 }
        XCTAssertTrue(read, "read is per chat")
        XCTAssertEqual(host.readMarkers["default"], 2)

        await gateway.sendMessage("In the other one")
        let answered = await waitUntil { self.texts(gateway, self.other).last == "default says: In the other one" }
        XCTAssertTrue(answered)
        XCTAssertEqual(texts(gateway, other).dropFirst().first, "In the other one")
        XCTAssertEqual(texts(gateway, "default").count, 2, "the main chat got nothing")
        XCTAssertEqual(sent("In the other one")?["profile_id"] as? String, "default")
        XCTAssertEqual(sent("In the other one")?["chat_id"] as? String, other)
        XCTAssertEqual(gateway.liveChats(of: "default").first?.key, other, "the one used last comes first")

        gateway.showChat("default")
        await gateway.sendMessage("In the main one")
        XCTAssertNil(sent("In the main one")?["chat_id"])

        let again = await gateway.comesBack()
        XCTAssertTrue(again)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(texts(gateway, other).count, 3, "a reconnect keeps the other chat")
    }

    func testANewChatIsMadeByItsFirstMessageAndStartsInItsProject() async throws {
        let gateway = await connected(try savedStore())
        let key = try XCTUnwrap(gateway.newChat(with: "default", projectId: "p1"))
        XCTAssertTrue(ChatKey(key).isExtra)
        XCTAssertEqual(gateway.activeProfileId, key)
        XCTAssertFalse(gateway.canLoadOlder(key))
        XCTAssertEqual(gateway.newChat(with: "default", projectId: "p1"), key, "an empty one is used again")
        await gateway.loadSettings(for: key)
        await gateway.loadOlderMessages(key)
        XCTAssertFalse(host.received.contains { $0["chat_id"] as? String == key }, "nothing is said before a message")

        await gateway.sendMessage("First")
        let answered = await waitUntil { self.texts(gateway, key).last == "default says: First" }
        XCTAssertTrue(answered)
        XCTAssertEqual(sent("First")?["chat_id"] as? String, key)
        XCTAssertEqual(host.chatProjects[key], "p1")
        await gateway.sendMessage("Second")
        XCTAssertNil((sent("Second")?["data"] as? [String: Any])?["project_id"])
        XCTAssertTrue(gateway.liveChats(of: "default").contains { $0.key == key })
        XCTAssertNotEqual(gateway.newChat(with: "default"), key)
    }

    func testWhatWasWrittenOfflineGoesToItsOwnChatAfterARelaunch() async throws {
        let store = try savedStore()
        let first = await connected(store)
        first.disconnect()
        let key = try XCTUnwrap(first.newChat(with: "default", projectId: "p2"))
        await first.sendMessage("Offline new one")
        await first.sendMessage("Offline other one", to: other)
        await first.sendMessage("Offline main one", to: "default")
        first.drafts[key] = "half typed"
        first.saveCacheNow()

        let relaunched = client(store)
        XCTAssertTrue(relaunched.hasMultipleChats, "known before connecting")
        XCTAssertEqual(texts(relaunched, key), ["Offline new one"])
        XCTAssertEqual(relaunched.drafts[key], "half typed")
        XCTAssertTrue(relaunched.liveChats(of: "default").contains { $0.key == key })

        await relaunched.resumeSavedSession()
        let arrived = await waitUntil {
            self.texts(relaunched, key).count == 2 && self.texts(relaunched, self.other).count == 3
                && self.texts(relaunched, "default").count == 4
        }
        XCTAssertTrue(arrived)
        XCTAssertEqual(sent("Offline new one")?["chat_id"] as? String, key)
        XCTAssertEqual(sent("Offline other one")?["chat_id"] as? String, other)
        XCTAssertNil(sent("Offline main one")?["chat_id"])
        XCTAssertEqual(host.chatProjects, [key: "p2"])
    }

    func testACallSaysWhichChatItIsIn() async throws {
        let gateway = await connected(try savedStore())
        gateway.showChat(other)
        gateway.callStarted(in: other)
        let said = await waitUntil {
            self.host.received(type: "call.state").contains {
                $0["chat_id"] as? String == self.other && ($0["data"] as? [String: Any])?["on"] as? Bool == true
            }
        }
        XCTAssertTrue(said, "or the chat's call sound never arrives")
        gateway.reportVoiceTiming(VoiceTimingData(silence_wait: 1, recognize: 1, audio_received: 1, playing: 1, total: 4),
                                  profileId: other)
        let timed = await waitUntil { self.host.received(type: "voice.timing").last?["chat_id"] as? String == self.other }
        XCTAssertTrue(timed)
        gateway.callEnded(in: other)

        // A new chat: the call is said once its first words have made it.
        let key = try XCTUnwrap(gateway.newChat(with: "default"))
        gateway.callStarted(in: key)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(host.received(type: "call.state").contains { $0["chat_id"] as? String == key })
        await gateway.sendMessage("Hello on the call", handsFree: true, to: key)
        let later = await waitUntil { self.host.received(type: "call.state").contains { $0["chat_id"] as? String == key } }
        XCTAssertTrue(later)
        gateway.callEnded(in: key)
    }

    func testTypingDraftsAndCardsStayInTheirChat() async throws {
        let gateway = await connected(try savedStore())
        host.push(type: "chat.typing", data: ["active": true], profile: other)
        host.push(type: "chat.draft", data: ["draft_id": "d1", "text": "Thinking"], profile: other)
        let drafted = await waitUntil { self.texts(gateway, self.other).last == "Thinking" }
        XCTAssertTrue(drafted)
        XCTAssertNotNil(gateway.agentActivity[other])
        XCTAssertNil(gateway.agentActivity["default"])
        XCTAssertTrue(gateway.isBusy(other))
        XCTAssertFalse(gateway.isBusy("default"))
        XCTAssertTrue(gateway.agentIsWorking("default"))
        XCTAssertFalse(gateway.agentIsWorking("bruce"))
        XCTAssertEqual(texts(gateway, "default").count, 2)

        host.ask(profile: other, card: ["kind": "question", "id": "q_1", "status": "pending", "question": "Which day?"],
                 role: "assistant", text: "Which day?")
        let asked = await waitUntil { gateway.openPrompt(for: self.other) != nil }
        XCTAssertTrue(asked)
        XCTAssertNil(gateway.openPrompt(for: "default"))
    }

    func testTheInstanceMovesAMessageAndAChatCanBeRemoved() async throws {
        let gateway = await connected(try savedStore())
        host.pushMessage(["seq": 2, "role": "assistant", "text": "How about a hike?"], profile: other)
        let moved = await waitUntil { self.texts(gateway, self.other).count == 2 }
        XCTAssertTrue(moved)
        XCTAssertEqual(texts(gateway, "default"), ["Plan my weekend"])

        gateway.showChat(other)
        host.push(type: "chat.updated", data: ["profile_id": "default", "chat_id": other, "removed": true],
                  profile: other)
        let gone = await waitUntil { gateway.activeProfileId == "default" }
        XCTAssertTrue(gone)
        XCTAssertEqual(texts(gateway, other), [])
        XCTAssertEqual(gateway.liveChats(of: "default").map(\.key), ["default"])
    }

    func testOpeningAPastChatShowsItAsALiveOne() async throws {
        host.otherAppSessions = ["s_old"]
        host.continuityAllowed = false
        let gateway = await connected(try savedStore())
        let key = try await gateway.openChat("s_old", in: "default")
        XCTAssertEqual(key, host.opensChat)
        XCTAssertEqual(gateway.activeProfileId, "default", "the answer can be slow: the screen is left where it is")
        XCTAssertEqual(gateway.currentChat[key], "s_old")
        XCTAssertEqual(host.continuityAllowed, true)
        gateway.showChat(key)
        XCTAssertEqual(gateway.activeProfileId, key)
        XCTAssertEqual(gateway.liveChatKey(onSession: "s_old", of: "default"), key, "where its documents' requests go")
        XCTAssertNil(gateway.liveChatKey(onSession: "s_other", of: "default"))
    }

    func testANewChatWithOnlyADraftIsStillShown() async throws {
        let gateway = await connected(try savedStore())
        let key = try XCTUnwrap(gateway.newChat(with: "default", projectId: "p1"))
        XCTAssertFalse(gateway.isDraftOnly(key))
        var changes = 0
        let watching = gateway.objectWillChange.sink { changes += 1 }
        defer { watching.cancel() }
        gateway.drafts[key] = "half typed"
        XCTAssertGreaterThan(changes, 0, "its card appears")
        XCTAssertTrue(gateway.isDraftOnly(key))
        XCTAssertEqual(gateway.draftOnlyChats(of: "default"), [key])
        XCTAssertEqual(gateway.draftOnlyChats(in: "p1"), [key])
        XCTAssertEqual(gateway.draftOnlyChats(in: "p2"), [])
        let card = HomeFeed.liveCard(key, of: AgentKey(instanceId: host.instanceId, profileId: "default"),
                                     agentName: "Home", on: gateway)
        XCTAssertEqual(card?.title, "Draft")
        XCTAssertEqual(card?.preview, "half typed")
        XCTAssertEqual(gateway.newestChat(of: "default"), key)
        XCTAssertNotEqual(gateway.newChat(with: "default"), key, "what's written there stays its own")

        await gateway.sendMessage("Now sent", to: key)
        let answered = await waitUntil { self.texts(gateway, key).count == 2 }
        XCTAssertTrue(answered)
        XCTAssertFalse(gateway.isDraftOnly(key))
    }

    func testNewChatLeavesOneThatOnlyTheScreenKnowsIsInUse() async throws {
        let gateway = await connected(try savedStore())
        let first = try XCTUnwrap(gateway.newChat(with: "default"))
        XCTAssertEqual(gateway.newChat(with: "default"), first)
        let second = try XCTUnwrap(gateway.newChat(with: "default", leaving: first))
        XCTAssertNotEqual(second, first, "a recording is on screen there")
        gateway.showChat("default")
        XCTAssertNotNil(gateway.newChat(with: "bruce", show: false))
        XCTAssertEqual(gateway.activeProfileId, "default")
    }

    func testAGroupStartedFromAnExtraChatSaysWhichChat() async throws {
        let gateway = await connected(try savedStore())
        gateway.showChat(other)
        _ = try await gateway.startGroup(from: other, with: ["bruce"])
        let asked = host.received(type: "group.start").last?["data"] as? [String: Any]
        XCTAssertEqual(asked?["from"] as? String, other)
    }

    func testAChatFollowsItsWordsOnlyToOneThePhoneDidNotKnow() async throws {
        let gateway = await connected(try savedStore())
        host.losesMessages = true  // so it's still waiting when the instance says where it saved it
        gateway.showChat(other)
        await gateway.sendMessage("Moved by the instance")
        let first = try XCTUnwrap(gateway.outbox.first { $0.text == "Moved by the instance" })
        host.pushMessage(["seq": 700, "role": "user", "text": first.text, "client_id": first.id, "rev": 700],
                         profile: "default")
        let arrived = await waitUntil { self.texts(gateway, "default").contains(first.text) }
        XCTAssertTrue(arrived)
        XCTAssertEqual(gateway.activeProfileId, other, "a chat it already has: the message goes alone")

        let fresh = "default.c-bbbbbbbbbbbbbbbb"
        await gateway.sendMessage("Saved in a new one")
        let second = try XCTUnwrap(gateway.outbox.first { $0.text == "Saved in a new one" })
        gateway.drafts[other] = "still typing"
        host.pushMessage(["seq": 701, "role": "user", "text": second.text, "client_id": second.id, "rev": 701],
                         profile: fresh)
        let followed = await waitUntil { gateway.activeProfileId == fresh }
        XCTAssertTrue(followed)
        XCTAssertEqual(gateway.drafts[fresh], "still typing")
        XCTAssertNil(gateway.drafts[other])
        XCTAssertTrue(gateway.takeFollow(from: other, to: fresh), "the screen keeps what's written there")
        XCTAssertFalse(gateway.takeFollow(from: other, to: fresh), "once")
    }

    func testAnotherAppsWordsGoWithTheirConversation() {
        var timeline = ChatTimeline()
        timeline.applyIncoming(seq: -5, profileId: "default", role: "user", text: "From Telegram", session: "s_1",
                               moves: false)
        timeline.applyIncoming(seq: -5, profileId: "bruce", role: "user", text: "Bruce's own", session: "s_2",
                               moves: false)
        XCTAssertEqual(timeline.entries(for: "default").map(\.text), ["From Telegram"])
        XCTAssertEqual(timeline.entries(for: "bruce").map(\.text), ["Bruce's own"], "two agents can share a number")
        timeline.applyIncoming(seq: -5, profileId: other, role: "user", text: "From Telegram", session: "s_1",
                               moves: false)
        XCTAssertEqual(timeline.entries(for: other).map(\.text), ["From Telegram"])
        XCTAssertEqual(timeline.entries(for: "default"), [])
        XCTAssertEqual(timeline.entries(for: "bruce").count, 1)
    }

    func testANewChatShowsOnlyWhatTheAgentsChatsShare() {
        let main = ChatSettingsData(yolo: true, approvals: "manual", title: "The main one")
        XCTAssertTrue(main.runsWithoutAsking)
        XCTAssertFalse(main.agentsOnly.runsWithoutAsking)
        XCTAssertNil(main.agentsOnly.title)
        XCTAssertEqual(main.agentsOnly.approvals, "manual")
    }

    func testAnOlderPluginIsAsBefore() async throws {
        host.multiChat = false
        host.history.remove(at: 2)
        let gateway = await connected(try savedStore())
        XCTAssertFalse(gateway.hasMultipleChats)
        XCTAssertNil(gateway.newChat(with: "default"))
        XCTAssertEqual(gateway.liveChats(of: "default"), [])
        gateway.showChat(other)
        XCTAssertEqual(gateway.activeProfileId, "default", "one chat per agent")
        await gateway.sendMessage("Hello", to: other)
        let answered = await waitUntil { self.texts(gateway, "default").last == "default says: Hello" }
        XCTAssertTrue(answered)
        XCTAssertTrue(host.received.allSatisfy { $0["chat_id"] == nil })
    }

    func testGoingBackToAnOlderPluginPutsEverythingInTheMainChat() async throws {
        let store = try savedStore()
        let first = await connected(store)
        first.showChat(other)
        first.disconnect()
        await first.sendMessage("Waiting for the other chat")
        first.saveCacheNow()

        host.multiChat = false
        host.history[2] = (3, "assistant", "The other chat speaking", "default")
        let relaunched = client(store)
        await relaunched.resumeSavedSession()
        XCTAssertFalse(relaunched.hasMultipleChats)
        XCTAssertEqual(relaunched.activeProfileId, "default")
        XCTAssertEqual(texts(relaunched, other), [])
        XCTAssertTrue(texts(relaunched, "default").contains("The other chat speaking"))
        let mine = try XCTUnwrap(relaunched.timeline.entries.first { $0.text == "Waiting for the other chat" })
        XCTAssertEqual(mine.profileId, "default")
        guard case .failed = mine.status else { return XCTFail("the user decides where it goes: \(mine.status)") }
        XCTAssertNil(sent("Waiting for the other chat"))

        await relaunched.sendAgain(mine.id)
        let answered = await waitUntil { self.texts(relaunched, "default").last == "default says: Waiting for the other chat" }
        XCTAssertTrue(answered)
        XCTAssertNil(sent("Waiting for the other chat")?["chat_id"])
    }
}
