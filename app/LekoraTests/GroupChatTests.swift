import SwiftUI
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
        XCTAssertEqual(ChatSettingsWords.full(ChatSettingsWords.fullness(details.members.first?.usage)), "This chat is 3% full")
    }

    func testUsageWords() {
        XCTAssertEqual(LKUsageText.cost(0.153), "$0.15")
        XCTAssertEqual(LKUsageText.cost(0.004), "<$0.01")
        XCTAssertNil(LKUsageText.cost(nil))
        XCTAssertEqual(LKUsageText.tokens(in: 12_400, out: 950), "12k in · 950 out")
        XCTAssertEqual(LKUsageText.short(2_500_000), "2.5M")
    }

    // MARK: - An open group stays that group (2026-12-24)

    func testAnOpenGroupStaysOpenThroughAReconnect() async throws {
        let gateway = try await connected()
        gateway.switchToProfile("group:g1")
        gateway.setChatVisible(true)
        host.dropConnections()
        _ = await waitUntil { gateway.state == .disconnected }
        await gateway.sendMessage("Written offline")
        await gateway.resumeSavedSession()
        XCTAssertEqual(gateway.activeProfileId, "group:g1", "also before the groups have arrived")
        await gateway.sendMessage("Hello both")
        let sent = await waitUntil { self.host.received(type: "chat.send").count == 2 }
        XCTAssertTrue(sent)
        XCTAssertEqual(host.received(type: "chat.send").map { $0["profile_id"] as? String }, ["group:g1", "group:g1"])
        await gateway.loadGroups()
        XCTAssertEqual(gateway.activeProfileId, "group:g1")
        XCTAssertEqual(gateway.savedHost?.activeProfileId, "default", "the remembered chat is still the agent")
        XCTAssertNil(gateway.news)
    }

    func testAnOpenGroupStaysOpenWhenTheAgentsChange() async throws {
        let gateway = try await connected()
        gateway.switchToProfile("group:g1")
        gateway.setChatVisible(true)
        host.profiles.removeAll { $0["profile_id"] == "default" }
        host.profiles.append(["profile_id": "new", "name": "New", "avatar": "sparkles"])
        host.broadcastProfiles()
        let changed = await waitUntil { gateway.profiles.contains { $0.profile_id == "new" } }
        XCTAssertTrue(changed)
        XCTAssertEqual(gateway.activeProfileId, "group:g1")
        XCTAssertEqual(gateway.savedHost?.activeProfileId, "coder", "the remembered agent went: the next one")
        gateway.chooseProfiles(["writer"])
        XCTAssertEqual(gateway.activeProfileId, "group:g1", "also when agents are switched off")
        XCTAssertEqual(gateway.savedHost?.activeProfileId, "writer")
    }

    func testAnOpenGroupDeletedElsewhereClosesAndSaysSo() async throws {
        for away in [false, true] {
            host.groups = [["group_id": "g1", "name": "Launch", "members": ["coder", "writer"]]]
            let gateway = try await connected()
            gateway.switchToProfile("group:g1")
            gateway.setChatVisible(true)
            if away {
                host.dropConnections()
                _ = await waitUntil { gateway.state == .disconnected }
                host.groups = []
                await gateway.resumeSavedSession()
            } else {
                host.groups = []
                host.announceGroups()
            }
            let gone = await waitUntil { gateway.activeGroupIsGone }
            XCTAssertTrue(gone, "it doesn't become another chat")
            XCTAssertEqual(gateway.news, "“Launch” was deleted, so its chat closed.")
            let before = host.received(type: "chat.send").count
            await gateway.sendMessage("For the group only")
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(host.received(type: "chat.send").count, before, "nothing goes to anyone else")
            gateway.setChatVisible(false)
            XCTAssertEqual(gateway.activeProfileId, "default", "once its chat has closed")
            gateway.shutDown()
        }
    }

    func testDeletingAGroupHereIsNoNews() async throws {
        let gateway = try await connected()
        gateway.switchToProfile("group:g1")
        gateway.setChatVisible(true)
        try await gateway.deleteGroup("g1")
        XCTAssertNil(gateway.news)
    }

    /// What's typed for one chat stays with it, whatever makes the open view show another.
    func testTextWrittenForAGroupStaysWithIt() async throws {
        let gateway = try await connected()
        gateway.switchToProfile("group:g1")
        gateway.drafts["group:g1"] = "For the group only"
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            WalkingSkeletonPingView(gateway: gateway, instanceName: "Studio", profileName: "Launch")
        })
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func written(_ view: UIView) -> [String] { ((view as? UITextView)?.text).map { [$0] } ?? view.subviews.flatMap(written) }
        let shown = await waitUntil { written(window).contains("For the group only") }
        XCTAssertTrue(shown)
        gateway.switchToProfile("coder")
        let swapped = await waitUntil { !written(window).contains("For the group only") }
        XCTAssertTrue(swapped, "not left in the other chat's message bar")
        XCTAssertEqual(gateway.drafts["group:g1"], "For the group only")
        XCTAssertNil(gateway.drafts["coder"])
    }

    // MARK: - Saving only what changed (2026-12-24)

    func testSavingSendsOnlyWhatChangedHere() async throws {
        let agents = ["default", "coder", "writer", "ann"]
        let opened = GroupData(group_id: "g1", name: "Launch", members: ["coder", "writer"])
        let elsewhere = GroupData(group_id: "g1", name: "Lift-off", members: ["coder", "writer", "ann"])
        // Renamed here: the members added on the other phone stay.
        var edits = GroupWords.edits(from: opened, now: elsewhere, name: " Moon ", members: ["coder", "writer"], agents: agents)
        XCTAssertEqual(edits.name, "Moon")
        XCTAssertNil(edits.members)
        // One in, one out here: applied to who's in it now, and the other phone's name stays.
        edits = GroupWords.edits(from: opened, now: elsewhere, name: "Launch", members: ["default", "writer"], agents: agents)
        XCTAssertNil(edits.name)
        XCTAssertEqual(edits.members, ["writer", "ann", "default"])
        // Nothing left to do.
        edits = GroupWords.edits(from: opened, now: elsewhere, name: "Launch", members: ["coder", "writer", "ann"], agents: agents)
        XCTAssertNil(edits.members)
        // The page follows the other phone, with its own changes on top.
        let (name, members) = GroupWords.follow(opened, elsewhere, name: "Launch", members: ["default", "writer"])
        XCTAssertEqual(name, "Lift-off")
        XCTAssertEqual(members, ["default", "writer", "ann"])
        XCTAssertEqual(GroupWords.follow(opened, elsewhere, name: "Moon", members: []).0, "Moon")

        let gateway = try await connected()
        try await gateway.updateGroup("g1", name: "Moon")
        let sent = try XCTUnwrap(host.received(type: "group.update").last?["data"] as? [String: Any])
        XCTAssertEqual(sent["name"] as? String, "Moon")
        XCTAssertNil(sent["members"])
    }

    func testNamesStopWhereTheInstanceDoes() {
        XCTAssertEqual(GroupWords.limited(String(repeating: "a", count: 61)).count, 60)
        XCTAssertEqual(GroupWords.limited("Launch"), "Launch")
        XCTAssertTrue(GroupWords.isFull(String(repeating: "a", count: 60)))
        XCTAssertLessThanOrEqual(GroupWords.limited(String(repeating: "👩‍👩‍👧", count: 20)).unicodeScalars.count, 60)
    }

    // MARK: - What it cost (2026-12-24)

    func testAnUnknownCostIsntNothing() throws {
        func details(_ costs: [Double?], total: Double?) throws -> GroupDetails {
            let members = costs.enumerated().map { n, cost in
                ["profile_id": "a\(n)", "usage": ["input_tokens": 100, "cost_usd": cost as Any?].compactMapValues { $0 }] as [String: Any]
            }
            let data = try JSONSerialization.data(withJSONObject: ["members": members, "totals": total.map { ["cost_usd": $0] } ?? [:]])
            return try JSONDecoder().decode(GroupDetails.self, from: data)
        }
        XCTAssertEqual(GroupWords.total(try details([0.1, 0.02], total: 0.12)), "$0.12")
        XCTAssertEqual(GroupWords.total(try details([0.12, nil], total: 0.12)), "At least $0.12")
        XCTAssertEqual(GroupWords.total(try details([0.129, nil], total: 0.129)), "At least $0.12", "never more than it was")
        XCTAssertEqual(GroupWords.total(try details([0.004, nil], total: 0.004)), "More than $0")
        XCTAssertEqual(GroupWords.total(try details([nil, nil], total: nil)), "—")
        XCTAssertEqual(GroupWords.total(try details([0, nil], total: 0)), "—")
        XCTAssertEqual(GroupWords.total(try details([0, 0], total: 0)), "$0", "really free")
        XCTAssertEqual(GroupWords.total(nil), "—")
        let some = try details([nil, 0], total: 0)
        XCTAssertTrue(GroupWords.costUnknown(some.members[0].usage))
        XCTAssertFalse(GroupWords.costUnknown(some.members[1].usage))
        XCTAssertFalse(GroupWords.costUnknown(nil), "nothing said yet isn't unknown")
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
                       ["fast-model", "This chat is 3% full", "Tokens: 12k in · 2k out"])
        XCTAssertEqual(GroupWords.side(details.members[1], asked: true, failed: false), ["Nothing yet"])
        XCTAssertEqual(GroupWords.side(nil, asked: false, failed: false), ["Asking Hermes…"])
        XCTAssertEqual(GroupWords.side(nil, asked: false, failed: true), [])
    }
}
