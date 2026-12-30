import Foundation

// MARK: - Setup (docs/setup-wizard.md, protocol.md §38)
// What the plugin says about the agents' AI models, and what setup asks it to do. A key goes one way, to the Hermes
// computer: this phone never keeps, writes down or prints it.

/// An agent and the model it thinks with. `state` isn't proof that it answers: `setup.test` is.
struct SetupAgent: Codable, Equatable, Hashable, Identifiable, Sendable {
    enum Readiness: Equatable { case ready, noKey, none }

    var profile_id: String
    var name: String
    /// `ready`, `no_key` or `none`.
    var state: String
    var provider = ""
    var provider_name = ""
    var model = ""

    var id: String { profile_id }

    /// A word this app doesn't know doesn't count as ready.
    var readiness: Readiness {
        switch state {
        case "ready": return .ready
        case "no_key": return .noKey
        default: return .none
        }
    }
}

extension SetupAgent {
    /// Only who it is and its state have to be said.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) throws -> String { try values.decodeIfPresent(String.self, forKey: key) ?? "" }
        let id = try values.decode(String.self, forKey: .profile_id)
        let name = try text(.name)
        self.init(profile_id: id, name: name.isEmpty ? id : name, state: try values.decode(String.self, forKey: .state),
                  provider: try text(.provider), provider_name: try text(.provider_name), model: try text(.model))
    }
}

/// A company or program that runs AI models, and how it's connected.
struct SetupProvider: Codable, Equatable, Hashable, Identifiable, Sendable {
    enum How: Equatable { case key, signIn, address, terminal }

    var id: String
    var name: String
    var how: String
    /// The name Keys lists its key under.
    var key_name: String?
    /// Where to get a key.
    var url: String?
    var popular: Bool?
    /// At least one agent can use it now.
    var ready: Bool?

    /// What this app doesn't know is left to the terminal.
    var way: How {
        switch how {
        case "key": return .key
        case "sign_in": return .signIn
        case "address": return .address
        default: return .terminal
        }
    }
    var isReady: Bool { ready == true }
}

/// Something more the agents can do, once a service for it is set up.
struct SetupExtra: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// `voices`, `live_calls` or `pictures`.
    var id: String
    var on: Bool
    /// The services that turn it on now, by name.
    var by: [String]?
}

/// `setup.status.result`.
struct SetupStatus: Codable, Equatable, Sendable {
    var hermes: String?
    var plugin: String?
    var agents: [SetupAgent]
    var extras: [SetupExtra]?
}

struct SetupProvidersResult: Codable, Equatable, Sendable { var providers: [SetupProvider] }

struct SetupModelChoice: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String
    var name: String
    var recommended: Bool

    init(id: String, name: String? = nil, recommended: Bool = false) {
        self.id = id
        self.name = name.flatMap { $0.isEmpty ? nil : $0 } ?? id
        self.recommended = recommended
    }

    /// Also just a model's id, as a server lists them.
    init(from decoder: Decoder) throws {
        if let id = try? decoder.singleValueContainer().decode(String.self) {
            self.init(id: id)
            return
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try values.decode(String.self, forKey: .id),
                  name: try values.decodeIfPresent(String.self, forKey: .name),
                  recommended: try values.decodeIfPresent(Bool.self, forKey: .recommended) ?? false)
    }
}

struct SetupModelsResult: Codable, Equatable, Sendable { var models: [SetupModelChoice] }

/// `setup.address.result`: the address as it answered, and what it has.
struct SetupAddressResult: Codable, Equatable, Sendable {
    var address: String
    var models: [SetupModelChoice]
}

struct SetupKeyResult: Codable, Equatable, Sendable {
    /// false: the provider couldn't be asked, and the key is saved.
    var checked: Bool
    var failed: [String]?
    /// Agents that only use it after Hermes restarts.
    var restart: [String]?
}

struct SetupSignIn: Codable, Equatable, Sendable {
    var session: String
    var code: String
    var url: String
    var expires_in: Double?
}

struct SetupSignInStatus: Codable, Equatable, Sendable {
    /// `waiting`, `done`, `failed` or `expired`.
    var state: String
    var reason: String?
}

struct SetupChooseResult: Codable, Equatable, Sendable {
    struct Failure: Codable, Equatable, Sendable {
        var profile_id: String
        var reason: String
    }

    var agents: [SetupAgent]
    var failed: [Failure]?
}

struct SetupTestResult: Codable, Equatable, Sendable {
    var ok: Bool
    var seconds: Double?
    /// `key`, `credit`, `model`, `busy`, `unreachable` or `other`.
    var problem: String?
    var reason: String?
}

/// `setup.key`. Printing one shows nothing of it.
struct SetupKeyRequest: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let provider: String
    let value: String
    let agents: [String]

    var description: String { "SetupKeyRequest(hidden)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// `setup.address`. Not printed either: an address can have a password in it.
struct SetupAddressRequest: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let address: String

    var description: String { "SetupAddressRequest(hidden)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// `setup.choose`. `address` only for a server without a key.
struct SetupChooseRequest: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let provider: String
    let model: String
    let agents: [String]
    var address: String?

    var description: String { "SetupChooseRequest(hidden)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

private struct SetupSignInStart: Codable, Sendable {
    let provider: String
    let agents: [String]
}

private struct SetupSessionRef: Codable, Sendable { let session: String }

private struct SetupModelsRequest: Codable, Sendable {
    let provider: String
    let profile_id: String
}

private struct SetupTestRequest: Codable, Sendable { let profile_id: String }

extension GatewayClient {
    // Like Keys' requests: each is sent now or not at all (never the outbox), and nothing of it is cached.

    func setupStatus() async throws -> SetupStatus {
        try await request(type: "setup.status", data: EmptyData(), reply: SetupStatus.self, timeout: 45)
    }

    func setupProviders() async throws -> [SetupProvider] {
        try await request(type: "setup.providers", data: EmptyData(), reply: SetupProvidersResult.self, timeout: 45).providers
    }

    func setupKey(_ provider: String, value: String, for agents: [String]) async throws -> SetupKeyResult {
        try await request(type: "setup.key", data: SetupKeyRequest(provider: provider, value: value, agents: agents),
                          reply: SetupKeyResult.self, timeout: 60)
    }

    func setupSignIn(_ provider: String, for agents: [String]) async throws -> SetupSignIn {
        try await request(type: "setup.sign_in.start", data: SetupSignInStart(provider: provider, agents: agents),
                          reply: SetupSignIn.self, timeout: 45)
    }

    func setupSignInStatus(_ session: String) async throws -> SetupSignInStatus {
        try await request(type: "setup.sign_in.status", data: SetupSessionRef(session: session),
                          reply: SetupSignInStatus.self, timeout: 20)
    }

    func cancelSetupSignIn(_ session: String) async {
        _ = try? await request(type: "setup.sign_in.cancel", data: SetupSessionRef(session: session),
                               reply: EmptyData.self, timeout: 10)
    }

    func setupAddress(_ address: String) async throws -> SetupAddressResult {
        try await request(type: "setup.address", data: SetupAddressRequest(address: address),
                          reply: SetupAddressResult.self, timeout: 45)
    }

    func setupModels(_ provider: String, for agent: String) async throws -> [SetupModelChoice] {
        try await request(type: "setup.models", data: SetupModelsRequest(provider: provider, profile_id: agent),
                          reply: SetupModelsResult.self, timeout: 60).models
    }

    func setupChoose(_ model: String, of provider: String, for agents: [String], address: String?) async throws -> SetupChooseResult {
        try await request(type: "setup.choose",
                          data: SetupChooseRequest(provider: provider, model: model, agents: agents, address: address),
                          reply: SetupChooseResult.self, timeout: 60)
    }

    /// Hermes gives it 60 seconds at most.
    func setupTest(_ agent: String) async throws -> SetupTestResult {
        try await request(type: "setup.test", data: SetupTestRequest(profile_id: agent), reply: SetupTestResult.self,
                          timeout: 80)
    }

    /// For the card in a chat (`SetupNoModelCard`): asked when a chat opens, never on a timer, and not again for an
    /// agent that's ready unless a key changed or Lekora reconnected since.
    func loadSetupAgent(_ agent: String) async {
        let changes = keysChanges
        guard hasSetup, isOnline, setupAgents[agent]?.readiness != .ready || setupAgentsAsOf != changes,
              let status = try? await setupStatus() else { return }
        setupAgents = Dictionary(status.agents.map { ($0.profile_id, $0) }, uniquingKeysWith: { a, _ in a })
        setupAgentsAsOf = changes
    }
}

// MARK: - Your own address

/// The address typed in My Own Setup: a name or an IP, and maybe a port.
struct SetupOwnAddress: Equatable, Sendable {
    let host: String
    /// nil: the port in the pairing code.
    let port: Int?

    enum Problem: Error, Equatable { case empty, address, port }

    /// Forgiving about what's pasted: "https://nas.example.com:8443/" is its name and its port.
    init(address: String, port: String = "") throws {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        text = String(text.prefix { !"/?#".contains($0) })
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        guard !text.isEmpty else { throw Problem.empty }

        var written = ""  // the port after the name
        if text.hasPrefix("["), let end = text.firstIndex(of: "]") {
            written = String(text[text.index(after: end)...])
            guard written.isEmpty || written.hasPrefix(":") else { throw Problem.address }
            text = String(text[text.index(after: text.startIndex)..<end])
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            written = String(text[colon...])
            text = String(text[..<colon])
        }
        guard Self.isHost(text) else { throw Problem.address }
        host = text.lowercased()

        let typed = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = typed.isEmpty ? String(written.dropFirst()) : typed
        if chosen.isEmpty {
            self.port = nil
        } else {
            guard chosen.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(chosen), (1...65535).contains(number) else {
                throw Problem.port
            }
            self.port = number
        }
    }

    private static func isHost(_ text: String) -> Bool {
        if text.contains(":") {  // IPv6
            var address = in6_addr()
            return inet_pton(AF_INET6, String(text.prefix { $0 != "%" }), &address) == 1
        }
        return (1...253).contains(text.count) && !text.hasPrefix(".") && !text.hasPrefix("-") && !text.contains("..")
            && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }
    }

    /// As one of the code's addresses, with this name (and port) in place of theirs.
    func endpoint(like others: [String]) -> String? {
        let encrypted = others.first { $0.lowercased().hasPrefix("wss://") }
        guard let model = encrypted ?? others.first, var parts = URLComponents(string: model) else { return nil }
        parts.host = host.contains(":") ? "[\(host)]" : host
        if let port { parts.port = port }
        return parts.string
    }
}

// MARK: - Links

enum SetupLinks {
    static let hermes = URL(string: "https://hermes-agent.nousresearch.com/docs")!
    static let tailscaleDownload = URL(string: "https://tailscale.com/download")!

    /// A page the plugin names, only when it's an ordinary https one.
    static func safe(_ link: String?) -> URL? {
        guard let link, let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", let host = url.host(), !host.isEmpty,
              url.user() == nil, url.password() == nil else { return nil }
        return url
    }
}
