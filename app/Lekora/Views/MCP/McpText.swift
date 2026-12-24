import SwiftUI

// What the MCP pages say and in what order (docs/mcp.md), apart from the views so it can be tested.

struct McpFailure: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

/// The list: what needs you first, then what's ready, then what's off.
enum McpList {
    enum State: Int, CaseIterable {
        case needsSignIn, on, off

        var title: String {
            switch self {
            case .needsSignIn: return "Needs You"
            case .on: return "Ready to Use"
            case .off: return "Off"
            }
        }
    }

    /// Below these there's nothing to search or filter.
    static let searchFrom = 6
    static let filterFrom = 3

    /// The agents that have it, or only the one chosen.
    static func agents(_ server: McpServer, only agent: String? = nil) -> [McpServer.Agent] {
        server.agents.filter { agent == nil || $0.profile_id == agent }
    }

    /// Agents that want to use it but still have to sign in. Where it's switched off, nobody is waiting.
    static func needing(_ server: McpServer, only agent: String? = nil) -> [String] {
        agents(server, only: agent).filter { $0.enabled && $0.signed_in == false }.map(\.profile_id)
    }

    static func state(_ server: McpServer, only agent: String? = nil) -> State {
        if !needing(server, only: agent).isEmpty { return .needsSignIn }
        return agents(server, only: agent).contains(where: \.enabled) ? .on : .off
    }

    /// Every server that matches, in its group, by name.
    static func groups(_ servers: [McpServer], only agent: String? = nil, query: String = "") -> [(state: State, servers: [McpServer])] {
        let shown = servers.filter { (agent == nil || !agents($0, only: agent).isEmpty) && matches($0, query) }
        let by = Dictionary(grouping: shown) { state($0, only: agent) }
        return State.allCases.compactMap { state in
            by[state].map { (state, $0.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) }
        }
    }

    static func matches(_ server: McpServer, _ query: String) -> Bool {
        matches("\(server.name) \(LKMcpText.title(server.name)) \(server.description) \(LKMcpText.origin(server.source))", query)
    }

    /// Every word of the search is somewhere in it.
    static func matches(_ text: String, _ query: String) -> Bool {
        let text = text.lowercased()
        return query.lowercased().split(whereSeparator: \.isWhitespace).allSatisfy { text.contains($0) }
    }

    /// How many servers each agent has.
    static func counts(_ servers: [McpServer]) -> [String: Int] {
        servers.flatMap(\.agents).reduce(into: [:]) { $0[$1.profile_id, default: 0] += 1 }
    }

    /// The agent to test with: one that uses it and is signed in, if there is one.
    static func tester(_ server: McpServer) -> String? {
        (server.agents.first { $0.enabled && $0.signed_in != false } ?? server.agents.first(where: \.enabled) ?? server.agents.first)?.profile_id
    }

    /// What can be added first, as the registry had them otherwise.
    static func usableFirst(_ results: [McpRegistryResult]) -> [McpRegistryResult] {
        results.filter(\.runnable) + results.filter { !$0.runnable }
    }
}

enum LKMcpText {
    static func tools(_ count: Int) -> String { count == 1 ? "1 tool" : "\(count) tools" }

    static func source(_ source: String) -> String {
        switch source {
        case "catalog": return "Hermes Catalog (vetted by Nous)"
        case "registry": return "Public Registry (not vetted)"
        case "plugin": return "A Hermes plugin"
        default: return "Added by you"
        }
    }

    /// The same, short, for a card.
    static func origin(_ source: String) -> String {
        switch source {
        case "catalog": return "Hermes Catalog"
        case "registry": return "Public Registry"
        case "plugin": return "Hermes plugin"
        default: return "Added by you"
        }
    }

    static func originSymbol(_ source: String) -> String {
        switch source {
        case "catalog": return "checkmark.seal.fill"
        case "registry": return "globe"
        case "plugin": return "puzzlepiece.extension.fill"
        default: return "person.fill"
        }
    }

    private static let spelled = ["paypal": "PayPal", "github": "GitHub", "gitlab": "GitLab", "deepwiki": "DeepWiki", "youtube": "YouTube",
                                  "openai": "OpenAI", "clickup": "ClickUp", "hubspot": "HubSpot", "n8n": "n8n", "mcp": "MCP", "api": "API",
                                  "aws": "AWS", "ai": "AI", "sql": "SQL", "crm": "CRM", "pdf": "PDF"]

    /// "my-tools" as people write it: "My Tools".
    static func title(_ name: String) -> String {
        guard name == name.lowercased() else { return name }
        let words = name.split { "-_ ".contains($0) }.map { spelled[String($0)] ?? $0.prefix(1).uppercased() + $0.dropFirst() }
        return words.isEmpty ? name : words.joined(separator: " ")
    }

    /// What it is, for one without a description.
    static func about(_ server: McpServer) -> String {
        if !server.description.isEmpty { return server.description }
        if let host = server.url.flatMap(URL.init(string:))?.host() { return "Tools from \(host)" }
        if let program = server.command?.split(separator: " ").first { return "A program on your Hermes instance (\(program))" }
        return "Extra tools for your agents"
    }

    /// "Atlas", "Atlas and Coder", "3 agents".
    static func names(_ names: [String]) -> String {
        switch names.count {
        case 0: return "No agent"
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return "\(names.count) agents"
        }
    }

    static func signInWords(_ agents: [String]) -> String {
        agents.count == 1 ? "\(agents[0]) can't use it until you sign in to your account."
            : "\(names(agents)) can't use it until you sign in. You sign in once for \(agents.count == 2 ? "both" : "all of them")."
    }

    /// "On for 2 of 3 agents" of those that have it.
    static func onWords(_ server: McpServer) -> String {
        let on = server.agents.filter(\.enabled).count, all = server.agents.count
        if on == 0 { return "No agent can use it now. Turn it on below." }
        if on < all { return "On for \(on) of the \(all) agents that have it." }
        return all == 1 ? "On for 1 agent." : "On for \(all) agents."
    }

    /// Under an agent's name on a server's page.
    static func access(_ agent: McpServer.Agent?) -> String {
        guard let agent else { return "Doesn't have it" }
        if !agent.enabled { return agent.signed_in == false ? "Off, not signed in" : "Off" }
        if agent.signed_in == false { return "Not signed in" }
        let words = agent.tools.split(separator: " ")
        guard let count = words.first.flatMap({ Int($0) }) else { return "Can use all its tools" }
        return agent.tools.hasSuffix("left out") ? "All its tools but \(count)" : "Can use \(tools(count))"
    }

    /// What adding one from the catalog takes.
    static func setup(_ entry: McpCatalogEntry) -> String {
        if entry.preregistered == true { return "Set up on your Hermes instance" }
        if entry.auth == "oauth" { return "Needs a sign-in" }
        if entry.needs.contains(where: \.secret) { return "Needs a key" }
        return entry.needs.contains(where: \.required) ? "Needs a setting" : "Nothing to set up"
    }

    static func failure(_ test: McpTestResult) -> String {
        if test.sign_in == true { return "It needs you to sign in" }
        switch test.failure {
        case "server_start_failed": return "It couldn't start on your Hermes instance"
        case "config_invalid": return "Its address or command isn't right"
        case "missing_credentials": return "A key it needs is missing"
        case "auth_required": return "It didn't accept the key or sign-in"
        default: return "It didn't answer"
        }
    }

    /// Who has it already, on a catalog card.
    static func added(_ count: Int, of all: Int) -> String {
        count >= all ? "Added" : "Added for \(count == 1 ? "1 agent" : "\(count) agents")"
    }

    /// Why a registry server can't be added here.
    static func cantRun(_ reason: String?) -> String {
        "Can't run here: " + (reason ?? "it doesn't say how to run it").replacingOccurrences(of: "Hermes machine", with: "Hermes instance")
    }

    /// An error in the app's words where it has its own; else Hermes' reason.
    static func problem(_ error: Error) -> String {
        switch (error as? HostError)?.code {
        case "TIMEOUT": return "Your Hermes instance didn't answer in time. Try again."
        case "DISCONNECTED": return "Not connected to your Hermes instance."
        default: return error.localizedDescription
        }
    }
}

/// How adding went.
enum McpOutcome: Equatable {
    case ready(Int), signIn, signedIn, noAnswer, added, alreadyThere, failed

    init(_ result: McpChangeResult, signedIn: Bool) {
        if result.added.isEmpty {
            self = result.failed.isEmpty ? .alreadyThere : .failed
        } else if signedIn {
            self = .signedIn
        } else if let test = result.test {
            self = test.ok ? .ready(test.tools?.count ?? 0) : test.sign_in == true ? .signIn : .noAnswer
        } else {
            self = .added
        }
    }
}

/// Adding your own: what's typed, made ready for Hermes.
enum McpForm {
    struct Setting: Identifiable, Equatable {
        var id = UUID()
        var name = ""
        var value = ""
    }

    /// Hermes' names are lowercase with dashes: "My Tools" is "my-tools".
    static func name(_ typed: String) -> String {
        typed.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: "-")
    }

    static func nameProblem(_ typed: String) -> String? {
        let name = name(typed)
        guard !name.isEmpty, name.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,47}/) == nil else { return nil }
        return name.count > 48 ? "That's too long: up to 48 letters." : "Use letters, digits, - and _ only, starting with a letter or digit."
    }

    static func addressProblem(_ typed: String) -> String? {
        let url = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, !url.hasPrefix("https://"), !url.hasPrefix("http://") else { return nil }
        return "The address starts with https://"
    }

    /// Pasted lines, one "NAME=value" each.
    static func settings(_ text: String) -> [Setting] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].isEmpty, !parts[0].hasPrefix("#") else { return nil }
            return Setting(name: parts[0], value: parts[1])
        }
    }

    static func env(_ settings: [Setting]) -> [String: String]? {
        let env = settings.reduce(into: [String: String]()) { env, setting in
            let name = setting.name.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !setting.value.isEmpty { env[name] = setting.value }
        }
        return env.isEmpty ? nil : env
    }

    /// Its maker's page, only over https.
    static func page(_ result: McpRegistryResult) -> URL? {
        [result.repository, result.website].lazy.compactMap { $0.flatMap(URL.init(string:)) }.first { $0.scheme == "https" && $0.host() != nil }
    }
}
