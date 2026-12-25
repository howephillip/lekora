import SwiftUI

/// One server (docs/mcp.md): how it's doing, whether it answers, which agents have it, and where it lives.
struct McpDetailView: View {
    @ObservedObject var gateway: GatewayClient
    let name: String
    var changed: () -> Void = {}

    @State private var server: McpServer?
    @State private var failure: String?
    /// No agent has it any more.
    @State private var gone = false
    @State private var busy: Set<String> = []
    /// What went wrong for an agent, shown in its row.
    @State private var problems: [String: String] = [:]
    @State private var problem: String?
    @State private var removing: String?
    @State private var test: McpTestResult?
    @State private var testing = false
    @State private var toast: LKToast?
    @State private var changes = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var title: String { LKMcpText.title(name) }

    var body: some View {
        page
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("Remove \(title) from \(removing.map(gateway.agentName) ?? "")?",
                                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible) {
                Button("Remove", role: .destructive) { if let removing { remove(from: removing) } }
            } message: {
                Text("Its settings are backed up on the Hermes instance first.")
            }
            // Again when the connection is back: what's shown may be old by then.
            .task(id: gateway.isOnline) { if gateway.isOnline || server == nil { await load(quietly: true) } }
            .refreshable { await load() }
            .sensoryFeedback(.success, trigger: changes)
            .lkToast($toast)
    }

    private var page: some View {
        LKPage {
            if let server {
                McpTitle(tile: McpTile(name: server.name, size: 60, faded: McpList.state(server) == .off), title: title,
                         words: LKMcpText.about(server)) {
                    McpOrigin(source: server.source)
                }
                state(server)
                if server.source == "registry" { McpCaution.notVetted }
                LKSectionTitle("Agents")
                LKRowsCard {
                    ForEach(gateway.profiles) { profile in
                        agentRow(server, profile.profile_id, server.agents.first { $0.profile_id == profile.profile_id })
                    }
                }
                LKSectionNote(server.source == "plugin" ? "A Hermes plugin manages this server, so it can't be changed here."
                              : "Adding it to another agent shares its keys and sign-in on your Hermes instance. Changes reach open chats on their next message.")
                LKSectionTitle("Details")
                details(server)
            } else if gone {
                LKEmpty("No Agent Has It Now", "You can add \(title) again from the MCP Servers page.", symbol: "puzzlepiece.extension")
            } else if let failure {
                LKEmpty.failed("Couldn't Load It", failure) { Task { await load() } }
            } else {
                LKLoading()
            }
        }
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: server)
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: test)
    }

    // MARK: - How it's doing

    private func state(_ server: McpServer) -> some View {
        let needing = McpList.needing(server)
        let state = McpList.state(server)
        let failed = test?.ok == false
        return VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Label {
                Text(state == .needsSignIn ? "Sign In Needed" : state == .off ? "Off" : test.map { $0.ok ? "Working" : "Not Working" } ?? "On")
            } icon: {
                Image(systemName: state == .needsSignIn ? "person.badge.key.fill" : state == .off ? "power"
                      : failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(state == .off ? .secondary : state == .needsSignIn || failed ? LK.Palette.warning : LK.Palette.success)
            }
            .font(LK.Typography.title)
            .accessibilityAddTraits(.isHeader)
            Text(state == .needsSignIn ? LKMcpText.signInWords(needing.map(gateway.agentName)) : LKMcpText.onWords(server))
                .font(LK.Typography.subheadline).foregroundStyle(.secondary)
            if let problem { LKNotice(.warning, problem) }
            LKFlow(spacing: 8, lineSpacing: 2) {
                if let first = needing.first { signIn(server, first, sharing: Array(needing.dropFirst())) }
                LKPillButton(testing ? "Testing…" : "Test Connection", systemImage: "bolt.horizontal.fill") { runTest(server) }
                    .disabled(testing || server.agents.isEmpty)
            }
            .mcpOneLine()
            if testing {
                HStack(spacing: LK.Spacing.sm) { ProgressView(); Text("Asking the server what it can do…") }
                    .font(LK.Typography.subheadline).foregroundStyle(.secondary)
            } else if let test {
                Divider()
                McpTestReport(test: test)
            }
        }
        .lkSoftCard(padding: 16, tint: state == .needsSignIn || failed && state == .on ? LK.Palette.warning : nil)
    }

    private func signIn(_ server: McpServer, _ id: String, sharing: [String] = []) -> some View {
        McpSignInButton(gateway: gateway, name: server.name, profileId: id, shareWith: sharing) { result in
            if result.status == "approved" {
                problem = nil
                changes += 1
                test = result.tools.map { McpTestResult(ok: true, tools: $0, failure: nil, error: nil, sign_in: nil) }
                toast = LKToast(text: "Signed in to \(title)")
            } else {
                problem = result.error ?? "The sign-in didn't finish"
            }
            Task { await load(); changed() }
        }
    }

    // MARK: - Agents

    private func agentRow(_ server: McpServer, _ id: String, _ agent: McpServer.Agent?) -> some View {
        let locked = server.source == "plugin"
        let needing = McpList.needing(server)
        return VStack(alignment: .leading, spacing: 0) {
            LKAgentAccessRow(gateway: gateway, id: id, words: LKMcpText.access(agent),
                             wordsTint: agent?.enabled == true && agent?.signed_in == false ? LK.Palette.warning : nil,
                             faded: agent?.enabled != true, busy: busy.contains(id)) {
                if let agent {
                    // Its own sign-in: one for all of them is at the top. For one that's off, only here.
                    if agent.signed_in == false, needing != [id] { signIn(server, id) }
                    Toggle(gateway.agentName(id), isOn: Binding(get: { agent.enabled }, set: { toggle(id, $0) }))
                        .labelsHidden()
                        .tint(LK.Palette.accent)
                        .disabled(locked)
                    if !locked {
                        Menu {
                            Button("Remove…", systemImage: "trash", role: .destructive) { removing = id }
                        } label: {
                            Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .accessibilityLabel("More for \(gateway.agentName(id))")
                    }
                } else if !locked {
                    LKPillButton("Add", systemImage: "plus") { add(server, to: id) }.disabled(server.agents.isEmpty)
                }
            }
            if let problem = problems[id] {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(LK.Typography.footnote).foregroundStyle(LK.Palette.warning).padding(.bottom, 10)
            }
        }
    }

    // MARK: - Where it lives

    private func details(_ server: McpServer) -> some View {
        LKRowsCard {
            fact("From", LKMcpText.source(server.source))
            fact("Name in Hermes", server.name)
            fact("Access", server.auth == "oauth" ? "Your account, signed in on your Hermes instance"
                 : server.auth == "key" ? "A key, kept on your Hermes instance" : "No key or sign-in")
            if let url = server.url { fact("Address", url, code: true) }
            if let command = server.command { fact("Runs on your Hermes instance", command, code: true) }
        }
    }

    private func fact(_ title: String, _ value: String, code: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(LK.Typography.caption).foregroundStyle(.secondary)
            Text(value).font(code ? LK.Typography.code : LK.Typography.body).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Doing it

    /// `quietly`: nobody asked, so a failure isn't worth a message while there's something to show.
    private func load(quietly: Bool = false) async {
        do {
            server = try await gateway.mcpServers().first { $0.name == name }
            gone = server == nil
            failure = nil
        } catch is CancellationError {
        } catch {
            if server == nil { failure = LKMcpText.problem(error) } else if !quietly { toast = LKToast(text: "Couldn't refresh. \(LKMcpText.problem(error))") }
        }
    }

    private func run(_ id: String, _ said: String? = nil, _ work: @escaping () async throws -> Void) {
        busy.insert(id)
        problems[id] = nil
        Task {
            defer { busy.remove(id) }
            do {
                try await work()
                changes += 1
                if let said { toast = LKToast(text: said) }
                await load()
                changed()
            } catch {
                problems[id] = LKMcpText.problem(error)
            }
        }
    }

    private func toggle(_ id: String, _ on: Bool) {
        run(id) { try await gateway.setMcpServer(name, enabled: on, for: id) }
    }

    private func add(_ server: McpServer, to id: String) {
        guard let from = server.agents.first(where: { $0.signed_in != false })?.profile_id ?? server.agents.first?.profile_id else { return }
        run(id, "\(gateway.agentName(id)) has \(title) now") {
            let result = try await gateway.copyMcpServer(name, from: from, to: [id])
            if let failed = result.failed.first { throw McpFailure(reason: failed.reason) }
        }
    }

    private func remove(from id: String) {
        run(id, "Removed from \(gateway.agentName(id))") { try await gateway.removeMcpServer(name, for: id) }
    }

    private func runTest(_ server: McpServer) {
        guard let agent = McpList.tester(server) else { return }
        testing = true
        test = nil
        problem = nil
        Task {
            defer { testing = false }
            do {
                test = try await gateway.testMcpServer(name, for: agent)
            } catch {
                problem = LKMcpText.problem(error)
            }
        }
    }
}
