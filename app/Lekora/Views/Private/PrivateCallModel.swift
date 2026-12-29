import Foundation

// Private phone calls on the phone (docs/private-calls.md). As all of Private: in memory only, gone at every lock,
// and nothing here is ever written, cached or logged. The calling key is passed straight on and never kept.
// Only `allow` can lead to a call, and only a tap on a card calls it.

/// A call waiting for the user's tap. `brief` is, word for word, what the calling voice is told.
struct PrivateCallCard: Codable, Equatable, Identifiable, Sendable, PrivateValue {
    struct Detail: Codable, Equatable, Sendable, PrivateValue {
        let label: String
        let value: String
    }

    let card_id: String
    let chat_id: String
    let profile_id: String
    /// "+" and the digits.
    let number: String
    let recipient: String
    let purpose: String
    let details: [Detail]
    let may_agree: String
    let brief: String
    let from_number: String
    /// What is left behind after the call, in plain words.
    let stays: [String]
    /// Seconds since 1970.
    let expires_at: Double

    var id: String { card_id }
    var expires: Date { Date(timeIntervalSince1970: expires_at) }
}

/// A call that was allowed and hasn't ended.
struct PrivateLiveCall: Codable, Equatable, Identifiable, Sendable, PrivateValue {
    let card_id: String
    let chat_id: String
    let number: String

    var id: String { card_id }
}

/// An agent's calling line. The key is never sent back.
struct PrivateCallLine: Codable, Equatable, Sendable, PrivateValue {
    let profile_id: String
    let configured: Bool
    let has_key: Bool
    let agent_id: String
    let phone_number_id: String
    /// No agent can see the calls on the key's account.
    let own_account: Bool
    /// A call could be made now.
    let available: Bool
    /// "" when fine.
    let reason: String
}

@MainActor
final class PrivateCallModel: ObservableObject {
    /// Cards by chat id, the oldest first. One that can't be answered stays, with words in `closed`, until the
    /// lock, unless the instance wrote those words into the chat.
    @Published private(set) var cards: [String: [PrivateCallCard]] = [:]
    /// Calls being made, by chat id.
    @Published private(set) var live: [String: [PrivateLiveCall]] = [:]
    /// By card id: why it can't be answered any more.
    @Published private(set) var closed: [String: String] = [:]
    /// By card id: why a tap didn't work.
    @Published private(set) var problems: [String: String] = [:]
    /// Cards and calls with a request on its way, and which answer.
    @Published private(set) var sending: [String: String] = [:]
    /// Calls told to hang up. The result takes a few seconds to come back.
    @Published private(set) var stopping: Set<String> = []

    private let transport: any PrivateTransport
    /// Something was added to this chat's history.
    private let changed: (String) -> Void
    /// Goes up at every lock: an answer from before it is thrown away.
    private var generation = 0

    static let notAllowed = "Not allowed. Nothing was dialled."

    init(transport: any PrivateTransport, changed: @escaping (String) -> Void = { _ in }) {
        self.transport = transport
        self.changed = changed
    }

    /// Call at every lock and lost connection.
    func wipe() {
        generation += 1
        cards = [:]
        live = [:]
        closed = [:]
        problems = [:]
        sending = [:]
        stopping = []
    }

    /// The chat's waiting cards and live calls. A failure leaves what's there.
    func load(_ chatId: String) async {
        guard let list = try? await ask("private.call.list", Wire.Chat(chat_id: chatId), Wire.CallList.self) else { return }
        let ids = Set(list.cards.map(\.card_id))
        let settled = (cards[chatId] ?? []).filter { closed[$0.card_id] != nil && !ids.contains($0.card_id) }
        cards[chatId] = settled + list.cards
        live[chatId] = list.calls
    }

    /// The user tapped Allow.
    func allow(_ card: PrivateCallCard) async {
        await answer(card, "private.card.approve", timeout: 150) { [self] in
            remove(card)
            add(PrivateLiveCall(card_id: card.card_id, chat_id: card.chat_id, number: card.number))
        }
    }

    /// The user tapped Deny.
    func deny(_ card: PrivateCallCard) async {
        await answer(card, "private.card.decline", timeout: 30) { [self] in closed[card.card_id] = Self.notAllowed }
    }

    /// Hangs up. What was said is still saved.
    func stop(_ call: PrivateLiveCall) async {
        guard sending[call.card_id] == nil else { return }
        let started = generation
        sending[call.card_id] = "stop"
        problems[call.card_id] = nil
        do {
            _ = try await ask("private.call.stop", Wire.Card(card_id: call.card_id), EmptyData.self, timeout: 60)
            if started == generation { stopping.insert(call.card_id) }
        } catch {
            if started == generation { problems[call.card_id] = Self.words(error) }
        }
        if started == generation { sending[call.card_id] = nil }
    }

    /// A `private.card` or `private.call.changed` push: the whole frame, as it came.
    func receive(_ frame: Data) {
        let decoder = JSONDecoder()
        switch (try? decoder.decode(Wire.Head.self, from: frame))?.type {
        case "private.card":
            guard let push = try? decoder.decode(Wire.Frame<Wire.CardPush>.self, from: frame) else { return }
            let card = push.data.card
            if cards[card.chat_id]?.contains(where: { $0.card_id == card.card_id }) != true {
                cards[card.chat_id, default: []].append(card)
            }
        case "private.call.changed":
            guard let push = try? decoder.decode(Wire.Frame<Wire.Change>.self, from: frame) else { return }
            let change = push.data
            if ["replaced", "declined"].contains(change.state) {
                // Never dialled: a corrected card took its place, or another phone said no. This phone's own
                // answer keeps its words.
                guard sending[change.card_id] == nil, closed[change.card_id] == nil else { return }
                cards[change.chat_id]?.removeAll { $0.card_id == change.card_id }
            } else if change.state == "placed" {
                // Allowed on another phone: its card goes, and the call shows.
                cards[change.chat_id]?.removeAll { $0.card_id == change.card_id }
                Task { await load(change.chat_id) }
            } else {
                live[change.chat_id]?.removeAll { $0.card_id == change.card_id }
                stopping.remove(change.card_id)
                changed(change.chat_id)
            }
        default:
            break
        }
    }

    // MARK: - The calling line

    func line(for profileId: String) async throws -> PrivateCallLine {
        try await ask("private.call.setup.get", Wire.Profile(profile_id: profileId), PrivateCallLine.self, timeout: 120)
    }

    /// `key`: nil or "" keeps the saved one.
    func save(for profileId: String, key: String?, agentId: String, numberId: String,
              ownAccount: Bool) async throws -> PrivateCallLine {
        let data = Wire.Setup(profile_id: profileId, api_key: (key ?? "").isEmpty ? nil : key, agent_id: agentId,
                              phone_number_id: numberId, own_account: ownAccount)
        return try await ask("private.call.setup.save", data, PrivateCallLine.self, timeout: 120)
    }

    /// Erases the line and its key.
    func removeLine(for profileId: String) async throws {
        _ = try await ask("private.call.setup.remove", Wire.Profile(profile_id: profileId), EmptyData.self)
    }

    // MARK: - Inside

    private func answer(_ card: PrivateCallCard, _ type: String, timeout: Double, done: () -> Void) async {
        let id = card.card_id
        // One tap, one request: not one on its way, settled, or already gone.
        guard sending[id] == nil, closed[id] == nil,
              cards[card.chat_id]?.contains(where: { $0.card_id == id }) == true else { return }
        let started = generation
        sending[id] = type
        problems[id] = nil
        do {
            _ = try await ask(type, Wire.Card(card_id: id), EmptyData.self, timeout: timeout)
            guard started == generation else { return }
            done()
        } catch {
            guard started == generation else { return }
            let code = (error as? PrivateError)?.code ?? ""
            // These cards are gone on the instance. For the first two it says why in the chat itself.
            if ["CALL_NOT_PLACED", "CALL_UNSURE"].contains(code) {
                remove(card)
            } else if ["CALL_EXPIRED", "CALL_CHANGED"].contains(code) {
                closed[id] = Self.words(error)
            } else if code == "TIMEOUT" {
                closed[id] = "Lekora didn’t hear back, so the call may have been placed."
            } else {
                problems[id] = Self.words(error)
            }
            changed(card.chat_id)
        }
        sending[id] = nil
    }

    private func remove(_ card: PrivateCallCard) {
        cards[card.chat_id]?.removeAll { $0.card_id == card.card_id }
    }

    private func add(_ call: PrivateLiveCall) {
        if live[call.chat_id]?.contains(where: { $0.card_id == call.card_id }) != true {
            live[call.chat_id, default: []].append(call)
        }
    }

    /// An answer that arrives after a lock is thrown away.
    private func ask<T: Codable, R: Codable>(_ type: String, _ data: T, _ reply: R.Type,
                                              timeout: Double = 30) async throws -> R {
        let started = generation
        do {
            let answer = try await transport.sendPrivate(type: type, data: data, reply: reply, timeout: timeout)
            guard started == generation else { throw PrivateError.locked }
            return answer
        } catch let error as PrivateError {
            throw started == generation ? error : PrivateError.locked
        } catch {
            // Never the error's own description: a decoding error can quote what it read.
            throw PrivateError.badAnswer
        }
    }

    static func words(_ error: Error) -> String {
        (error as? PrivateError)?.reason ?? "Something went wrong. Try again."
    }
}

private enum Wire {
    struct Chat: Codable { let chat_id: String }
    struct Card: Codable { let card_id: String }
    struct Profile: Codable { let profile_id: String }
    struct Setup: Codable {
        let profile_id: String
        let api_key: String?
        let agent_id: String
        let phone_number_id: String
        let own_account: Bool
    }
    struct CallList: Codable { let cards: [PrivateCallCard]; let calls: [PrivateLiveCall] }
    struct Head: Codable { let type: String }
    struct Frame<D: Codable>: Codable { let data: D }
    struct CardPush: Codable { let card: PrivateCallCard }
    struct Change: Codable { let chat_id: String; let card_id: String; let state: String }
}
