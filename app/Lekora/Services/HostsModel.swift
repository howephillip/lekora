import Foundation
import Combine

/// One of your agents, on one of your computers: two computers can both have "default".
public struct AgentKey: Hashable, Codable, Sendable {
    public let instanceId: String
    public let profileId: String
}

/// A pairing link that was opened: tapped in another app, on a web page or in a message, or scanned with the
/// Camera app. Anyone can make one, so nothing is connected until you say so (docs/multiple-instances.md).
struct PairingQuestion: Identifiable, Equatable, Sendable {
    let id = UUID()
    let payload: String
    /// The paired instance whose place this link would take.
    let replaces: String?
    /// Where the link leads. It doesn't carry the instance's name.
    let place: String

    var title: String { replaces.map { "Replace \($0)?" } ?? "Connect to a New Hermes Instance?" }
    var action: String { replaces == nil ? "Connect" : "Replace" }
    var message: String {
        if let replaces {
            return "This iPhone is already paired with \(replaces). This link puts the Hermes instance at \(place) in its place: what you write to \(replaces) then goes there. Only replace it if you just made this link on \(replaces) yourself."
        }
        return "This link leads to the Hermes instance at \(place). You'll see its name once it's connected. Only connect if you made this link yourself."
    }

    /// The link's addresses without the technical parts: "192.168.1.20, pi.tail1.ts.net".
    static func place(_ endpoints: [String]) -> String {
        var hosts: [String] = []
        for endpoint in endpoints {
            let host = URLComponents(string: endpoint)?.host ?? ""
            let shown = String((host.isEmpty ? endpoint : host).prefix(60))
            if !hosts.contains(shown) { hosts.append(shown) }
        }
        let first = hosts.prefix(3).joined(separator: ", ")
        return hosts.count > 3 ? "\(first) and \(hosts.count - 3) more" : first
    }
}

/// Every paired Hermes computer, each with its own connection (docs/multiple-instances.md).
/// One computer going offline doesn't affect the others.
@MainActor
public final class HostsModel: ObservableObject {
    /// Paired computers, oldest pairing first.
    @Published public private(set) var clients: [GatewayClient] = []
    /// A client for pairing the next computer (setup, or "Add Hermes Instance").
    @Published public private(set) var pairing: GatewayClient
    /// Something to tell the user about a computer that was removed (e.g. it no longer
    /// knows this phone).
    @Published public var notice: String?
    /// An opened pairing link that waits for your answer.
    @Published private(set) var question: PairingQuestion?

    private let makeClient: (GatewayClient.Start) -> GatewayClient
    private var forwarding: [ObjectIdentifier: AnyCancellable] = [:]
    /// Why an instance isn't connected, kept while Lekora tries it again by itself; gone once it's connected.
    @Published private var trouble: [ObjectIdentifier: GatewayConnectionState] = [:]
    private var watching: [ObjectIdentifier: AnyCancellable] = [:]

    public init(keychain: CredentialStore = KeychainManager.shared,
                makeClient: ((GatewayClient.Start) -> GatewayClient)? = nil) {
        let make = makeClient ?? { start in GatewayClient(keychain: keychain, cacheStore: .standard, start: start) }
        self.makeClient = make
        self.pairing = make(.fresh)
        for host in SavedHost.loadAll(from: keychain) { add(make(.saved(host))) }
        // A pairing from before encryption is cleared by its client: say why on the setup screen.
        for client in clients where client.savedHost == nil {
            if case .error(let message) = client.state { notice = message }
        }
        clients.removeAll { $0.savedHost == nil }
        preparePairing()
    }

    // MARK: - Lookup

    public func client(for instanceId: String) -> GatewayClient? {
        clients.first { $0.savedHost?.instanceId == instanceId }
    }

    /// The state to show for an instance. Its own, except while it's tried again after a problem: then still
    /// that problem, so "Not connected" and the reason don't come and go with every try.
    public func shownState(of client: GatewayClient) -> GatewayConnectionState {
        switch client.state {
        case .probing, .pairing, .connecting: return trouble[ObjectIdentifier(client)] ?? client.state
        default: return client.state
        }
    }

    /// More than one computer: agents show which computer they're on.
    public var hasSeveral: Bool { clients.count > 1 }

    /// Every agent this phone uses, on every computer, most recent conversation first
    /// (each computer's own order breaks ties: agents with no messages keep it).
    public var agentsByRecency: [(key: AgentKey, client: GatewayClient, profile: ProfileData)] {
        let all = clients.flatMap { client in
            client.agentsByRecency.enumerated().map { index, profile in
                (key: AgentKey(instanceId: client.savedHost?.instanceId ?? "", profileId: profile.profile_id),
                 client: client, profile: profile, index: index, newest: client.newestActivity(for: profile.profile_id))
            }
        }
        return all.sorted { a, b in
            switch (a.newest, b.newest) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                if a.index != b.index { return a.index < b.index }
                return (clients.firstIndex { $0 === a.client } ?? 0) < (clients.firstIndex { $0 === b.client } ?? 0)
            }
        }.map { (key: $0.key, client: $0.client, profile: $0.profile) }
    }

    // MARK: - Chats everywhere (docs/continuity.md)

    /// Every connected instance's chats with these words, merged newest first. An instance
    /// that doesn't answer is left out; the others still show.
    public func searchChats(_ query: String) async -> [ChatSessionInfo] {
        let connected = clients.filter { if case .connected = $0.state { return true } else { return false } }
        var all: [ChatSessionInfo] = []
        await withTaskGroup(of: [ChatSessionInfo].self) { group in
            for client in connected {
                group.addTask { (try? await client.searchEveryAgent(query)) ?? [] }
            }
            for await results in group { all += results }
        }
        return Self.newestFirst(all)
    }

    /// Newest `last_at` first (ties: the newer start, then the id, so the order is stable).
    nonisolated static func newestFirst(_ chats: [ChatSessionInfo]) -> [ChatSessionInfo] {
        chats.sorted { a, b in
            let x = a.last_at ?? a.started_at ?? 0, y = b.last_at ?? b.started_at ?? 0
            if x != y { return x > y }
            return a.id < b.id
        }
    }

    /// Refreshes Home's chats on every connected instance.
    public func loadOverviews() async {
        await withTaskGroup(of: Void.self) { group in
            for client in clients {
                if case .connected = client.state {
                    group.addTask { await client.loadOverview() }
                    group.addTask { await client.loadProjects() }
                }
            }
        }
    }

    // MARK: - Connections

    /// Connects every computer that isn't connected (launch, coming back to the app).
    public func resumeAll() async {
        await withTaskGroup(of: Void.self) { group in
            for client in clients {
                group.addTask { await client.resumeSavedSession() }
            }
        }
    }

    public func saveCachesNow() {
        for client in clients { client.saveCacheNow() }
    }

    /// A `lekora-pair://` link was opened. It asks first: the tap may have been on someone else's link, and one
    /// with a paired instance's id would replace that pairing. (Scanning and pasting in setup go straight to
    /// `pairing`: that's you doing it.) A newer link takes an older question's place.
    public func openedPairingLink(_ payload: String) {
        // Only to word the question; whether the link is safe to use is checked when it's used.
        guard let link = try? PairingLink.parse(payload, requireTLS: false) else {
            pairing.handlePairingPayload(payload)  // connects nothing: setup says what's wrong with the link
            return
        }
        question = PairingQuestion(payload: payload,
                                   replaces: client(for: link.instanceId)?.savedHost?.instanceName,
                                   place: PairingQuestion.place(link.endpoints))
    }

    /// Your answer to `question`. One to a question that's no longer there does nothing.
    func answer(_ asked: PairingQuestion, connect: Bool) {
        guard question?.id == asked.id else { return }
        question = nil
        if connect { pairing.handlePairingPayload(asked.payload) }
    }

    /// Asks the computer to revoke this phone, then forgets it here. Returns a message
    /// when the computer couldn't be reached.
    @discardableResult
    public func forget(_ client: GatewayClient) async -> String? {
        let name = client.savedHost?.instanceName ?? "the Hermes instance"
        let outcome = await client.forgetHost()
        remove(client)
        if outcome == .hostUnreachable {
            return "This iPhone forgot \(name), but couldn't reach it to remove this iPhone from its list. Running `hermes lekora devices` where it runs can revoke it."
        }
        return nil
    }

    // MARK: - Private

    private func preparePairing() {
        pairing.onPaired = { [weak self] client in self?.paired(client) }
    }

    /// A pairing succeeded: the computer joins the list (replacing an older pairing of the
    /// same computer), and a new client waits for the next one.
    private func paired(_ client: GatewayClient) {
        guard let id = client.savedHost?.instanceId else { return }
        if let old = self.client(for: id), old !== client {
            old.shutDown()
            remove(old)
        }
        client.onPaired = nil
        add(client)
        notice = nil
        pairing = makeClient(.fresh)
        preparePairing()
    }

    private func add(_ client: GatewayClient) {
        clients.append(client)
        client.palettesTakenElsewhere = { [weak self, weak client] in
            guard let self, let client else { return [] }
            return self.palettesBefore(client)
        }
        // (Not the state it starts with: "disconnected" then only means it wasn't tried yet.)
        watching[ObjectIdentifier(client)] = client.$state.dropFirst().sink { [weak self, id = ObjectIdentifier(client)] state in
            switch state {
            case .disconnected, .error: self?.trouble[id] = state
            case .connected: self?.trouble[id] = nil
            case .probing, .pairing, .connecting: break
            }
        }
        // Views watch this model; pass each computer's changes on, and drop a computer
        // that forgot itself (it no longer knows this phone).
        forwarding[ObjectIdentifier(client)] = client.objectWillChange.sink { [weak self, weak client] _ in
            self?.objectWillChange.send()
            Task { @MainActor [weak self, weak client] in
                guard let self, let client, self.clients.contains(where: { $0 === client }),
                      client.savedHost == nil, !client.isForgetting else { return }
                if case .error(let message) = client.state { self.notice = message }
                self.remove(client)
            }
        }
    }

    private func remove(_ client: GatewayClient) {
        forwarding[ObjectIdentifier(client)] = nil
        watching[ObjectIdentifier(client)] = nil
        trouble[ObjectIdentifier(client)] = nil
        clients.removeAll { $0 === client }
    }

    private func palettesBefore(_ client: GatewayClient) -> Set<Int> {
        guard let index = clients.firstIndex(where: { $0 === client }) else { return [] }
        // One pass in pairing order. Asking each client for its own `avatarPalettes` would ask all the ones
        // before it again, doubling the work with every instance (Home froze with 17 saved).
        return clients[..<index].reduce(into: Set<Int>()) { taken, earlier in
            taken.formUnion(LKAgentLook.assignPalettes(earlier.profiles.map(\.profile_id), avoiding: taken).values)
        }
    }
}
