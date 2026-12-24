import SwiftUI

/// MCP servers (docs/mcp.md): the extra tools agents can use, one page for every agent (owner, 2026-11-22).
/// Hermes keeps them per agent; this shows each server once with the agents that have it, those that need
/// you to sign in first.
struct McpView: View {
    @ObservedObject var gateway: GatewayClient

    @State private var servers: [McpServer] = []
    @State private var loaded = false
    @State private var failure: String?
    @State private var query = ""
    @State private var agent: String?
    @State private var adding = false
    @State private var toast: LKToast?
    @State private var signedIn = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private var connected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }

    var body: some View {
        content
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("MCP Servers")
            .navigationSubtitle(gateway.savedHost?.instanceName ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: connected) { await load() }
            .sheet(isPresented: $adding, onDismiss: { Task { await load() } }) { McpAddSheet(gateway: gateway) }
            .sensoryFeedback(.success, trigger: signedIn)
            .lkToast($toast, above: 100)
    }

    @ViewBuilder
    private var content: some View {
        if loaded {
            ZStack(alignment: .bottomTrailing) {
                list
                if !servers.isEmpty {
                    LKComposeButton("Add a Server", symbol: "plus") { adding = true }
                        .disabled(!connected)
                        .padding(LK.Spacing.xl)
                }
            }
        } else if !connected {
            LKPage { LKEmpty.notConnected("Your MCP servers are", gateway.savedHost?.instanceName) }
        } else if let failure {
            LKPage { LKEmpty.failed("Couldn't Load Your Servers", failure) { Task { await load() } } }
        } else {
            LKPage { LKLoading() }
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            if servers.count >= McpList.searchFrom || !query.isEmpty {
                LKSearchField("Search your servers", text: $query)
                    .padding(.horizontal, LK.Spacing.lg)
                    .padding(.bottom, LK.Spacing.sm)
            }
            LKPage(bottom: 96) {
                if servers.isEmpty {
                    LKEmpty("No Servers Yet", "MCP servers give your agents extra tools, such as Linear, Notion or PayPal. Add one, then choose which agents get it.",
                            symbol: "puzzlepiece.extension", button: "Add a Server") { adding = true }
                } else {
                    LKSectionNote("Extra tools your agents can use, such as Linear, Notion or PayPal.")
                    if servers.count >= McpList.filterFrom || agent != nil {
                        LKAgentFilter(gateway: gateway, counts: McpList.counts(servers), unit: "servers", picked: $agent)
                    }
                    let groups = McpList.groups(servers, only: agent, query: query)
                    if groups.isEmpty {
                        LKEmpty("Nothing Found", query.isEmpty ? "This agent has no MCP servers." : "None of your servers match “\(query)”.",
                                symbol: "magnifyingglass")
                    }
                    ForEach(groups, id: \.state) { group in
                        LKSectionTitle(group.state.title, count: group.servers.count)
                        ForEach(group.servers) { card($0, group.state) }
                    }
                }
            }
            .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: servers)
            .refreshable { await load() }
        }
    }

    private func card(_ server: McpServer, _ state: McpList.State) -> some View {
        let needing = McpList.needing(server, only: agent)
        let title = LKMcpText.title(server.name)
        return VStack(alignment: .leading, spacing: LK.Spacing.md) {
            NavigationLink {
                McpDetailView(gateway: gateway, name: server.name) { Task { await load() } }
            } label: {
                McpHead(tile: McpTile(name: server.name, faded: state == .off)) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(title).font(LK.Typography.headline).foregroundStyle(state == .off ? .secondary : .primary)
                        Spacer(minLength: LK.Spacing.sm)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    Text(LKMcpText.about(server)).font(LK.Typography.subheadline).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? nil : 3)
                    LKFlow(spacing: 6, lineSpacing: 6) {
                        if state == .off { LKTag("Off", symbol: "power") }
                        McpOrigin(source: server.source)
                    }
                    .mcpOneLine()
                    .padding(.vertical, 2)
                    LKAgentsLine(gateway: gateway, agents: server.agents.map { ($0.profile_id, $0.enabled) })
                }
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.lkPressable)
            if let first = needing.first {
                Divider()
                VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                    Text(LKMcpText.signInWords(needing.map(gateway.agentName))).font(LK.Typography.subheadline)
                    McpSignInButton(gateway: gateway, name: server.name, profileId: first, shareWith: Array(needing.dropFirst())) { result in
                        if result.status == "approved" {
                            signedIn += 1
                            toast = LKToast(text: "Signed in to \(title)")
                        } else {
                            toast = LKToast(text: result.error ?? "The sign-in didn't finish")
                        }
                        Task { await load() }
                    }
                    .disabled(!connected)
                }
            }
        }
        .lkSoftCard(tint: needing.isEmpty ? nil : LK.Palette.warning)
    }

    private func load() async {
        guard connected else { return }
        do {
            servers = try await gateway.mcpServers()
            failure = nil
            loaded = true
        } catch {
            if loaded { toast = LKToast(text: "Couldn't refresh. \(LKMcpText.problem(error))") } else { failure = LKMcpText.problem(error) }
        }
    }
}
