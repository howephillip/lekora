import XCTest
@testable import Lekora

final class ChatTimelineTests: XCTestCase {
    func testOutgoingThenReplyKeepsChronologicalOrder() {
        var timeline = ChatTimeline()
        timeline.addOutgoing(id: "m1", profileId: "assistant", text: "Hello")
        XCTAssertEqual(timeline.entries.first?.status, .sending)
        timeline.markSent(id: "m1")
        timeline.applyIncoming(seq: 8, profileId: "assistant", role: "assistant", text: "Hi there")

        let entries = timeline.entries(for: "assistant")
        XCTAssertEqual(entries.map(\.text), ["Hello", "Hi there"])
        XCTAssertEqual(entries.map(\.role), [.user, .agent])
        XCTAssertEqual(entries.first?.status, .sent)
    }

    func testAConfirmedMessageStaysAboveOneStillOnItsWay() {
        var timeline = ChatTimeline()
        timeline.applyIncoming(seq: 1, profileId: "assistant", role: "assistant", text: "Hi")
        timeline.addOutgoing(id: "m1", profileId: "assistant", text: "Look at this")
        timeline.addOutgoing(id: "m2", profileId: "assistant", text: "A photo")  // takes a while to upload
        timeline.applyIncoming(seq: 2, profileId: "assistant", role: "user", text: "Look at this", clientId: "m1")
        XCTAssertEqual(timeline.entries.map(\.text), ["Hi", "Look at this", "A photo"])

        // It arrives after the reply, so that's where it belongs then.
        timeline.applyIncoming(seq: 3, profileId: "assistant", role: "assistant", text: "Look at what?")
        timeline.applyIncoming(seq: 4, profileId: "assistant", role: "user", text: "A photo", clientId: "m2")
        XCTAssertEqual(timeline.entries.map(\.text), ["Hi", "Look at this", "Look at what?", "A photo"])
        XCTAssertEqual(timeline.entries.map(\.seq), [1, 2, 3, 4])
    }

    func testReplayedOwnMessageIsMatchedNotDuplicated() {
        var timeline = ChatTimeline()
        timeline.addOutgoing(id: "m1", profileId: "assistant", text: "Hello")
        timeline.markSent(id: "m1")
        // After a reconnect the host replays our message with its seq.
        timeline.applyIncoming(seq: 7, profileId: "assistant", role: "user", text: "Hello")

        XCTAssertEqual(timeline.entries.count, 1)
        XCTAssertEqual(timeline.entries.first?.seq, 7)
        XCTAssertEqual(timeline.entries.first?.id, "m1")
    }

    func testRepeatedSeqIsIgnored() {
        var timeline = ChatTimeline()
        timeline.applyIncoming(seq: 3, profileId: "assistant", role: "assistant", text: "Pong")
        timeline.applyIncoming(seq: 3, profileId: "assistant", role: "assistant", text: "Pong")
        XCTAssertEqual(timeline.entries.count, 1)
    }

    func testUserMessageFromAnotherDeviceIsShown() {
        var timeline = ChatTimeline()
        timeline.applyIncoming(seq: 4, profileId: "assistant", role: "user", text: "Sent from iPad")
        XCTAssertEqual(timeline.entries.first?.role, .user)
        XCTAssertEqual(timeline.entries.first?.status, .sent)
    }

    func testFailureIsMarkedOnTheRightMessage() {
        var timeline = ChatTimeline()
        timeline.addOutgoing(id: "m1", profileId: "assistant", text: "One")
        timeline.addOutgoing(id: "m2", profileId: "assistant", text: "Two")
        XCTAssertTrue(timeline.markFailed(id: "m2", reason: "Unknown profile"))
        XCTAssertFalse(timeline.markFailed(id: "nope", reason: "x"))

        XCTAssertEqual(timeline.entries[0].status, .sending)
        XCTAssertEqual(timeline.entries[1].status, .failed("Unknown profile"))
    }

    func testEntriesAreSeparatedByProfile() {
        var timeline = ChatTimeline()
        timeline.applyIncoming(seq: 1, profileId: "assistant", role: "assistant", text: "A")
        timeline.applyIncoming(seq: 2, profileId: "coder", role: "assistant", text: "B")
        XCTAssertEqual(timeline.entries(for: "coder").map(\.text), ["B"])
    }

    func testChatSendEnvelopeWireFormat() throws {
        let envelope = GatewayClient.makeChatSendEnvelope(text: "What's on my calendar?", instanceId: "inst_1", profileId: "assistant")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope)) as? [String: Any])

        XCTAssertEqual(json["type"] as? String, "chat.send")
        XCTAssertEqual(json["v"] as? Int, 1)
        XCTAssertEqual(json["instance_id"] as? String, "inst_1")
        XCTAssertEqual(json["profile_id"] as? String, "assistant")
        XCTAssertEqual((json["data"] as? [String: Any])?["text"] as? String, "What's on my calendar?")
        XCTAssertFalse((json["id"] as? String ?? "").isEmpty)
    }

    @MainActor
    func testGatewayAppliesHostFrames() throws {
        let gateway = GatewayClient(keychain: InMemoryCredentialStore(), requireTLS: false)
        let reply = """
        {"v":1,"id":"e1","type":"chat.message","instance_id":"inst_1","profile_id":"assistant",
         "ts":"2026-11-07T21:05:01Z","data":{"seq":12,"role":"assistant","text":"Pong"}}
        """
        gateway.handleIncoming(Data(reply.utf8))
        XCTAssertEqual(gateway.currentSeq, 12)
        XCTAssertEqual(gateway.timeline.entries.map(\.text), ["Pong"])

        // Unknown frame types are ignored rather than breaking the loop.
        gateway.handleIncoming(Data(#"{"v":1,"id":"x","type":"something.new","instance_id":"inst_1","ts":"t","data":{}}"#.utf8))
        XCTAssertEqual(gateway.timeline.entries.count, 1)
    }

    // MARK: - Status Updates (docs/status-updates.md)

    func testOnlyTaggedNoticesOtherThanImportantOnesHideWhenMinimal() {
        var timeline = ChatTimeline()
        timeline.applyIncoming(seq: 1, profileId: "assistant", role: "assistant", text: "Ramen at 7?")
        timeline.applyIncoming(seq: 2, profileId: "assistant", role: "system", text: "✔ Kanban t_1 done — Audit",
                               notice: "board")
        timeline.applyIncoming(seq: 3, profileId: "assistant", role: "system", text: "⚠️ Cron 'x' failed: boom",
                               notice: "important")
        timeline.applyIncoming(seq: 4, profileId: "assistant", role: "system", text: "✨ Session reset!")  // your /new
        let entries = timeline.entries(for: "assistant")
        XCTAssertEqual(entries.filter { StatusUpdates.hides($0, setting: nil) }.map(\.seq), [2], "Minimal is the default")
        XCTAssertEqual(entries.filter { StatusUpdates.hides($0, setting: "minimal") }.map(\.seq), [2])
        XCTAssertTrue(entries.filter { StatusUpdates.hides($0, setting: "all") }.isEmpty)
    }

    func testASavedReplyRecognisedAsANoticeBecomesASystemLine() {
        var timeline = ChatTimeline()
        timeline.applyIncoming(seq: 5, profileId: "assistant", role: "assistant", text: "⏸ Kanban t_1 blocked: x")
        XCTAssertEqual(timeline.entries.first?.role, .agent)
        timeline.applyIncoming(seq: 5, profileId: "assistant", role: "system", text: "⏸ Kanban t_1 blocked: x",
                               notice: "board")
        XCTAssertEqual(timeline.entries.count, 1)
        XCTAssertEqual(timeline.entries.first?.role, .system)
        XCTAssertEqual(timeline.entries.first?.notice, "board")
    }

    func testCachedEntriesFromBeforeNoticesStillDecode() throws {
        let old = #"{"id":"seq-1","profileId":"assistant","role":{"agent":{}},"text":"Hi","seq":1,"status":{"sent":{}}}"#
        let entry = try JSONDecoder().decode(ChatEntry.self, from: Data(old.utf8))
        XCTAssertNil(entry.notice)
        XCTAssertEqual(entry.role, .agent)
    }
}
