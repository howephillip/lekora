import Foundation

// Setup's pages and which comes after which (docs/setup-wizard.md). No views here, so it can be tested.

/// How this iPhone will reach Hermes, chosen on Connection.
enum SetupWay: String, Equatable, CaseIterable, Sendable { case tailscale, wifi, own }

/// The pages before pairing.
enum SetupPage: String, Hashable, Sendable {
    case welcome, connection, tailscale, ownAddress, addLekora, scan

    /// Where setup opens. With a reason it's showing again, or a link that's being used already: Scan, with that on
    /// it.
    static func start(hasReason: Bool) -> [SetupPage] { hasReason ? [.scan] : [] }

    /// Adding another instance starts at Connection, without the welcome.
    static func root(adding: Bool) -> SetupPage { adding ? .connection : .welcome }

    func next(_ way: SetupWay) -> SetupPage? {
        switch self {
        case .welcome: return .connection
        case .connection:
            switch way {
            case .tailscale: return .tailscale
            case .wifi: return .addLekora
            case .own: return .ownAddress
            }
        case .tailscale, .ownAddress: return .addLekora
        case .addLekora: return .scan
        case .scan: return nil
        }
    }

    /// "Step 2 of 6": the pages after pairing are the last step.
    func step(adding: Bool) -> (number: Int, of: Int) {
        let number: Int
        switch self {
        case .welcome: number = 1
        case .connection: number = 2
        case .tailscale, .ownAddress: number = 3
        case .addLekora: number = 4
        case .scan: number = 5
        }
        return adding ? (max(number - 1, 1), 5) : (number, 6)
    }
}

/// The pages after pairing, on top of Checking.
enum SetupStep: Hashable, Sendable {
    case providers
    case key(SetupProvider)
    case signIn(SetupProvider)
    case address(SetupProvider)
    case terminal(SetupProvider)
    case models(SetupProvider)
    case extras

    /// Where a provider is connected.
    static func connect(_ provider: SetupProvider) -> SetupStep {
        switch provider.way {
        case .key: return .key(provider)
        case .signIn: return .signIn(provider)
        case .address: return .address(provider)
        case .terminal: return .terminal(provider)
        }
    }

    /// Chosen in the list: nothing already done is asked for again. A server's address is: saving its model needs
    /// it, and Hermes doesn't say which one it has.
    static func chosen(_ provider: SetupProvider) -> SetupStep {
        provider.isReady && provider.way != .address ? .models(provider) : connect(provider)
    }
}

/// Agents that think with the same model.
struct SetupModelGroup: Equatable, Identifiable {
    let provider: String
    let model: String
    let agents: [SetupAgent]
    var id: String { "\(provider)|\(model)" }
}

/// What Checking found.
enum SetupFinding: Equatable {
    /// No agent has a model.
    case none
    /// No agent is ready, but one has a model whose provider isn't set up.
    case needsProvider(SetupAgent)
    /// Models that are set up, and the agents without one.
    case found([SetupModelGroup], missing: [SetupAgent])

    static func of(_ agents: [SetupAgent]) -> SetupFinding {
        var groups: [SetupModelGroup] = []
        for agent in agents where agent.readiness == .ready {
            if let index = groups.firstIndex(where: { $0.provider == agent.provider && $0.model == agent.model }) {
                groups[index] = SetupModelGroup(provider: agent.provider, model: agent.model, agents: groups[index].agents + [agent])
            } else {
                groups.append(SetupModelGroup(provider: agent.provider, model: agent.model, agents: [agent]))
            }
        }
        if groups.isEmpty { return agents.first { $0.readiness == .noKey }.map(SetupFinding.needsProvider) ?? .none }
        return .found(groups, missing: agents.filter { $0.readiness != .ready })
    }
}

enum SetupTargets {
    /// Whom a new model is for: every agent that has none that works, and those whose model is being changed. When
    /// neither says anyone, all of them.
    static func of(_ agents: [SetupAgent], changing: [String] = []) -> [String] {
        let wanted = agents.filter { $0.readiness != .ready || changing.contains($0.profile_id) }.map(\.profile_id)
        return wanted.isEmpty ? agents.map(\.profile_id) : wanted
    }
}
