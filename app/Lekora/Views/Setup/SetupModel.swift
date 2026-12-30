import Combine
import Foundation

/// What setup's pages after pairing know and are doing (docs/setup-wizard.md): what Hermes has, the model being
/// chosen, and how the test message went. Never a key: that's only in its field.
@MainActor
final class SetupModel: ObservableObject {
    /// Choosing a model, from Use This Model to the test message's answer.
    enum Work: Equatable {
        case idle
        case saving
        /// It's saved, but the key only counts once Hermes has restarted.
        case needsRestart
        case testing
        case answered(Double?)
        case failed(SetupTestProblem)

        var isBusy: Bool { self == .saving || self == .testing }
    }

    @Published var path: [SetupStep] = []
    @Published private(set) var status: SetupStatus?
    @Published private(set) var statusProblem: String?
    @Published private(set) var isLoadingStatus = false
    @Published private(set) var providers: [SetupProvider]?
    @Published private(set) var providersProblem: String?
    @Published private(set) var work: Work = .idle
    /// Something to know on Model: a key that couldn't be checked, an agent it wasn't saved for.
    @Published private(set) var note: String?
    /// How many of Checking's rows have been ticked: they go one by one, once.
    @Published var ticked = 0
    /// The agents the model being chosen is for: worked out before a key is saved or someone signs in, and kept until
    /// it's chosen. A new key alone can turn an agent `ready` with Hermes' example model, which nobody picked.
    @Published private(set) var targets: [String] = []
    /// Counts providers connected: a page of models reads them again.
    @Published private(set) var connections = 0
    /// The models a server at an address said it has, by provider.
    private(set) var servers: [String: SetupAddressResult] = [:]
    /// Agents that use a new key only after a restart.
    @Published private(set) var waitsForRestart = false

    private weak var gateway: GatewayClient?
    /// Counts changes of what's being tested: an answer to an older question is dropped.
    private var round = 0
    private var testedAgent: String?
    private var watching: Set<AnyCancellable> = []

    init(gateway: GatewayClient) {
        self.gateway = gateway
        // Another run of Hermes: what waited for it holds now.
        gateway.$hermesBoot.compactMap { $0 }.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.restarted() }
        }.store(in: &watching)
    }

    // MARK: What Hermes has

    var agents: [SetupAgent] { status?.agents ?? [] }
    var finding: SetupFinding? { status.map { SetupFinding.of($0.agents) } }

    func agentName(_ id: String) -> String {
        agents.first { $0.profile_id == id }?.name ?? gateway?.agentName(id) ?? id
    }

    func loadStatus() async {
        guard let gateway, gateway.isOnline, !isLoadingStatus else { return }
        isLoadingStatus = true
        statusProblem = nil
        defer { isLoadingStatus = false }
        do {
            take(try await gateway.setupStatus())
        } catch {
            // A dropped connection has its own notice, and the page asks again once it's back.
            if (error as? HostError)?.code != "DISCONNECTED" { statusProblem = SetupWords.failure(error) }
        }
    }

    private func take(_ new: SetupStatus) {
        status = new
        gateway?.setupAgents = Dictionary(new.agents.map { ($0.profile_id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func loadProviders() async {
        guard let gateway, gateway.isOnline else { return }
        providersProblem = nil
        do {
            providers = try await gateway.setupProviders()
        } catch {
            if (error as? HostError)?.code != "DISCONNECTED" { providersProblem = SetupWords.failure(error) }
        }
    }

    // MARK: Choosing

    /// To the list of providers, for the agents without a model and those in `changing`.
    func chooseProvider(changing: [String] = []) {
        targets = SetupTargets.of(agents, changing: changing)
        stopTest()
        note = nil
        path.append(.providers)
    }

    /// Straight to one provider's page (its key is missing, or didn't work); the list when it isn't known.
    func connect(_ providerId: String, for agents: [String]) async {
        targets = SetupTargets.of(self.agents, changing: agents)
        if providers == nil { await loadProviders() }
        stopTest()
        note = nil
        if let provider = providers?.first(where: { $0.id == providerId }) {
            path.append(.connect(provider))
        } else {
            path.append(.providers)
        }
    }

    /// Straight to one provider's models.
    func chooseModel(of providerId: String, for agents: [String]) async {
        targets = SetupTargets.of(self.agents, changing: agents)
        if providers == nil { await loadProviders() }
        stopTest()
        note = nil
        if let provider = providers?.first(where: { $0.id == providerId }) {
            path.append(.chosen(provider))
        } else {
            path.append(.providers)
        }
    }

    /// Set Up a Model in a chat: for its agent, and any other without one.
    func aim(at agents: [String]) {
        targets = self.agents.isEmpty ? agents : SetupTargets.of(self.agents, changing: agents)
    }

    /// Another key, or signing in again, from its models.
    func reconnect(_ provider: SetupProvider) {
        stopTest()
        note = nil
        path.append(.connect(provider))
    }

    func open(_ provider: SetupProvider) {
        note = nil
        stopTest()
        path.append(.chosen(provider))
    }

    /// Connected: its models take this page's place, so Back goes to the list and not to a key that's done.
    func connected(_ provider: SetupProvider, note: String? = nil) {
        self.note = note
        connections += 1
        stopTest()
        var ready = provider
        ready.ready = true
        if let index = providers?.firstIndex(where: { $0.id == provider.id }) { providers?[index].ready = true }
        if let last = path.last, last == .connect(provider) || last == .connect(ready) { path.removeLast() }
        // Changing the key from its models: back to those.
        if case .models(let open)? = path.last, open.id == provider.id { return }
        path.append(.models(ready))
    }

    /// Saves the key. Returns why it wasn't, in plain words.
    func saveKey(_ value: String, for provider: SetupProvider) async -> String? {
        guard let gateway else { return SetupWords.keyLost }
        let asked = targets
        do {
            let result = try await gateway.setupKey(provider.id, value: value, for: asked)
            let failed = result.failed ?? []
            if failed.count >= asked.count, !failed.isEmpty { return SetupWords.notFor(failed.map(agentName)) }
            if result.restart?.isEmpty == false { waitsForRestart = true }
            var notes: [String] = []
            if !result.checked { notes.append(SetupWords.keyUnchecked) }
            if !failed.isEmpty { notes.append(SetupWords.notFor(failed.map(agentName))) }
            connected(provider, note: notes.isEmpty ? nil : notes.joined(separator: " "))
            return nil
        } catch let error as HostError where error.code == "SETUP_KEY_REFUSED" {
            return SetupWords.keyRefused(provider.name)
        } catch let error as HostError where ["DISCONNECTED", "TIMEOUT"].contains(error.code) {
            return SetupWords.keyLost
        } catch {
            return SetupWords.failure(error)
        }
    }

    /// Asks a server without a key what it has. Returns why it didn't work.
    func connectServer(_ address: String, for provider: SetupProvider) async -> String? {
        guard let gateway else { return SetupWords.failure(HostError(code: "DISCONNECTED", reason: "")) }
        do {
            let answer = try await gateway.setupAddress(address)
            guard !answer.models.isEmpty else { return "It answered, but it has no models yet. Download one there, then try again." }
            servers[provider.id] = answer
            connected(provider)
            return nil
        } catch {
            return SetupWords.failure(error)
        }
    }

    func models(of provider: SetupProvider) async throws -> [SetupModelChoice] {
        if let server = servers[provider.id] { return server.models }
        guard let gateway, let agent = targets.first ?? gateway.profiles.first?.profile_id else { return [] }
        return try await gateway.setupModels(provider.id, for: agent)
    }

    /// The one to start with: what the agent already had from this provider, else the recommended one.
    func firstChoice(of models: [SetupModelChoice], from provider: SetupProvider) -> String? {
        let had = agents.filter { targets.contains($0.profile_id) && $0.provider == provider.id }.map(\.model)
        return models.first { had.contains($0.id) }?.id ?? (models.first(where: \.recommended) ?? models.first)?.id
    }

    /// Use This Model: saves it for `targets`, then sends the test message.
    func use(_ model: String, of provider: SetupProvider) async {
        guard let gateway, !work.isBusy else { return }
        round += 1
        let mine = round
        note = nil  // what it said of the key, the test message now tells
        work = .saving
        do {
            let result = try await gateway.setupChoose(model, of: provider.id, for: targets, address: servers[provider.id]?.address)
            guard mine == round else { return }
            if var now = status {
                for agent in result.agents {
                    if let index = now.agents.firstIndex(where: { $0.profile_id == agent.profile_id }) { now.agents[index] = agent }
                }
                take(now)
            }
            let failed = result.failed ?? []
            let done = targets.filter { id in !failed.contains { $0.profile_id == id } }
            if let first = failed.first {
                let why = "Couldn't set it for \(failed.map { agentName($0.profile_id) }.formatted(.list(type: .and))). \(SetupWords.sentence(first.reason))"
                guard !done.isEmpty else {
                    work = .failed(SetupTestProblem(title: "It Wasn't Saved", words: why, next: .tryAgain))
                    return
                }
                note = why
            }
            testedAgent = done.first
            if waitsForRestart { work = .needsRestart } else { await test(done.first.map { [$0] } ?? []) }
        } catch {
            guard mine == round else { return }
            work = .failed(SetupTestProblem(title: "It Wasn't Saved", words: SetupWords.failure(error), next: .tryAgain))
        }
    }

    // MARK: The test message

    /// One short message to each of `profiles`, stopping at the first that isn't answered.
    func test(_ profiles: [String]) async {
        guard let gateway, !profiles.isEmpty else { return }
        round += 1
        let mine = round
        work = .testing
        var longest: Double?
        for profile in profiles {
            testedAgent = profile
            do {
                let result = try await gateway.setupTest(profile)
                guard mine == round else { return }
                guard result.ok else {
                    let provider = agents.first { $0.profile_id == profile }?.provider_name ?? ""
                    work = .failed(SetupWords.test(result.problem, reason: result.reason, provider: provider))
                    return
                }
                if let seconds = result.seconds { longest = max(longest ?? 0, seconds) }
            } catch {
                guard mine == round else { return }
                work = .failed(SetupTestProblem(title: "The Test Didn't Finish", words: SetupWords.failure(error), next: .tryAgain))
                return
            }
        }
        work = .answered(longest)
    }

    /// Try Again after a test that failed.
    func testAgain() async { if let testedAgent { await test([testedAgent]) } }

    /// The agent the last test was for.
    var tested: SetupAgent? { agents.first { $0.profile_id == testedAgent } }

    /// Away from what was being tested.
    func stopTest() {
        round += 1
        if work != .idle { work = .idle }
    }

    // MARK: Restarting

    /// A key added in Keys' own editor can wait for a restart too.
    func needsRestart() { waitsForRestart = true }

    /// Where Hermes can't be restarted from here, you say when it has been.
    func restartedByHand() { restarted() }

    private func restarted() {
        guard waitsForRestart else { return }
        waitsForRestart = false
        guard work == .needsRestart else { return }
        Task {
            // The connection is just coming back.
            for _ in 0..<150 where gateway?.isOnline != true { try? await Task.sleep(nanoseconds: 200_000_000) }
            if work == .needsRestart { await testAgain() }
        }
    }

    // MARK: The rest

    /// The model answers, or it's left for later: what else there is. Back goes to Checking.
    func showExtras() {
        stopTest()
        path = [.extras]
    }
}
