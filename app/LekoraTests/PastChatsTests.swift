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
        XCTAssertTrue(all.chats.contains { $0.session_id == "cron" && $0.automated == true }, "Show Automated brings them in")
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

    func testContinueAsksOnceThenAllowsAndResumes() async throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.otherAppSessions = ["s_desk"]
        host.chatHistory = ["s_desk": [["seq": 40, "role": "user", "text": "From the desk", "rev": 400, "session": "s_desk",
                                        "from_app": "Desktop"]]]
        let gateway = try await connect(host)
        XCTAssertFalse(gateway.continuityAllowed)

        let first = try await gateway.continueChat("s_desk", in: "default")
        guard case .needsPermission = first else { return XCTFail("asks first, got \(first)") }
        XCTAssertNotEqual(gateway.currentChat["default"], "s_desk")
        XCTAssertTrue(host.received(type: "continuity.allow").isEmpty, "nothing written before the user says yes")

        let second = try await gateway.continueChat("s_desk", in: "default", allow: true)
        guard case .continued(let changed) = second else { return XCTFail("continued, got \(second)") }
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
        XCTAssertEqual(outcome, .continued(changed: nil))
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
