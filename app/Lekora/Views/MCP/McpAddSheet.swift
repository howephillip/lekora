import SwiftUI

/// Add a server (docs/mcp.md): Hermes' own catalog, the public registry, or your own.
struct McpAddSheet: View {
    @ObservedObject var gateway: GatewayClient
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LKPage {
                way("Hermes Catalog", "A short list of servers checked by Nous, the makers of Hermes. The best place to start.",
                    symbol: "checkmark.seal.fill", tint: LK.Palette.accent) { McpCatalogView(gateway: gateway) { dismiss() } } tag: {
                    LKTag("Vetted by Nous", symbol: "checkmark.seal.fill", tint: LK.Palette.accent)
                }
                way("Public Registry", "Thousands of servers from anyone. Nobody has checked them.",
                    symbol: "globe", tint: KanbanBoard.sand) { McpRegistryView(gateway: gateway) { dismiss() } } tag: { LKNotVettedBadge() }
                way("Add Your Own", "You have a server's address, or a command that starts one.",
                    symbol: "square.and.pencil", tint: KanbanBoard.plum) { McpCustomView(gateway: gateway) { dismiss() } } tag: { EmptyView() }
            }
            .navigationTitle("Add a Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private func way<Page: View, Tag: View>(_ title: String, _ words: String, symbol: String, tint: Color,
                                            @ViewBuilder page: @escaping () -> Page, @ViewBuilder tag: () -> Tag) -> some View {
        let tag = tag()
        return NavigationLink(destination: page) {
            McpHead(tile: McpTile(name: title, symbol: symbol, tint: tint, size: 52)) {
                Text(title).font(LK.Typography.title).foregroundStyle(.primary)
                Text(words).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                tag.mcpOneLine()
            }
            .multilineTextAlignment(.leading)
            .lkSoftCard(padding: 16)
        }
        .buttonStyle(.lkPressable)
    }
}

/// A server to choose: what it is, where it's from, and what it takes.
private struct McpChoice<Tags: View>: View {
    let name: String
    let title: String
    let words: String
    var quiet: String?
    var faded = false
    var opens = true
    @ViewBuilder let tags: Tags
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        McpHead(tile: McpTile(name: name, faded: faded)) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(LK.Typography.headline).foregroundStyle(faded ? .secondary : .primary)
                Spacer(minLength: LK.Spacing.sm)
                if opens {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
            }
            if let quiet { Text(quiet).font(LK.Typography.caption).foregroundStyle(.secondary) }
            if !words.isEmpty { Text(words).font(LK.Typography.subheadline).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? nil : 3) }
            LKFlow(spacing: 6, lineSpacing: 6) { tags }.mcpOneLine().padding(.top, 2)
        }
        .multilineTextAlignment(.leading)
        .lkSoftCard()
    }
}

// MARK: - Hermes' catalog

/// Hermes' own catalog: servers Nous has checked.
struct McpCatalogView: View {
    @ObservedObject var gateway: GatewayClient
    let finish: () -> Void
    @State private var entries: [McpCatalogEntry]?
    @State private var query = ""
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 0) {
            LKSearchField("Search Hermes' catalog", text: $query)
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.bottom, LK.Spacing.sm)
            LKPage {
                if let entries {
                    let shown = entries.filter { McpList.matches("\($0.name) \(LKMcpText.title($0.name)) \($0.description)", query) }
                    if shown.isEmpty {
                        LKEmpty("Nothing Found", query.isEmpty ? "Hermes' catalog is empty." : "Hermes' catalog has nothing for “\(query)”. The public registry may have it.",
                                symbol: "magnifyingglass")
                    }
                    ForEach(shown) { entry in
                        NavigationLink {
                            McpAddView(gateway: gateway, offer: offer(entry), finish: finish)
                        } label: {
                            choice(entry)
                        }
                        .buttonStyle(.lkPressable)
                    }
                } else if let failure {
                    LKEmpty.failed("Couldn't Load the Catalog", failure) { Task { await load() } }
                } else {
                    LKLoading()
                }
            }
        }
        .background(LK.Canvas.page.ignoresSafeArea())
        .navigationTitle("Hermes Catalog")
        .navigationBarTitleDisplayMode(.inline)
        .task { if entries == nil { await load() } }
    }

    private func choice(_ entry: McpCatalogEntry) -> some View {
        McpChoice(name: entry.name, title: LKMcpText.title(entry.name), words: entry.description) {
            if !entry.installed_for.isEmpty {
                LKTag(LKMcpText.added(entry.installed_for.count, of: gateway.profiles.count), symbol: "checkmark", tint: LK.Palette.success)
            }
            LKTag(LKMcpText.setup(entry), symbol: entry.auth == "oauth" ? "person.badge.key.fill" : entry.needs.isEmpty ? "bolt.fill" : "key.fill",
                  tint: KanbanBoard.slate)
        }
    }

    private func offer(_ entry: McpCatalogEntry) -> McpOffer {
        McpOffer(title: LKMcpText.title(entry.name), description: entry.description, source: "catalog", needs: entry.needs,
                 signsIn: entry.auth == "oauth", onlyWith: entry.preregistered == true ? "hermes mcp install \(entry.name)" : nil) { to, values in
            McpAddRequest(source: "catalog", name: entry.name, to: to, values: values)
        }
    }

    private func load() async {
        failure = nil
        do { entries = try await gateway.mcpCatalog() } catch { failure = LKMcpText.problem(error) }
    }
}

// MARK: - The public registry

/// The official public MCP registry: thousands of servers, none checked by Nous.
struct McpRegistryView: View {
    @ObservedObject var gateway: GatewayClient
    let finish: () -> Void
    @State private var query = ""
    @State private var results: [McpRegistryResult]?
    /// The words being searched for, or last searched for.
    @State private var asked = ""
    @State private var searching = false
    @State private var failure: String?

    private var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            LKSearchField("Search the public registry", text: $query)
                .onSubmit { search() }
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.bottom, LK.Spacing.sm)
            LKPage {
                McpCaution.registry
                if searching {
                    LKLoading("Searching the registry…")
                } else if let failure {
                    LKEmpty.failed("Couldn't Search", failure) { search() }
                } else if let results {
                    if results.isEmpty { LKEmpty("Nothing Found", "The registry has nothing for “\(asked)”. Try one short word.", symbol: "magnifyingglass") }
                    ForEach(McpList.usableFirst(results)) { row($0) }
                } else {
                    LKSectionTitle("What Are You Looking For?")
                    LKFlow(spacing: 8, lineSpacing: 2) {
                        ForEach(["Weather", "Calendar", "Notes", "GitHub", "Maps", "Email"], id: \.self) { idea in
                            LKChip(title: idea, selected: false) {
                                query = idea
                                search()
                            }
                        }
                    }
                }
            }
        }
        .background(LK.Canvas.page.ignoresSafeArea())
        .navigationTitle("Public Registry")
        .navigationBarTitleDisplayMode(.inline)
        // Searches when you stop typing, too.
        .task(id: words) {
            guard !words.isEmpty else {
                (results, failure, searching, asked) = (nil, nil, false, "")
                return
            }
            guard words.count > 2, words != asked else { return }
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, words != asked else { return }
            search()
        }
    }

    @ViewBuilder
    private func row(_ result: McpRegistryResult) -> some View {
        if result.runnable {
            NavigationLink {
                McpAddView(gateway: gateway, offer: offer(result), finish: finish)
            } label: {
                choice(result)
            }
            .buttonStyle(.lkPressable)
        } else {
            choice(result)
        }
    }

    private func choice(_ result: McpRegistryResult) -> some View {
        McpChoice(name: result.name, title: result.title, words: result.description, quiet: result.id, faded: !result.runnable, opens: result.runnable) {
            LKNotVettedBadge()
            if result.runnable {
                if result.needs.contains(where: { $0.required && $0.secret }) { LKTag("Needs a key", symbol: "key.fill", tint: KanbanBoard.slate) }
            } else {
                Text(LKMcpText.cantRun(result.reason)).font(LK.Typography.footnote).foregroundStyle(LK.Palette.warning)
            }
        }
    }

    private func offer(_ result: McpRegistryResult) -> McpOffer {
        McpOffer(title: result.title, description: result.description, source: "registry", needs: result.needs,
                 runsProgram: result.kind == "command", exactly: result.version.isEmpty ? result.id : "\(result.id) · v\(result.version)",
                 page: McpForm.page(result)) { to, values in
            McpAddRequest(source: "registry", name: result.name, id: result.id, to: to, values: values)
        }
    }

    private func search() {
        let words = words
        guard !words.isEmpty else { return }
        asked = words
        searching = true
        failure = nil
        Task {
            do {
                let found = try await gateway.searchMcpRegistry(words)
                guard asked == words else { return }  // typed on since
                results = found
            } catch {
                guard asked == words else { return }
                failure = LKMcpText.problem(error)
            }
            searching = false
        }
    }
}

// MARK: - Your own

/// Your own server: an address, or a command Hermes runs.
struct McpCustomView: View {
    @ObservedObject var gateway: GatewayClient
    let finish: () -> Void
    @State private var name = ""
    @State private var byAddress = true
    @State private var url = ""
    @State private var token = ""
    @State private var accountSignIn = false
    @State private var command = ""
    @State private var arguments = ""
    @State private var settings: [McpForm.Setting] = []
    @State private var next = false

    private var cleanName: String { McpForm.name(name) }
    private var ready: Bool {
        guard !cleanName.isEmpty, McpForm.nameProblem(name) == nil else { return false }
        return byAddress ? !url.trimmingCharacters(in: .whitespaces).isEmpty && McpForm.addressProblem(url) == nil
            : !command.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        LKPage {
            LKSectionTitle("How Do Agents Reach It?")
            LKFlow(spacing: 8, lineSpacing: 2) {
                LKChip(symbol: "link", title: "Web Address", selected: byAddress) { withAnimation(LK.Motion.snap) { byAddress = true } }
                LKChip(symbol: "terminal.fill", tint: LK.Palette.warning, title: "Command", selected: !byAddress) {
                    withAnimation(LK.Motion.snap) { byAddress = false }
                }
            }
            .mcpOneLine()
            if !byAddress { McpCaution.runsProgram }
            LKRowsCard {
                McpField(title: "Name", words: "Short, so you recognise it.", prompt: "my-tools", problem: McpForm.nameProblem(name), text: $name)
                if byAddress {
                    McpField(title: "Address", prompt: "https://example.com/mcp", problem: McpForm.addressProblem(url), keyboard: .URL, text: $url)
                    McpField(title: "Access token (optional)", words: "If the service gave you a key for it.", prompt: "Paste it here", secret: true, text: $token)
                    LKToggleRow("Signs in to an account", "person.badge.key.fill",
                                words: token.isEmpty ? "You sign in after adding it." : "Not with an access token.", isOn: $accountSignIn)
                        .disabled(!token.isEmpty)
                } else {
                    McpField(title: "Command", words: "The program to start.", prompt: "npx", text: $command)
                    McpField(title: "Arguments (optional)", words: "What comes after it. Keys go in Settings: arguments can be seen later.",
                             prompt: "-y my-mcp-server", text: $arguments)
                }
            }
            if byAddress {
                LKSectionNote("A token is saved by Hermes on your Hermes instance, never on this iPhone, and isn't shown again.")
            } else {
                settingsCard
            }
        }
        .lkBottomBar { LKPrimaryButton("Next: Choose Agents") { next = true }.disabled(!ready) }
        .navigationTitle("Add Your Own")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $next) {
            McpAddView(gateway: gateway, offer: offer, finish: finish)
        }
    }

    @ViewBuilder
    private var settingsCard: some View {
        LKSectionTitle("Settings")
        LKRowsCard {
            ForEach($settings) { $setting in
                VStack(alignment: .leading, spacing: 0) {
                    McpField(title: "Setting name", prompt: "API_KEY", text: $setting.name)
                    McpField(title: "Its value", prompt: "Paste it here", secret: true, text: $setting.value).padding(.top, -12)
                    LKPillButton("Take Out", systemImage: "minus.circle", tint: LK.Palette.danger) { settings.removeAll { $0.id == setting.id } }
                        .padding(.bottom, 8)
                }
            }
            LKFlow(spacing: 8, lineSpacing: 2) {
                LKPillButton("Add a Setting", systemImage: "plus") { settings.append(McpForm.Setting()) }
                PasteButton(payloadType: String.self) { texts in
                    let pasted = texts.flatMap(McpForm.settings)
                    Task { @MainActor in settings += pasted }
                }
                .buttonBorderShape(.capsule)
                .tint(LK.Palette.accent)
                .frame(minHeight: 44)
            }
            .mcpOneLine()
            .padding(.vertical, 8)
        }
        LKSectionNote("If it needs a key or other settings. You can paste several at once, one NAME=value on each line. Hermes saves them on your Hermes instance, never on this iPhone, and they aren't shown again.")
    }

    private var offer: McpOffer {
        let exactly = byAddress ? url.trimmingCharacters(in: .whitespaces) : "\(command.trimmingCharacters(in: .whitespaces)) \(arguments)"
        return McpOffer(title: LKMcpText.title(cleanName), source: "custom", signsIn: byAddress && token.isEmpty && accountSignIn, runsProgram: !byAddress,
                        exactly: exactly) { to, _ in request(to) }
    }

    private func request(_ to: [String]) -> McpAddRequest {
        if byAddress {
            return McpAddRequest(source: "custom", name: cleanName, to: to, url: url.trimmingCharacters(in: .whitespaces),
                                 bearer: token.isEmpty ? nil : token, oauth: token.isEmpty && accountSignIn ? true : nil)
        }
        return McpAddRequest(source: "custom", name: cleanName, to: to, command: command.trimmingCharacters(in: .whitespaces),
                             args: arguments.split(separator: " ").map(String.init), env: McpForm.env(settings))
    }
}
