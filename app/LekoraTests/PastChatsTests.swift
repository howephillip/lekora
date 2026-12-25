import XCTest
@testable import Lekora

/// Past chats (docs/chats.md).
final class PastChatsTests: XCTestCase {
    func testMessagesKnowTheirConversation() {
        var timeline = ChatTimeline()
        timeline.applyIncoming(seq: 1, profileId: "a", role: "user", text: "old", session: "s_old")
        timeline.applyIncoming(seq: 2, profileId: "a", role: "assistant", text: "new", session: "s_now")
        XCTAssertEqual(timeline.entries.map(\.session), ["s_old", "s_now"])
        timeline.applyIncoming(seq: 1, profileId: "a", role: "user", text: "old", session: "s_older")
        XCTAssertEqual(timeline.entries.first?.session, "s_older", "a later answer from the instance wins")
    }

    @MainActor
    func testListReadAndContinue() async throws {
        let host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        host.chats = [["session_id": "s_now", "title": "Tickets", "messages": 3, "current": true, "started_at": 1_794_700_000.0],
                      ["session_id": "s_old", "preview": "Hey", "messages": 1, "current": false, "started_at": 1_794_600_000.0]]
        host.chatHistory = ["s_old": [["seq": 99, "role": "user", "text": "Hey", "rev": 1, "session": "s_old"]]]
        try await host.start()
        defer { host.stop() }
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()

        await gateway.loadChats(for: "default")
        XCTAssertEqual(gateway.currentChat["default"], "s_now")
        XCTAssertEqual(gateway.pastChats["default"]?.map(\.name), ["Tickets", "Hey"], "untitled chats show their first words")
        let old = try await gateway.chatHistory("s_old", in: "default")
        XCTAssertEqual(old.first?.text, "Hey")
        try await gateway.resumeChat("s_old", in: "default")
        XCTAssertEqual(gateway.currentChat["default"], "s_old", "the continued chat is the chat again")
        XCTAssertTrue(gateway.timeline.entries(for: "default").contains { $0.text == "Hey" }, "its messages come into the chat")
    }
}

/// Chats everywhere (docs/continuity.md, protocol.md §30).
@MainActor
final class ContinuityTests: XCTestCase {
    private let now = 1_800_000_000.0

    private func chat(_ id: String, title: String? = nil, preview: String? = nil, source: String = "lekora",
                      label: String = "Lekora", automated: Bool = false, at: Double, current: Bool = false,
                      instance: String? = nil, profile: String? = "default") -> [String: Any] {
        var chat: [String: Any] = ["session_id": id, "source": source, "source_label": label, "automated": automated,
                                   "started_at": at - 600, "last_at": at, "messages": 4, "current": current, "active": false]
        if let title { chat["title"] = title }
        if let preview { chat["preview"] = preview }
        if let instance { chat["instance_id"] = instance }
        if let profile { chat["profile_id"] = profile }
        return chat
    }

    private func connect(_ host: FakeHost, cache: ChatCacheStore? = nil) async throws -> GatewayClient {
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"],
                         ["profile_id": "bruce", "name": "Bruce", "avatar": "sparkles"]]
        try await host.start()
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default", "bruce"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false, cacheStore: cache)
        await gateway.resumeSavedSession()
        return gateway
    }

    func testOverviewShowsEachAgentsLatestChatsAndIsCached() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.overview = [
            ["profile_id": "default",
             "latest": chat("s_desk", title: "Tickets refactor", preview: "Shall I open the PR?", source: "desktop",
                            label: "Desktop", at: now),
             "recent": [chat("s_now", title: "Golf", at: now - 60, current: true),
                        chat("s_tui", title: "Disk space", source: "tui", label: "Terminal", at: now - 3_600)]],
            ["profile_id": "bruce", "recent": []],
        ]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let gateway = try await connect(host, cache: ChatCacheStore(directory: dir))

        await gateway.loadOverview()
        let latest = try XCTUnwrap(gateway.chatsOverview["default"]?.latest)
        XCTAssertEqual(latest.source_label, "Desktop")
        XCTAssertTrue(latest.isFromOtherApp)
        XCTAssertEqual(latest.instance_id, host.instanceId, "every summary knows its instance")
        XCTAssertNil(gateway.chatsOverview["bruce"]?.latest)

        // Home: the latest chat with its last words, then the recent ones; the Lekora chat
        // the agent's own row already shows isn't repeated.
        let lines = LKHomeChats.lines(latest: latest, recent: gateway.chatsOverview["default"]?.recent ?? [])
        XCTAssertEqual(lines.map(\.title), ["Tickets refactor", "Disk space"])
        XCTAssertEqual(lines.map(\.source), ["Desktop", "Terminal"])
        XCTAssertEqual(lines.first?.preview, "Shall I open the PR?")
        XCTAssertNil(lines.last?.preview, "recent chats are one line")

        // Home draws straight away next launch, offline.
        gateway.saveCacheNow()
        let store = InMemoryCredentialStore()
        let offline = GatewayClient(keychain: store, requireTLS: false, cacheStore: ChatCacheStore(directory: dir),
                                    start: .saved(SavedHost(instanceId: host.instanceId, instanceName: host.instanceName,
                                                            deviceId: "dev_1", deviceToken: "t", endpoints: [],
                                                            enabledProfileIds: ["default"], activeProfileId: "default")))
        XCTAssertEqual(offline.chatsOverview["default"]?.latest?.session_id, "s_desk")
    }

    /// Home's feed (docs/home-feed.md): every chat Hermes lists, as cards; the one Continue opens marked current.
    func testHomeFeedCardsMarkTheChatContinueOpens() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.overview = [
            ["profile_id": "default",
             "latest": chat("s_desk", title: "Tickets refactor", preview: "Shall I open the PR?", source: "desktop",
                            label: "Desktop", at: now),
             "recent": [chat("s_now", title: "Golf", at: now - 60, current: true),
                        chat("s_tui", title: "Disk space", source: "tui", label: "Terminal", at: now - 3_600)]],
            ["profile_id": "bruce", "recent": []],
        ]
        let gateway = try await connect(host)
        await gateway.loadOverview()
        let profile = try XCTUnwrap(gateway.profiles.first { $0.profile_id == "default" })
        let items = HomeFeed.items(for: AgentKey(instanceId: host.instanceId, profileId: "default"), client: gateway,
                                   profile: profile, agentName: "Default")
        XCTAssertEqual(items.map(\.card.title), ["Tickets refactor", "Golf", "Disk space"])
        XCTAssertEqual(items.map(\.card.current), [false, true, false], "only the chat Continue opens")
        XCTAssertEqual(items.first?.card.app, "Desktop")
        XCTAssertEqual(items.first?.card.preview, "Shall I open the PR?")
        XCTAssertEqual(items.map { $0.chat?.session_id }, ["s_desk", "s_now", "s_tui"])
        let bruce = try XCTUnwrap(gateway.profiles.first { $0.profile_id == "bruce" })
        XCTAssertTrue(HomeFeed.items(for: AgentKey(instanceId: host.instanceId, profileId: "bruce"), client: gateway,
                                     profile: bruce, agentName: "Bruce").isEmpty, "nothing yet: no card")
    }

    func testSearchCoversEveryInstanceNewestFirst() async throws {
        let pi = try FakeHost(instanceId: "inst_pi", instanceName: "Pi")
        let mac = try FakeHost(instanceId: "inst_mac", instanceName: "omacron")
        defer { pi.stop(); mac.stop() }
        pi.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        mac.profiles = pi.profiles
        pi.everyChat = [chat("p1", title: "Ramen in Cedar Park", at: now - 100),
                        chat("p2", title: "Golf", at: now)]
        mac.everyChat = [chat("m1", title: "ramen budget", source: "desktop", label: "Desktop", at: now - 50,
                              profile: "coder")]
        try await pi.start()
        try await mac.start()
        let store = InMemoryCredentialStore()
        for host in [pi, mac] {
            try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                          deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                          enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        }
        let hosts = HostsModel(keychain: store) { start in GatewayClient(keychain: store, requireTLS: false, start: start) }
        await hosts.resumeAll()

        let found = await hosts.searchChats("ramen")
        XCTAssertEqual(found.map(\.session_id), ["m1", "p1"], "merged across instances, newest first")
        XCTAssertEqual(found.map(\.instance_id), ["inst_mac", "inst_pi"])
        XCTAssertEqual(found.first?.profile_id, "coder")
        XCTAssertEqual(found.first?.match, "ramen budget")
        let untitled = ChatSessionInfo(session_id: "s", preview: "Fernwood Coffee is close", match: "Fernwood Coffee is close")
        XCTAssertEqual(untitled.nameInResults, "Untitled chat", "the matching words aren't shown twice")
        XCTAssertEqual(ChatSessionInfo(session_id: "s", preview: "Fernwood Coffee").nameInResults, "Fernwood Coffee")
        XCTAssertNil(pi.received(type: "chats.search").first?["profile_id"] as? String, "asked of every agent at once")
    }

    func testAllChatsPagesHidesAutomatedAndSections() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.chats = [chat("s1", title: "One", at: now), chat("s2", title: "Two", source: "desktop", label: "Desktop", at: now - 10),
                      chat("cron", title: "Nightly backup", source: "cron", label: "Cron", automated: true, at: now - 15),
                      chat("s3", title: "Three", at: now - 20), chat("s4", title: "Four", at: now - 30)]
        let gateway = try await connect(host)

        var pager = ChatPager()
        pager.reset(with: try await gateway.listChats(in: "default", limit: 2))
        XCTAssertEqual(pager.chats.map(\.session_id), ["s1", "s2"])
        XCTAssertTrue(pager.more)
        XCTAssertEqual(pager.nextBefore, now - 10)
        while let before = pager.nextBefore {
            pager.append(try await gateway.listChats(in: "default", before: before, limit: 2))
        }
        XCTAssertEqual(pager.chats.map(\.session_id), ["s1", "s2", "s3", "s4"], "every page, automated runs hidden")
        XCTAssertFalse(pager.more)
        let asked = host.received(type: "chats.list").last?["data"] as? [String: Any]
        XCTAssertEqual(asked?["include_automated"] as? Bool, false)
        XCTAssertEqual(asked?["limit"] as? Int, 2)

        let all = try await gateway.listChats(in: "default", includeAutomated: true)
        XCTAssertTrue(all.chats.contains { $0.session_id == "cron" && $0.automated == true }, "include_automated still works (the app no longer asks for it)")
        let searched = try await gateway.listChats(in: "default", query: "thr")
        XCTAssertEqual(searched.chats.map(\.session_id), ["s3"])
        XCTAssertEqual(searched.chats.first?.match, "Three")

        // Today / Yesterday / This Week / Earlier.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        let today = calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 15))!
        func at(daysAgo: Int) -> ChatSessionInfo {
            ChatSessionInfo(session_id: "d\(daysAgo)", last_at: today.addingTimeInterval(Double(-daysAgo) * 86_400).timeIntervalSince1970)
        }
        let sections = LKChatSections.group([at(daysAgo: 0), at(daysAgo: 1), at(daysAgo: 3), at(daysAgo: 30), at(daysAgo: 0)],
                                            now: today, calendar: calendar)
        XCTAssertEqual(sections.map(\.title), ["Today", "Yesterday", "This Week", "Earlier"])
        XCTAssertEqual(sections.first?.chats.count, 2)
    }

    func testReadingAChatFromAnotherApp() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.chatHistory = ["s_desk": [["seq": 1, "role": "user", "text": "Fix the tickets", "from_app": "Desktop"],
                                       ["seq": 2, "role": "assistant", "text": "On it.", "from_app": "Desktop"]]]
        let gateway = try await connect(host)
        let messages = try await gateway.chatHistory("s_desk", in: "default")
        XCTAssertEqual(messages.map(\.from_app), ["Desktop", "Desktop"])
        XCTAssertEqual(messages.map(\.text), ["Fix the tickets", "On it."])
        XCTAssertEqual(ChatReaderView.refreshInterval, 4_000_000_000, "kept up to date every ~4 s while open")
    }

    func testContinueGoesStraightInAndAllowsTheFirstTime() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.otherAppSessions = ["s_desk"]
        host.chatHistory = ["s_desk": [["seq": 40, "role": "user", "text": "From the desk", "rev": 400, "session": "s_desk",
                                        "from_app": "Desktop"]]]
        let gateway = try await connect(host)
        XCTAssertFalse(gateway.continuityAllowed)

        let changed = try await gateway.continueChat("s_desk", in: "default")
        XCTAssertTrue(changed?.contains("Backup") == true, "says what changed")
        XCTAssertTrue(gateway.continuityAllowed)
        XCTAssertEqual(host.received(type: "continuity.allow").count, 1)
        XCTAssertEqual(gateway.currentChat["default"], "s_desk", "the Lekora chat is on it now")
        let entry = gateway.timeline.entries(for: "default").first { $0.text == "From the desk" }
        XCTAssertEqual(entry?.fromApp, "Desktop", "its turns come in tagged with the app")
    }

    func testContinueDoesntAskWhenAlreadyAllowed() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.otherAppSessions = ["s_desk"]
        host.continuityAllowed = true
        let gateway = try await connect(host)
        XCTAssertTrue(gateway.continuityAllowed, "hello.ack says so")
        let outcome = try await gateway.continueChat("s_desk", in: "default")
        XCTAssertNil(outcome)
        XCTAssertTrue(host.received(type: "continuity.allow").isEmpty)
    }

    func testHermesRefusalComesBackInItsWords() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.refusedSessions = ["s_tg": "Session belongs to another user."]
        let gateway = try await connect(host)
        do {
            _ = try await gateway.continueChat("s_tg", in: "default")
            XCTFail("refused")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "RESUME_REFUSED")
            XCTAssertEqual(error.reason, "Session belongs to another user.")
        }
    }

    func testTurnsFromAnotherAppAreCaptioned() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        let gateway = try await connect(host)
        host.pushMessage(["seq": 70, "role": "user", "text": "Typed at the desk", "rev": 700, "from_app": "Desktop"], profile: "default")
        let arrived = await waitUntil { gateway.timeline.entries(for: "default").contains { $0.seq == 70 } }
        XCTAssertTrue(arrived)
        XCTAssertEqual(gateway.timeline.entries(for: "default").first { $0.seq == 70 }?.fromApp, "Desktop")
        XCTAssertEqual(LKFromAppCaption.text("Desktop"), "on Desktop")
        XCTAssertEqual(LKFromAppCaption.text("Another app"), "in another app")
    }

    func testSearchWordsArePickedOut() {
        let text = LKChatText.highlighted("Best ramen in Cedar Park: Ramen512", query: "ramen")
        let picked = text.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
            .map { String(text[$0.range].characters) }
        XCTAssertEqual(picked, ["ramen", "Ramen"])
        XCTAssertEqual(String(LKChatText.highlighted("nothing here", query: "ramen").characters), "nothing here")
    }

    func testOlderPluginsStillWork() throws {
        // §19 summaries (no source, no instance) still read: a Lekora chat, no tag guessed.
        let json = #"{"current":"s1","chats":[{"session_id":"s1","messages":2,"current":true,"started_at":1.0}]}"#
        let page = try JSONDecoder().decode(ChatSessionsData.self, from: Data(json.utf8))
        XCTAssertNil(page.more)
        XCTAssertFalse(page.chats[0].isFromOtherApp)
        XCTAssertNil(page.chats[0].sourceTag)
        var pager = ChatPager()
        pager.reset(with: page)
        XCTAssertNil(pager.nextBefore, "no paging without `more`")
    }
}

final class NewChatFollowsTests: XCTestCase {
    @MainActor
    func testANewChatNoticeMovesTheChatOn() async throws {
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
        host.pushMessage(["seq": 50, "role": "system", "text": "New session started.", "rev": 500, "session": "s_fresh"], profile: "default")
        let moved = await waitUntil { gateway.currentChat["default"] == "s_fresh" }
        XCTAssertTrue(moved, "Hermes' own notice of a new chat (a system message) moves the chat to it")
    }
}


/// Deleting a chat and sorting All Chats (owner, 2026-12-23; docs/continuity.md, protocol.md §30).
@MainActor
final class ChatDeleteTests: XCTestCase {
    private let now = 1_800_000_000.0

    private func chat(_ id: String, title: String, at: Double, messages: Int = 4, cost: Double? = nil,
                      current: Bool = false) -> [String: Any] {
        var chat: [String: Any] = ["session_id": id, "title": title, "source": "desktop", "source_label": "Desktop",
                                   "automated": false, "started_at": at - 600, "last_at": at, "messages": messages,
                                   "current": current, "active": false, "profile_id": "default"]
        if let cost { chat["cost"] = cost }
        return chat
    }

    private func connect(_ host: FakeHost) async throws -> GatewayClient {
        host.profiles = [["profile_id": "default", "name": "Ted", "avatar": "sparkles"]]
        try await host.start()
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        return gateway
    }

    func testDeleteRemovesTheChatFromHomeAllChatsAndTheChat() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        let desk = chat("s_desk", title: "Tickets refactor", at: now)
        let golf = chat("s_golf", title: "Golf", at: now - 60)
        host.chats = [desk, golf]
        host.overview = [["profile_id": "default", "latest": desk, "recent": [golf]]]
        let gateway = try await connect(host)
        await gateway.loadOverview()
        XCTAssertEqual(gateway.chatsOverview["default"]?.latest?.session_id, "s_desk")

        var pager = ChatPager()
        pager.reset(with: try await gateway.listChats(in: "default"))
        try await gateway.deleteChat("s_desk", in: "default")

        let asked = host.received(type: "chat.delete").last
        XCTAssertEqual((asked?["data"] as? [String: Any])?["session_id"] as? String, "s_desk")
        XCTAssertEqual(asked?["profile_id"] as? String, "default", "rule 6: which agent's chat")
        XCTAssertEqual(gateway.chatsOverview["default"]?.latest?.session_id, "s_golf", "gone from Home right away")
        let gone = try XCTUnwrap(pager.chats.first { $0.session_id == "s_desk" })
        XCTAssertTrue(gateway.isDeleted(gone))
        pager.remove { gateway.isDeleted($0) }
        XCTAssertEqual(pager.chats.map(\.session_id), ["s_golf"], "gone from All Chats right away")
    }

    func testDeletedOnAnotherPhoneDropsItHereToo() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        let desk = chat("s_desk", title: "Tickets refactor", at: now)
        host.overview = [["profile_id": "default", "latest": desk, "recent": []]]
        host.currentChat = "s_desk"
        host.chatHistory = ["s_desk": [["seq": 5, "role": "user", "text": "said there", "rev": 50, "session": "s_desk"]]]
        let gateway = try await connect(host)
        await gateway.loadOverview()
        await gateway.loadChats(for: "default")
        XCTAssertTrue(gateway.timeline.entries(for: "default").contains { $0.text == "said there" })

        host.overview = [["profile_id": "default", "recent": []]]
        host.sendChatDeleted("s_desk", profile: "default")
        let dropped = await waitUntil { gateway.chatsOverview["default"]?.latest == nil }
        XCTAssertTrue(dropped)
        XCTAssertTrue(gateway.deletedChats.contains(GatewayClient.deletedKey(profileId: "default", sessionId: "s_desk")))
        XCTAssertFalse(gateway.timeline.entries(for: "default").contains { $0.text == "said there" }, "its messages leave the chat")
        XCTAssertNil(gateway.currentChat["default"])
    }

    func testAChatStillReplyingIsRefusedWithThePlainReason() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.chats = [chat("s_busy", title: "Busy", at: now)]
        host.activeSessions = ["s_busy": "Ted is still replying in this chat. Try again when it's done."]
        let gateway = try await connect(host)
        do {
            try await gateway.deleteChat("s_busy", in: "default")
            XCTFail("should be refused")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "CHAT_ACTIVE")
            XCTAssertEqual(error.reason, "Ted is still replying in this chat. Try again when it's done.")
        }
        XCTAssertTrue(gateway.deletedChats.isEmpty, "nothing removed")
    }

    func testDeletingTheChatLekoraIsOnMovesToTheFreshOne() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.currentChat = "s_now"
        host.chats = [chat("s_now", title: "Now", at: now, current: true)]
        let gateway = try await connect(host)
        await gateway.loadChats(for: "default")
        XCTAssertEqual(gateway.currentChat["default"], "s_now")
        try await gateway.deleteChat("s_now", in: "default")
        XCTAssertEqual(gateway.currentChat["default"], "s_fresh", "the plugin started a fresh chat first")
    }

    func testTheConfirmationSaysWhatHappens() {
        XCTAssertEqual(ChatDeleting.title, "Delete this chat?")
        XCTAssertEqual(ChatDeleting.message,
                       "It's removed from Hermes everywhere, including the desktop app. A copy is kept on your Hermes instance.")
    }

    // MARK: - Sorting

    func testSortSendsTheRightOrderAndPagesWithOffset() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.chats = [chat("a", title: "A", at: now, messages: 2, cost: 0.05),
                      chat("b", title: "B", at: now - 10, messages: 40, cost: 1.5),
                      chat("c", title: "C", at: now - 20, messages: 12, cost: 0.42)]
        let gateway = try await connect(host)

        var pager = ChatPager()
        pager.reset(with: try await gateway.listChats(in: "default", limit: 2, sort: .messages, offset: 0))
        var asked = host.received(type: "chats.list").last?["data"] as? [String: Any]
        XCTAssertEqual(asked?["sort"] as? String, "messages")
        XCTAssertEqual(asked?["offset"] as? Int, 0)
        XCTAssertEqual(pager.chats.map(\.session_id), ["b", "c"])
        XCTAssertEqual(pager.nextOffset, 2)
        pager.append(try await gateway.listChats(in: "default", limit: 2, sort: .messages, offset: pager.nextOffset))
        XCTAssertEqual(pager.chats.map(\.session_id), ["b", "c", "a"])
        XCTAssertNil(pager.nextOffset)

        let byCost = try await gateway.listChats(in: "default", sort: .cost, offset: 0)
        asked = host.received(type: "chats.list").last?["data"] as? [String: Any]
        XCTAssertEqual(asked?["sort"] as? String, "cost")
        XCTAssertEqual(byCost.chats.map(\.session_id), ["b", "c", "a"])
        XCTAssertEqual(byCost.chats.map(\.costLabel), ["$1.50", "$0.42", "$0.05"])

        _ = try await gateway.listChats(in: "default")
        asked = host.received(type: "chats.list").last?["data"] as? [String: Any]
        XCTAssertNil(asked?["sort"], "newest: the default, left out for older plugins")
        XCTAssertNil(asked?["offset"])
        XCTAssertEqual(asked?["include_automated"] as? Bool, false, "automated runs stay hidden")
    }

    /// The second page of Newest asks for the newest 200 in one go: plugins from before 2026-12-24 could
    /// leave out a chat between two pages.
    func testSecondPageOfNewestBringsBackAChatLeftOut() throws {
        func chats(_ range: Range<Int>, without left: Int? = nil) -> [ChatSessionInfo] {
            range.filter { $0 != left }.map { ChatSessionInfo(session_id: "s\($0)", last_at: now - Double($0)) }
        }
        var pager = ChatPager()
        pager.take(ChatSessionsData(current: nil, chats: chats(0..<51, without: 20), more: true), for: ChatPager.first)
        XCTAssertEqual(pager.next(.recent, searching: true), .init(before: now - 50), "a search has no such gap")
        XCTAssertEqual(pager.next(.messages, searching: false), .init(offset: 50))
        let second = try XCTUnwrap(pager.next(.recent, searching: false))
        XCTAssertEqual(second, .init(limit: 200, afresh: true))
        pager.take(ChatSessionsData(current: nil, chats: chats(0..<200), more: true), for: second)
        XCTAssertEqual(pager.chats.map(\.session_id), (0..<200).map { "s\($0)" }, "in its place")
        let third = try XCTUnwrap(pager.next(.recent, searching: false))
        XCTAssertEqual(third, .init(before: now - 199, limit: 200), "then on from there")
        pager.take(ChatSessionsData(current: nil, chats: chats(200..<230), more: false), for: third)
        XCTAssertEqual(pager.chats.count, 230)
        XCTAssertNil(pager.next(.recent, searching: false))
    }

    func testPagerOffsetFollowsDeletions() {
        var pager = ChatPager()
        pager.reset(with: ChatSessionsData(current: nil, chats: [ChatSessionInfo(session_id: "a"), ChatSessionInfo(session_id: "b")],
                                           more: true))
        XCTAssertEqual(pager.nextOffset, 2)
        pager.remove { $0.session_id == "a" }
        XCTAssertEqual(pager.nextOffset, 1, "the host's list is one shorter too")
    }

    func testCostLabels() {
        XCTAssertEqual(ChatSessionInfo(session_id: "x", cost: 0.004).costLabel, "<$0.01")
        XCTAssertEqual(ChatSessionInfo(session_id: "x", cost: 0).costLabel, "$0.00")
        XCTAssertNil(ChatSessionInfo(session_id: "x").costLabel)
        XCTAssertEqual(ChatSort.allCases.map(\.title), ["Newest", "Most Messages", "Highest Cost"])
    }

    /// All Chats' cards show what they're sorted by, and nothing extra otherwise.
    func testCardsShowWhatTheyAreSortedBy() {
        let chat = ChatSessionInfo(session_id: "x", messages: 42, cost: 0.42)
        XCTAssertNil(ChatCard.measure(chat, sortedBy: .recent))
        XCTAssertEqual(ChatCard.measure(chat, sortedBy: .messages)?.text, "42")
        XCTAssertEqual(ChatCard.measure(chat, sortedBy: .messages)?.spoken, "42 messages")
        XCTAssertEqual(ChatCard.measure(ChatSessionInfo(session_id: "x", messages: 1), sortedBy: .messages)?.spoken, "1 message")
        XCTAssertEqual(ChatCard.measure(chat, sortedBy: .cost)?.text, "$0.42")
        XCTAssertNil(ChatCard.measure(ChatSessionInfo(session_id: "x", messages: 3), sortedBy: .cost), "Hermes has no figure")
    }

    func testNoShowAutomatedLeft() throws {
        // The owner dropped Show Automated (2026-12-23): nothing in All Chats offers it any more.
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Lekora/Views/Chat/PastChatsView.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("Show Automated"))
        XCTAssertTrue(source.contains("ChatSort.allCases"))
    }
}


/// Renaming a chat (owner, 2026-12-24; docs/continuity.md, protocol.md §30).
@MainActor
final class ChatRenameTests: XCTestCase {
    private let now = 1_800_000_000.0

    private func chat(_ id: String, title: String?, at: Double, current: Bool = false) -> [String: Any] {
        var chat: [String: Any] = ["session_id": id, "source": "desktop", "source_label": "Desktop",
                                   "automated": false, "started_at": at - 600, "last_at": at, "messages": 4,
                                   "current": current, "active": false, "profile_id": "default",
                                   "preview": "the last words"]
        if let title { chat["title"] = title }
        return chat
    }

    private func connect(_ host: FakeHost) async throws -> GatewayClient {
        host.profiles = [["profile_id": "default", "name": "Ted", "avatar": "sparkles"]]
        try await host.start()
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        return gateway
    }

    func testRenameShowsTheNewNameInHomeAllChatsAndTheReader() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        let desk = chat("s_desk", title: "Tickets refactor", at: now)
        let golf = chat("s_golf", title: "Golf", at: now - 60)
        host.chats = [desk, golf]
        host.overview = [["profile_id": "default", "latest": desk, "recent": [golf]]]
        let gateway = try await connect(host)
        await gateway.loadOverview()
        var pager = ChatPager()
        pager.reset(with: try await gateway.listChats(in: "default"))
        let listed = try XCTUnwrap(pager.chats.first { $0.session_id == "s_golf" })

        let stored = try await gateway.renameChat("s_golf", to: "  Golf   trip ", in: "default")
        XCTAssertEqual(stored, "Golf trip", "the name as Hermes keeps it")

        let asked = try XCTUnwrap(host.received(type: "chat.rename").last)
        XCTAssertEqual(asked["data"] as? [String: String], ["session_id": "s_golf", "title": "  Golf   trip "])
        XCTAssertEqual(asked["profile_id"] as? String, "default", "rule 6: which agent's chat")
        XCTAssertEqual(gateway.chatsOverview["default"]?.recent.first?.title, "Golf trip", "Home's list, in place")
        XCTAssertEqual(gateway.chatsOverview["default"]?.latest?.title, "Tickets refactor", "others untouched")
        XCTAssertEqual(gateway.renamedTitles[GatewayClient.deletedKey(profileId: "default", sessionId: "s_golf")], "Golf trip")
        // A list a view keeps itself (All Chats' pages, search results) shows it through the client.
        XCTAssertEqual(listed.name, "Golf")
        XCTAssertEqual(gateway.displayTitle(for: listed), "Golf trip")
        XCTAssertEqual(gateway.retitled(listed).name, "Golf trip")
        XCTAssertEqual(gateway.displayTitle(sessionId: "s_golf", profileId: "default", fallback: "x"), "Golf trip")
        XCTAssertEqual(gateway.displayTitle(sessionId: "s_desk", profileId: "default", fallback: "Tickets refactor"),
                       "Tickets refactor")
        XCTAssertEqual(ChatRenaming.startingName(listed, in: gateway), "Golf trip", "the field starts with the new name")
    }

    func testALaterRenameOnTheDesktopShows() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.chats = [chat("s_golf", title: "Golf", at: now), chat("s_desk", title: "Tickets", at: now - 60)]
        let gateway = try await connect(host)
        let old = try await gateway.listChats(in: "default").chats[0]
        try await gateway.renameChat("s_golf", to: "Golf trip", in: "default")
        XCTAssertEqual(gateway.displayTitle(for: old), "Golf trip")

        host.chats = [chat("s_golf", title: "Lakeside", at: now), chat("s_desk", title: "Tickets", at: now - 60)]
        let fresh = try await gateway.listChats(in: "default").chats[0]
        XCTAssertEqual(gateway.displayTitle(for: fresh), "Lakeside", "renamed on the desktop since")
        XCTAssertEqual(gateway.displayTitle(for: old), "Lakeside", "a list from before the first rename shows the newest name too")

        // Asked for before the rename, answered with the old name: the new one stays.
        async let slow = gateway.listChats(in: "default")
        host.sendChatRenamed("s_golf", title: "Lakeside, 7:40", profile: "default")
        let told = await waitUntil { gateway.displayTitle(for: old) == "Lakeside, 7:40" }
        XCTAssertTrue(told)
        _ = try await slow
        XCTAssertEqual(gateway.displayTitle(for: old), "Lakeside, 7:40")
    }

    func testRenamedOnAnotherPhoneShowsHereToo() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        let ramen = chat("s_now", title: "Ramen plans", at: now, current: true)
        host.currentChat = "s_now"
        host.chats = [ramen]
        host.overview = [["profile_id": "default", "latest": ramen, "recent": []]]
        let gateway = try await connect(host)
        await gateway.loadOverview()
        await gateway.loadChats(for: "default")
        await gateway.loadSettings(for: "default")
        XCTAssertEqual(gateway.chatSettings["default"]?.title, "Ramen plans")

        host.sendChatRenamed("s_now", title: "Ramen in Osaka", profile: "default")
        let shown = await waitUntil { gateway.chatsOverview["default"]?.latest?.title == "Ramen in Osaka" }
        XCTAssertTrue(shown)
        XCTAssertEqual(gateway.pastChats["default"]?.first?.title, "Ramen in Osaka", "the Lekora chat's own list")
        XCTAssertEqual(gateway.chatSettings["default"]?.title, "Ramen in Osaka", "the chat it's on: its own name too")
    }

    func testRefusalsComeBackInPlainWords() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.chats = [chat("s_desk", title: "Tickets", at: now)]
        host.refusedTitles = ["Golf": "Another chat is already called “Golf”. Pick a different name."]
        let gateway = try await connect(host)
        for (name, words) in [("Golf", "Another chat is already called “Golf”. Pick a different name."),
                              ("   ", "Give the chat a name.")] {
            do {
                try await gateway.renameChat("s_desk", to: name, in: "default")
                XCTFail("should be refused")
            } catch let error as HostError {
                XCTAssertEqual(error.code, "INVALID_TITLE")
                XCTAssertEqual(error.reason, words)
            }
        }
        do {
            try await gateway.renameChat("nope", to: "Hi", in: "default")
            XCTFail("should be refused")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "UNKNOWN_CHAT")
        }
        XCTAssertTrue(gateway.renamedTitles.isEmpty, "nothing renamed")
    }

    func testAnUntitledChatStartsWithAnEmptyName() {
        let untitled = ChatSessionInfo(profile_id: "default", session_id: "s_tg", preview: "remind me about the dentist")
        XCTAssertEqual(untitled.name, "remind me about the dentist")
        XCTAssertEqual(ChatRenaming.startingName(untitled, in: nil), "", "its last words aren't a name")
        let titled = ChatSessionInfo(profile_id: "default", session_id: "s_desk", title: "Golf weekend")
        XCTAssertEqual(ChatRenaming.startingName(titled, in: nil), "Golf weekend")
        XCTAssertEqual(ChatRenaming.title, "Rename Chat")
    }

    func testAllChatsOffersRenameOnASwipeRightAndInTheReadersMenu() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Lekora/Views/Chat/PastChatsView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains(".swipeActions(edge: .leading"))
        XCTAssertTrue(source.contains("{ pendingRename = chat }\n                .tint(LK.Palette.accent)"))
        XCTAssertEqual(source.components(separatedBy: "Button(\"Rename\", systemImage: \"pencil\")").count - 1, 3,
                       "the swipe, press and hold, and the reader's ••• menu")
        XCTAssertEqual(source.components(separatedBy: "{ pendingDelete = chat }").count - 1, 3, "Delete too, and it always asks")
    }
}
