import XCTest
@testable import Lekora

/// Group chats (docs/group-chats.md).
@MainActor
final class GroupChatTests: XCTestCase {
    private var host: FakeHost!

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [
            ["profile_id": "default", "name": "Home", "avatar": "sparkles"],
            ["profile_id": "coder", "name": "Coder", "avatar": "sparkles"],
            ["profile_id": "writer", "name": "Writer", "avatar": "sparkles"],
        ]
        host.history = [(1, "assistant", "Hi", "default")]
        host.groups = [["group_id": "g1", "name": "Launch", "members": ["coder", "writer"], "created_at": "2026-11-19T10:00:00Z"]]
        try await host.start()
    }

    override func tearDown() async throws {
        host.stop()
        host = nil
    }

    private func connected() async throws -> GatewayClient {
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default", "coder", "writer"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        _ = await waitUntil { !gateway.groups.isEmpty }
        return gateway
    }

    func testGroupsArriveAfterConnecting() async throws {
        let gateway = try await connected()
        XCTAssertEqual(gateway.groups.map(\.name), ["Launch"])
        XCTAssertEqual(gateway.groups.first?.key, "group:g1")
    }

    func testCreateRenameAndDelete() async throws {
        let gateway = try await connected()
        let made = try await gateway.createGroup(name: "Research", members: ["default", "writer"])
        XCTAssertEqual(gateway.groups.map(\.name), ["Launch", "Research"])
        try await gateway.updateGroup(made.group_id, name: "Deep Research")
        XCTAssertEqual(gateway.group(for: made.key)?.name, "Deep Research")
        try await gateway.deleteGroup(made.group_id)
        XCTAssertNil(gateway.group(for: made.key))
    }

    func testAGroupNeedsTwoAgents() async throws {
        let gateway = try await connected()
        do {
            try await gateway.createGroup(name: "Solo", members: ["coder"])
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("two agents"))
        }
    }

    func testChangesFromAnotherPhoneShowHere() async throws {
        let gateway = try await connected()
        host.groups.append(["group_id": "g2", "name": "Ops", "members": ["default", "coder"]])
        host.announceGroups()
        let arrived = await waitUntil { gateway.groups.count == 2 }
        XCTAssertTrue(arrived)
    }

    func testMessagesInAGroupSayWhoSpokeAndWhoIsTyping() async throws {
        let gateway = try await connected()
        gateway.switchToProfile("group:g1")
        XCTAssertEqual(gateway.activeProfileId, "group:g1")
        host.pushMessage(["seq": 2, "role": "assistant", "text": "On it", "rev": 20, "speaker": "coder"], profile: "group:g1")
        let arrived = await waitUntil { gateway.timeline.entries(for: "group:g1").contains { $0.speaker == "coder" } }
        XCTAssertTrue(arrived)
        host.push(type: "chat.draft", data: ["draft_id": "d1", "text": "Draft from writer", "speaker": "writer"], profile: "group:g1")
        let drafted = await waitUntil { gateway.timeline.entries(for: "group:g1").contains { $0.id == "d1" && $0.speaker == "writer" } }
        XCTAssertTrue(drafted)
        host.push(type: "chat.typing", data: ["active": true, "status": "is searching the web", "speaker": "writer"], profile: "group:g1")
        let typing = await waitUntil { gateway.agentActivity["group:g1"]?.status == "Writer is searching the web" }
        XCTAssertTrue(typing)
    }

    func testADeletedGroupsMessagesGo() async throws {
        let gateway = try await connected()
        host.pushMessage(["seq": 2, "role": "assistant", "text": "On it", "rev": 20, "speaker": "coder"], profile: "group:g1")
        _ = await waitUntil { !gateway.timeline.entries(for: "group:g1").isEmpty }
        host.groups = []
        host.announceGroups()
        let gone = await waitUntil { gateway.timeline.entries(for: "group:g1").isEmpty }
        XCTAssertTrue(gone)
    }

    func testMentionSuggestions() {
        let members = [ProfileData(profile_id: "coder", name: "Coder", avatar: "x"),
                       ProfileData(profile_id: "writer", name: "Writer", avatar: "x")]
        XCTAssertEqual(LKMentionMatcher.suggestions(for: "hey @co", members: members).map(\.handle), ["coder"])
        XCTAssertEqual(LKMentionMatcher.suggestions(for: "@", members: members).map(\.handle), ["all", "coder", "writer"])
        XCTAssertTrue(LKMentionMatcher.suggestions(for: "mail me@co", members: members).isEmpty)
        XCTAssertTrue(LKMentionMatcher.suggestions(for: "@coder done", members: members).isEmpty)
        XCTAssertEqual(LKMentionMatcher.complete("hey @co", with: "coder"), "hey @coder ")
    }

    func testGroupKeysAreRecognised() {
        XCTAssertTrue(GroupData.isKey("group:g1"))
        XCTAssertFalse(GroupData.isKey("coder"))
    }

    func testAReusedDraftIdNeverReplacesASavedMessage() {
        var timeline = ChatTimeline()
        timeline.applyDraft(draftId: "d1", profileId: "group:g1", text: "First", speaker: "atlas")
        timeline.applyIncoming(seq: 5, profileId: "group:g1", role: "assistant", text: "First", draftId: "d1", speaker: "atlas")
        timeline.applyIncoming(seq: 6, profileId: "group:g1", role: "assistant", text: "Second", draftId: "d1", speaker: "atlas")
        XCTAssertEqual(timeline.entries(for: "group:g1").map(\.seq), [5, 6])
    }

    // MARK: - Starting a group from a one-to-one chat (owner, 2026-11-20)

    func testMentionsInAMessageAreFound() {
        let profiles = [ProfileData(profile_id: "coder", name: "Coder", avatar: "x"),
                        ProfileData(profile_id: "writer", name: "Writer Bot", avatar: "x")]
        XCTAssertEqual(LKMentionMatcher.mentioned(in: "@Coder, and @WriterBot what do you think?", among: profiles),
                       ["coder", "writer"])
        XCTAssertEqual(LKMentionMatcher.mentioned(in: "email me@coder.com", among: profiles), [])
        XCTAssertEqual(LKMentionMatcher.mentioned(in: "@nobody hi", among: profiles), [])
    }

    func testStartingAGroupMakesOneOrReusesIt() async throws {
        let gateway = try await connected()
        let started = try await gateway.startGroup(from: "default", with: ["writer"])
        XCTAssertEqual(Set(started.members), ["default", "writer"])
        XCTAssertNotNil(gateway.group(for: started.key))
        let reused = try await gateway.startGroup(from: "coder", with: ["writer"])
        XCTAssertEqual(reused.group_id, "g1")  // Launch already has exactly Coder and Writer
        let sent = host.received(type: "group.start").compactMap { $0["data"] as? [String: Any] }
        XCTAssertEqual(sent.first?["from"] as? String, "default")
    }

    // MARK: - Details (owner, 2026-11-20)

    func testGroupDetailsArrive() async throws {
        let gateway = try await connected()
        let details = try await gateway.groupDetails("g1")
        XCTAssertEqual(details.members.map(\.profile_id), ["coder", "writer"])
        XCTAssertEqual(details.members.first?.title, "Launch plan")
        XCTAssertEqual(details.totals.cost_usd, 0.12)
        XCTAssertEqual(LKUsageText.context(details.members.first?.usage), "3% of 200k context")
    }

    func testUsageWords() {
        XCTAssertEqual(LKUsageText.cost(0.153), "$0.15")
        XCTAssertEqual(LKUsageText.cost(0.004), "<$0.01")
        XCTAssertNil(LKUsageText.cost(nil))
        XCTAssertEqual(LKUsageText.tokens(in: 12_400, out: 950), "12k in · 950 out")
        XCTAssertEqual(LKUsageText.short(2_500_000), "2.5M")
    }

    // MARK: - The group's page in words (2026-12-24)

    func testTheButtonSaysWhatIsMissing() {
        func button(_ name: String, _ picked: Int, new: Bool = true, connected: Bool = true) -> GroupWords.MainButton {
            .init(isNew: new, name: name, picked: picked, connected: connected)
        }
        XCTAssertEqual(button("", 0).title, "Name It and Pick Two Agents")
        XCTAssertEqual(button("Launch", 0).title, "Pick Two Agents")
        XCTAssertEqual(button("Launch", 1).title, "Pick One More Agent")
        XCTAssertEqual(button("  ", 2).title, "Give It a Name")
        XCTAssertFalse(button("  ", 2).ready)
        XCTAssertEqual(button("Launch", 2).title, "Create Group")
        XCTAssertTrue(button("Launch", 2).ready)
        XCTAssertEqual(button("Launch", 20, new: false).title, "Save")
        XCTAssertEqual(button("Launch", 2, connected: false).title, "Not Connected")
        XCTAssertFalse(button("Launch", 2, connected: false).ready)
    }

    func testOnlyRealChangesNeedSaving() {
        let group = GroupData(group_id: "g1", name: "Launch", members: ["coder", "writer"])
        XCTAssertFalse(GroupWords.changed(group, name: " Launch ", members: ["writer", "coder"]))
        XCTAssertTrue(GroupWords.changed(group, name: "Launch 2", members: ["writer", "coder"]))
        XCTAssertTrue(GroupWords.changed(group, name: "Launch", members: ["coder"]))
        XCTAssertFalse(GroupWords.changed(nil, name: " ", members: []))
        XCTAssertTrue(GroupWords.changed(nil, name: "", members: ["coder"]))
    }

    func testAMembersSideInWords() async throws {
        let gateway = try await connected()
        let details = try await gateway.groupDetails("g1")
        XCTAssertEqual(GroupWords.side(details.members[0], asked: true, failed: false),
                       ["fast-model", "3% of 200k context", "Tokens: 12k in · 2k out"])
        XCTAssertEqual(GroupWords.side(details.members[1], asked: true, failed: false), ["Nothing yet"])
        XCTAssertEqual(GroupWords.side(nil, asked: false, failed: false), ["Asking Hermes…"])
        XCTAssertEqual(GroupWords.side(nil, asked: false, failed: true), [])
    }
}
