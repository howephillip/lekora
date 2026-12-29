import XCTest
@testable import Lekora

/// Private calls on the phone (docs/private-calls.md), against a stand-in instance. Nothing can ring a phone.
@MainActor
final class PrivateCallTests: XCTestCase {
    private var fake: FakePrivateTransport!
    private var model: PrivateCallModel!
    private var reloaded: [String] = []

    private let chatId = "harbor.p-" + String(repeating: "a", count: 32)

    override func setUp() async throws {
        fake = FakePrivateTransport()
        reloaded = []
        model = PrivateCallModel(transport: fake, changed: { [unowned self] in self.reloaded.append($0) })
    }

    private func cardJSON(_ id: String = "c1") -> [String: Any] {
        ["type": "private_call_card", "card_id": id, "chat_id": chatId, "profile_id": "harbor",
         "number": "+15555550123", "recipient": "a florist", "purpose": "Ask about peonies.",
         "details": [["label": "Day", "value": "Friday"]], "may_agree": "", "brief": "What you need: peonies.",
         "from_number": "+15555550100", "stays": ["The phone company keeps the number."],
         "expires_at": Date().timeIntervalSince1970 + 600]
    }

    private func pushCard(_ id: String = "c1") throws -> PrivateCallCard {
        model.receive(FakePrivateTransport.push("private.card", ["card": cardJSON(id)]))
        return try XCTUnwrap(model.cards[chatId]?.first { $0.card_id == id })
    }

    private func changed(_ state: String, _ id: String = "c1") {
        model.receive(FakePrivateTransport.push("private.call.changed",
                                                ["chat_id": chatId, "card_id": id, "state": state]))
    }

    private func refuse(_ type: String, _ code: String, _ reason: String = "No.") {
        fake.answers[type] = { _ in throw PrivateError(code: code, reason: reason) }
    }

    // MARK: - Cards

    func testAPushedCardShowsOnceAndSendsNothing() throws {
        _ = try pushCard()
        _ = try pushCard()
        XCTAssertEqual(model.cards[chatId]?.count, 1)
        XCTAssertEqual(model.cards[chatId]?.first?.number, "+15555550123")
        XCTAssertEqual(fake.types, [])
    }

    func testACardPrintsNothingOfWhatIsInIt() throws {
        let card = try pushCard()
        XCTAssertFalse("\(card)".contains("555"))
        XCTAssertFalse(String(reflecting: card).contains("peonies"))
    }

    func testAllowSendsOnlyTheCardAndShowsTheCall() async throws {
        let card = try pushCard()
        await model.allow(card)
        XCTAssertEqual(fake.types, ["private.card.approve"])
        XCTAssertEqual(fake.last("private.card.approve") as? [String: String], ["card_id": "c1"])
        XCTAssertEqual(model.cards[chatId], [])
        XCTAssertEqual(model.live[chatId]?.map(\.number), ["+15555550123"])
    }

    func testTwoTapsAskOnce() async throws {
        let card = try pushCard()
        async let first: Void = model.allow(card)
        async let second: Void = model.allow(card)
        _ = await (first, second)
        XCTAssertEqual(fake.types, ["private.card.approve"])
    }

    func testDenyDialsNothingAndCannotBeUndone() async throws {
        let card = try pushCard()
        await model.deny(card)
        await model.allow(card)
        XCTAssertEqual(fake.types, ["private.card.decline"])
        XCTAssertEqual(model.closed["c1"], PrivateCallModel.notAllowed)
        XCTAssertNil(model.live[chatId])
    }

    func testAnExpiredCardCloses() async throws {
        let card = try pushCard()
        refuse("private.card.approve", "CALL_EXPIRED", "That call card has expired.")
        await model.allow(card)
        XCTAssertEqual(model.closed["c1"], "That call card has expired.")
        XCTAssertNil(model.live[chatId])
    }

    func testACallThatDidntGoThroughLeavesTheWordsToTheChat() async throws {
        let card = try pushCard()
        refuse("private.card.approve", "CALL_NOT_PLACED", "Nothing was dialled.")
        await model.allow(card)
        XCTAssertEqual(model.cards[chatId], [])
        XCTAssertNil(model.live[chatId])
        XCTAssertEqual(reloaded, [chatId])
    }

    func testASetupProblemLeavesTheCardToAnswer() async throws {
        let card = try pushCard()
        refuse("private.card.approve", "CALL_CANT", "I can't call privately with this setup: no line.")
        await model.allow(card)
        XCTAssertNil(model.closed["c1"])
        XCTAssertNil(model.sending["c1"])
        XCTAssertEqual(model.problems["c1"], "I can't call privately with this setup: no line.")
    }

    func testNoAnswerNeverSaysNothingWasDialled() async throws {
        let card = try pushCard()
        refuse("private.card.approve", "TIMEOUT")
        await model.allow(card)
        XCTAssertTrue(model.closed["c1"]?.contains("may have been placed") == true)
    }

    // MARK: - One waiting card at a time

    func testOnlyTheOldestWaitingCardShows() throws {
        let cards = [try pushCard("c1"), try pushCard("c2"), try pushCard("c3")]
        let queue = PrivateCallQueue(cards: cards, closed: [:], now: Date())
        XCTAssertEqual(queue.waiting?.card_id, "c1")
        XCTAssertEqual(queue.over, [])
        XCTAssertEqual(queue.behind, 2)
        XCTAssertNotNil(queue.moreWords)
    }

    func testAnAnsweredOrExpiredCardMakesWayForTheNext() throws {
        let cards = [try pushCard("c1"), try pushCard("c2")]
        let denied = PrivateCallQueue(cards: cards, closed: ["c1": PrivateCallModel.notAllowed], now: Date())
        XCTAssertEqual(denied.waiting?.card_id, "c2")
        XCTAssertEqual(denied.over.map(\.card_id), ["c1"])
        XCTAssertNil(denied.moreWords)
        let late = PrivateCallQueue(cards: cards, closed: [:], now: Date().addingTimeInterval(3600))
        XCTAssertNil(late.waiting)
        XCTAssertEqual(late.over.map(\.card_id), ["c2"])
    }

    func testTheCardSaysTheServiceMayTrainOnTheCallOnce() throws {
        let card = try pushCard()
        XCTAssertEqual(card.leftBehind, card.stays + [PrivateCallSetupSheet.training])
        var json = cardJSON("c2")
        json["stays"] = ["The calling service may train on it."]
        model.receive(FakePrivateTransport.push("private.card", ["card": json]))
        let said = try XCTUnwrap(model.cards[chatId]?.last)
        XCTAssertEqual(said.leftBehind, said.stays)
    }

    func testAReplacedOrDeclinedCardGoes() async throws {
        for (id, state) in [("c1", "replaced"), ("c2", "declined")] {
            _ = try pushCard(id)
            changed(state, id)
        }
        XCTAssertEqual(model.cards[chatId], [])
        XCTAssertEqual(reloaded, [])
        // Denied here: the push that follows leaves the card saying so.
        await model.deny(try pushCard("c3"))
        changed("declined", "c3")
        XCTAssertEqual(model.cards[chatId]?.map(\.card_id), ["c3"])
    }

    // MARK: - The call

    func testAnEndedCallLeavesAndTheChatIsReadAgain() async throws {
        await model.allow(try pushCard())
        changed("done")
        XCTAssertEqual(model.live[chatId], [])
        XCTAssertEqual(reloaded, [chatId])
    }

    func testStopAsksToHangUp() async throws {
        await model.allow(try pushCard())
        await model.stop(try XCTUnwrap(model.live[chatId]?.first))
        XCTAssertEqual(fake.types.last, "private.call.stop")
        XCTAssertEqual(model.stopping, ["c1"])
        changed("done")
        XCTAssertEqual(model.stopping, [])
    }

    func testLoadReadsCardsAndCalls() async {
        let card = cardJSON("c2")
        let call = ["card_id": "c3", "chat_id": chatId, "number": "+15555550145"]
        fake.answers["private.call.list"] = { _ in ["chat_id": "x", "cards": [card], "calls": [call]] }
        await model.load(chatId)
        XCTAssertEqual(model.cards[chatId]?.map(\.card_id), ["c2"])
        XCTAssertEqual(model.live[chatId]?.map(\.card_id), ["c3"])
    }

    func testLockingForgetsEverything() async throws {
        await model.deny(try pushCard())
        model.wipe()
        XCTAssertTrue(model.cards.isEmpty && model.live.isEmpty && model.closed.isEmpty && model.problems.isEmpty)
    }

    func testAnAnswerAfterALockIsDropped() async throws {
        let card = try pushCard()
        fake.answers["private.card.approve"] = { [unowned self] _ in self.model.wipe(); return [:] }
        await model.allow(card)
        XCTAssertTrue(model.live.isEmpty && model.cards.isEmpty)
    }

    // MARK: - The calling line

    func testSavingAnEmptyKeyKeepsTheSavedOne() async throws {
        fake.answers["private.call.setup.save"] = { _ in
            ["profile_id": "harbor", "configured": true, "has_key": true, "agent_id": "voice_1",
             "phone_number_id": "num_1", "own_account": false, "available": true, "reason": ""]
        }
        let line = try await model.save(for: "harbor", key: "", agentId: "voice_1", numberId: "num_1", ownAccount: false)
        XCTAssertNil(fake.last("private.call.setup.save")?["api_key"])
        XCTAssertTrue(line.available)
        _ = try await model.save(for: "harbor", key: "test-key", agentId: "voice_1", numberId: "num_1", ownAccount: true)
        XCTAssertEqual(fake.last("private.call.setup.save")?["api_key"] as? String, "test-key")
    }
}
