import Foundation

// MARK: - Keys (docs/keys.md, protocol.md §34)
// A key's value goes one way, to the Hermes computer: it's in `keys.set` and in nothing that comes back, and this
// phone never keeps, writes down or prints it.

/// One agent's state for one key. Only agents with something to say are listed.
struct HermesKeyAgent: Codable, Equatable, Hashable, Sendable {
    var profile_id: String
    /// Left out: it has the key.
    var set: Bool? = nil
    /// The last 4 characters, when Hermes' `.env` holds a long enough one.
    var last4: String? = nil
    /// `outside`, `password_manager` or `administrator`.
    var from: String? = nil
    /// Hermes also has another way in for this service.
    var signed_in: Bool? = nil

    var isSet: Bool { self.set ?? true }
}

struct HermesKey: Codable, Equatable, Hashable, Identifiable, Sendable {
    var name: String
    var label: String
    /// `models`, `voice`, `tools`, `skills`, `chat_apps` or `own`.
    var group: String
    /// A key of your own, whichever group it's listed under.
    var own: Bool? = nil
    /// Where to get one.
    var url: String? = nil
    /// May only be saved for one agent at a time (chat app tokens).
    var one_agent: Bool? = nil
    /// false: the agents that have it hold different keys.
    var same: Bool? = nil
    var agents: [HermesKeyAgent]

    var id: String { name }
    var isOwn: Bool { own == true || group == "own" }
}

/// `keys.list.result`.
struct HermesKeysList: Codable, Equatable, Sendable {
    var keys: [HermesKey]
    /// Agents whose keys couldn't be read.
    var unreadable: [String]? = nil
}

struct HermesKeyFailure: Codable, Equatable, Sendable {
    var profile_id: String
    var reason: String
}

/// `keys.set.result` and `keys.share.result` (`changed`), and `keys.remove.result` (`removed`).
struct HermesKeyChange: Codable, Equatable, Sendable {
    var key: HermesKey
    var changed: [String]? = nil
    var removed: [String]? = nil
    var failed: [HermesKeyFailure]? = nil
    /// Agents for which Hermes must be restarted before the change holds.
    var restart: [String]? = nil
}

/// `keys.check.result`: what the computer makes of a name of your own.
struct HermesKeyCheck: Codable, Equatable, Sendable {
    /// A service Hermes knows, and the key it keeps for it.
    struct Match: Codable, Equatable, Sendable {
        var name: String
        var label: String
    }

    /// The name as it was asked about.
    var label: String
    /// What agents would know a key of this name as.
    var name: String
    /// The name tidied up: "Hostinger" for "hostingr api".
    var title: String
    var match: Match? = nil
    /// The part of the list it looks like it belongs in: `models`, `voice`, `tools` or `own`. Left out by a plugin
    /// from before categories.
    var group: String? = nil
}

/// `keys.check`. Printing one shows nothing: a key may have been pasted into the name box.
struct HermesKeyCheckRequest: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let label: String

    var description: String { "HermesKeyCheckRequest(hidden)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// `keys.set`. Printing one shows nothing of it: not the value, and not a name that may be a key typed in the
/// wrong box.
struct HermesKeySetRequest: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let name: String
    let value: String
    let agents: [String]
    /// What you called a key of your own; left out otherwise.
    var label: String? = nil
    /// Where a key of your own is listed; left out otherwise.
    var group: String? = nil

    var description: String { "HermesKeySetRequest(hidden)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// `keys.share`: gives agents without it the key the others have. No value: the computer copies its own.
struct HermesKeyShareRequest: Codable, Sendable {
    let name: String
    let agents: [String]
}

/// `keys.remove`.
struct HermesKeyRemoveRequest: Codable, Sendable {
    let name: String
    let agents: [String]
}

extension GatewayClient {
    // Like the Vault's requests: each is sent now or not at all (never the outbox), and nothing of it is cached.

    func listKeys() async throws -> HermesKeysList {
        try await request(type: "keys.list", data: EmptyData(), reply: HermesKeysList.self, timeout: 30)
    }

    /// Asks whether a name of your own is a service Hermes knows. Can take a while.
    func checkKeyName(_ label: String) async throws -> HermesKeyCheck {
        try await request(type: "keys.check", data: HermesKeyCheckRequest(label: label), reply: HermesKeyCheck.self,
                          timeout: 25)
    }

    /// Adds or replaces it for `agents`.
    func setKey(_ name: String, value: String, for agents: [String], label: String? = nil,
                group: String? = nil) async throws -> HermesKeyChange {
        try await request(type: "keys.set",
                          data: HermesKeySetRequest(name: name, value: value, agents: agents, label: label, group: group),
                          reply: HermesKeyChange.self, timeout: 60)
    }

    /// Gives `agents`, who don't have it, the key the others have.
    func shareKey(_ name: String, with agents: [String]) async throws -> HermesKeyChange {
        try await request(type: "keys.share", data: HermesKeyShareRequest(name: name, agents: agents),
                          reply: HermesKeyChange.self, timeout: 60)
    }

    func removeKey(_ name: String, from agents: [String]) async throws -> HermesKeyChange {
        try await request(type: "keys.remove", data: HermesKeyRemoveRequest(name: name, agents: agents),
                          reply: HermesKeyChange.self, timeout: 60)
    }
}
