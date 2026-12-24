import SwiftUI

/// Home: your agents, like conversations in Messages; tap one to open its chat
/// (docs/agents-home.md). With several computers, every computer's agents are here,
/// newest conversation first or grouped by computer (docs/multiple-instances.md).
public struct AgentsHomeView: View {
    /// How the list is arranged once there are several computers.
    public enum Layout: String {
        case recent
        case byComputer
    }

    /// Where Home can go: an agent's Lekora chat, its All Chats, or a chat from any app to read.
    enum Route: Hashable {
        case chat(AgentKey)
        case allChats(AgentKey)
        case read(ChatSessionInfo)

        var key: AgentKey? {
            switch self {
            case .chat(let key), .allChats(let key): return key
            case .read(let chat):
                guard let instance = chat.instance_id, let profile = chat.profile_id else { return nil }
                return AgentKey(instanceId: instance, profileId: profile)
            }
        }
    }

    @ObservedObject public var hosts: HostsModel
    @State private var path: [Route] = []
    /// Search across every agent's chats (docs/continuity.md).
    @State private var searchText = ""
    @State private var searchResults: [ChatSessionInfo]?
    /// A chat to delete, once confirmed (press and hold a chat).
    @State private var pendingChatDelete: ChatSessionInfo?
    @State private var searching = false
    @Environment(\.scenePhase) private var scenePhase
    /// The computer an agent is being added to / whose agents are being managed.
    @State private var addingAgentOn: GatewayClient?
    @State private var newGroupOn: GatewayClient?
    /// Swiped to delete, waiting for the confirmation (rule 8: confirm before any delete).
    @State private var pendingDelete: HomeDelete?
    @State private var deletingName: String?
    @State private var deleteFailure: String?
    @State private var managingAgentsOn: GatewayClient?
    @State private var showingComputers = false
    @State private var editingName = false
    /// The left menu (docs/kanban.md), and the board opened from it.
    @State private var menuOpen = false
    @State private var boardOn: GatewayClient?
    @State private var schedulesOn: GatewayClient?
    @State private var analyticsOn: GatewayClient?
    @State private var skillsOn: GatewayClient?
    @State private var mcpOn: GatewayClient?
    @AppStorage("homeLayout") private var layoutChoice = Layout.recent.rawValue

    public init(hosts: HostsModel) {
        self.hosts = hosts
    }

    private var layout: Layout {
        hosts.hasSeveral ? Layout(rawValue: layoutChoice) ?? .recent : .recent
    }

    private func isConnected(_ client: GatewayClient) -> Bool {
        if case .connected = client.state { return true }
        return false
    }

    private func name(of client: GatewayClient) -> String {
        client.savedHost?.instanceName ?? "Hermes"
    }

    /// Not connected and not trying right now (dropped, or couldn't be reached).
    private func isDown(_ client: GatewayClient) -> Bool {
        switch client.state {
        case .disconnected, .error: return true
        default: return false
        }
    }

    /// Only while something isn't connected: what's happening ("Connecting…").
    private var subtitle: String {
        let offline = hosts.clients.filter { !isConnected($0) }
        guard let first = offline.first else { return "" }
        if !hosts.hasSeveral { return isDown(first) ? "Not connected" : "Connecting…" }
        if layout == .byComputer { return "" }  // each section says it
        if offline.count == 1 {
            return isDown(first) ? "\(name(of: first)) not connected" : "Connecting to \(name(of: first))…"
        }
        return offline.allSatisfy(isDown) ? "\(offline.count) instances not connected" : "Connecting…"
    }

    private var connectedClients: [GatewayClient] {
        hosts.clients.filter(isConnected)
    }

    public var body: some View {
        let home = NavigationStack(path: $path) {
            withSheets(page
                .navigationDestination(for: Route.self) { route in
                    destination(route)
                })
        }
        // On a top-level page (Home, Board, Cron Jobs, Analytics, Skills, MCP), a swipe in from the
        // left edge opens the menu (owner, 2026-12-23). Inside a chat the same swipe stays Back.
        .overlay(alignment: .leading) {
            if path.isEmpty && !menuOpen {
                Color.clear
                    .frame(width: 20)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                    .gesture(DragGesture(minimumDistance: 10)
                        .onChanged { value in
                            // Opens as soon as the swipe is clearly rightwards, not on release.
                            if value.translation.width > 36, abs(value.translation.height) < value.translation.width {
                                menuOpen = true
                            }
                        })
                    .accessibilityHidden(true)
            }
        }
        // The left menu covers the whole screen, bars included.
        .overlay {
            SideMenuView(hosts: hosts, isOpen: $menuOpen,
                         openBoard: { show(board: $0) },
                         openSchedules: { show(schedules: $0) },
                         openAnalytics: { show(analytics: $0) },
                         openHome: { show() },
                         openSkills: { show(skills: $0) },
                         openMcp: { show(mcp: $0) },
                         current: currentPage,
                         openYourName: { editingName = true },
                         openInstances: { showingComputers = true },
                         manageAgents: { managingAgentsOn = $0 })
        }
        return keepingConnected(home)
    }

    // MARK: - Pages (owner, 2026-11-22): Home, Board, Cron Jobs and Analytics are siblings, switched
    // from the left menu; each keeps the menu button where a Back button would be.

    @ViewBuilder
    private var page: some View {
        if let client = boardOn {
            BoardView(gateway: client).toolbar { menuToolbar }
        } else if let client = schedulesOn {
            SchedulesView(gateway: client).toolbar { menuToolbar }
        } else if let client = analyticsOn {
            AnalyticsView(gateway: client).toolbar { menuToolbar }
        } else if let client = skillsOn {
            SkillsView(gateway: client).toolbar { menuToolbar }
        } else if let client = mcpOn {
            McpView(gateway: client).toolbar { menuToolbar }
        } else {
            agentList.toolbar { homeToolbar }
        }
    }

    /// Which page the menu marks as current.
    private var currentPage: SideMenuView.Place {
        if let client = boardOn { return .board(client.savedHost?.instanceId) }
        if let client = schedulesOn { return .schedules(client.savedHost?.instanceId) }
        if let client = analyticsOn { return .analytics(client.savedHost?.instanceId) }
        if let client = skillsOn { return .skills(client.savedHost?.instanceId) }
        if let client = mcpOn { return .mcp(client.savedHost?.instanceId) }
        return .home
    }

    private func show(board: GatewayClient? = nil, schedules: GatewayClient? = nil, analytics: GatewayClient? = nil,
                      skills: GatewayClient? = nil, mcp: GatewayClient? = nil) {
        path = []
        boardOn = board
        schedulesOn = schedules
        analyticsOn = analytics
        skillsOn = skills
        mcpOn = mcp
    }

    @ToolbarContentBuilder
    private var menuToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button { menuOpen = true } label: { Label("Menu", systemImage: "line.3.horizontal") }
        }
    }

    private func withSheets<V: View>(_ content: V) -> some View {
        content
            .confirmationDialog(pendingDelete?.title ?? "", isPresented: Binding(get: { pendingDelete != nil },
                                                                              set: { if !$0 { pendingDelete = nil } }),
                                titleVisibility: .visible, presenting: pendingDelete) { item in
                Button(item.button, role: .destructive) { delete(item) }
            } message: { item in
                Text(item.message)
            }
            .alert("Couldn't delete", isPresented: Binding(get: { deleteFailure != nil }, set: { if !$0 { deleteFailure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(deleteFailure ?? "")
            }
            .overlay {
                if let deletingName { LKBlockingProgress("Deleting \(deletingName)…") }
            }
            .sheet(item: $addingAgentOn) { client in
                AddAgentView(gateway: client, instanceName: name(of: client)) { created in
                    // The new agent is switched on and becomes the current chat.
                    if let id = client.savedHost?.instanceId {
                        path = [.chat(AgentKey(instanceId: id, profileId: created.profile_id))]
                    }
                }
            }
            .sheet(item: $newGroupOn) { client in
                GroupEditorView(gateway: client, group: nil) { made in
                    if let id = client.savedHost?.instanceId {
                        client.switchToProfile(made.key)
                        path = [.chat(AgentKey(instanceId: id, profileId: made.key))]
                    }
                }
            }
            .sheet(item: $managingAgentsOn) { client in
                ChooseProfilesView(gateway: client, mode: .edit)
            }
            .sheet(isPresented: $showingComputers) {
                ComputersView(hosts: hosts)
            }
            .sheet(isPresented: $editingName) {
                YourNameView(hosts: hosts)
            }
            // A computer just paired (e.g. from a link) whose agents haven't been chosen yet.
            // "Add Hermes Instance" shows this itself.
            .sheet(item: Binding(get: { showingComputers ? nil : hosts.clients.first { $0.needsProfileChoice } },
                                 set: { _ in })) { client in
                ChooseProfilesView(gateway: client, mode: .setup)
                    .interactiveDismissDisabled()
            }
    }

    private var agentList: some View {
            List {
                if !searchQuery.isEmpty {
                    searchList
                } else {
                    agentRows
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .lkScreenBackground()
            .deletingChats($pendingChatDelete, gateway: { chat in chat.instance_id.flatMap { hosts.client(for: $0) } }) { chat in
                searchResults?.removeAll { $0.id == chat.id }
            }
            .navigationTitle("Agents")
            .navigationSubtitle(subtitle)
            // One search for every agent's chats, on every instance (docs/continuity.md).
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search all chats")
            .task(id: searchQuery) {
                let text = searchQuery
                guard !text.isEmpty else { searchResults = nil; searching = false; return }
                searching = true
                try? await Task.sleep(nanoseconds: 300_000_000)  // a moment after typing stops
                guard !Task.isCancelled else { return }
                let found = await hosts.searchChats(text)
                guard !Task.isCancelled else { return }
                searchResults = found
                searching = false
            }
            // Each agent's latest chats from every app: when shown, when an instance connects,
            // when coming back to Home or to the app, and on pull to refresh.
            .task(id: connectedIds) { await hosts.loadOverviews() }
            .refreshable { await hosts.loadOverviews() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await hosts.loadOverviews() } }
            }
            .onChange(of: path.isEmpty) { _, isHome in
                if isHome { Task { await hosts.loadOverviews() } }
            }
    }

    private var searchQuery: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var connectedIds: [String] {
        connectedClients.compactMap { $0.savedHost?.instanceId }
    }

    /// Search results: each chat with its agent, newest first.
    @ViewBuilder
    private var searchList: some View {
        if connectedClients.isEmpty {
            searchNote("Search needs a connection to your Hermes instance.")
        } else if let results = searchResults?.filter({ !isDeleted($0) }), !results.isEmpty {
            ForEach(results) { chat in
                Button { open(chat) } label: { searchRow(chat) }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Delete", systemImage: "trash", role: .destructive) { pendingChatDelete = chat }
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: LK.Spacing.xs, leading: LK.Spacing.lg,
                                              bottom: LK.Spacing.xs, trailing: LK.Spacing.lg))
            }
        } else if searching || searchResults == nil {
            HStack { Spacer(); ProgressView(); Spacer() }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
        } else {
            searchNote("No chats with “\(searchQuery)”.")
        }
    }

    /// Deleted (here or on another phone) since the results came.
    private func isDeleted(_ chat: ChatSessionInfo) -> Bool {
        chat.instance_id.flatMap { hosts.client(for: $0) }?.isDeleted(chat) ?? false
    }

    private func searchNote(_ text: String) -> some View {
        Text(text)
            .font(LK.Typography.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center)
            .padding(.vertical, LK.Spacing.xl)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    private func searchRow(_ chat: ChatSessionInfo) -> some View {
        let client = chat.instance_id.flatMap { hosts.client(for: $0) }
        let profileId = chat.profile_id ?? ""
        var agent = client.map { $0.profiles.first { $0.profile_id == profileId }?.name ?? profileId } ?? profileId
        if hosts.hasSeveral, let client { agent += " · " + name(of: client) }
        return LKChatSearchRow(agentId: profileId, palette: client?.avatarPalettes[profileId], agentName: agent,
                               line: LKChatLine.Content(chat, highlighting: searchQuery))
    }

    @ViewBuilder
    private var agentRows: some View {
                switch layout {
                case .recent:
                    // Group chats first (docs/group-chats.md), then every agent by recency.
                    ForEach(hosts.clients, id: \.savedHost?.instanceId) { client in
                        groupButtons(on: client)
                    }
                    ForEach(hosts.agentsByRecency, id: \.key) { item in
                        agentButton(item.key, client: item.client, profile: item.profile)
                    }
                case .byComputer:
                    ForEach(hosts.clients, id: \.savedHost?.instanceId) { client in
                        Section {
                            groupButtons(on: client)
                            ForEach(client.agentsByRecency) { profile in
                                agentButton(AgentKey(instanceId: client.savedHost?.instanceId ?? "", profileId: profile.profile_id),
                                            client: client, profile: profile)
                            }
                        } header: {
                            ComputerSectionHeader(gateway: client)
                        }
                    }
                }
    }

    @ToolbarContentBuilder
    private var homeToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button { menuOpen = true } label: { Label("Menu", systemImage: "line.3.horizontal") }
        }
        ToolbarItem(placement: .primaryAction) { addAgentButton }
        if hosts.hasSeveral {
            ToolbarItem(placement: .primaryAction) { moreMenu }
        }
    }

    @ViewBuilder
    private func destination(_ route: Route) -> some View {
        switch route {
        case .chat(let key):
            chat(for: key)
        case .allChats(let key):
            if let client = hosts.client(for: key.instanceId) {
                PastChatsView(gateway: client, profileId: key.profileId, agentName: agentName(key.profileId, on: client),
                              openCurrent: { path = [.chat(key)] },
                              continued: { path = [.chat(key)] })
            }
        case .read(let chat):
            if let key = route.key, let client = hosts.client(for: key.instanceId) {
                ChatReaderView(gateway: client, profileId: key.profileId, agentName: agentName(key.profileId, on: client),
                               chat: chat, continued: { path = [.chat(key)] })
            }
        }
    }

    private func agentName(_ profileId: String, on client: GatewayClient) -> String {
        client.group(for: profileId)?.name ?? client.profiles.first { $0.profile_id == profileId }?.name ?? profileId
    }

    /// A chat from Home's lists or search: the Lekora chat it's on, or the chat itself to read.
    private func open(_ chat: ChatSessionInfo) {
        guard let instance = chat.instance_id, let profile = chat.profile_id,
              let client = hosts.client(for: instance) else { return }
        if chat.current {
            open(AgentKey(instanceId: instance, profileId: profile), on: client)
        } else {
            path = [.read(chat)]
        }
    }

    @ViewBuilder
    private func chat(for key: AgentKey) -> some View {
        if let client = hosts.client(for: key.instanceId) {
            WalkingSkeletonPingView(gateway: client, instanceName: name(of: client),
                                    profileName: agentName(key.profileId, on: client),
                                    unreadElsewhere: unreadElsewhere(than: client),
                                    computerName: hosts.hasSeveral ? name(of: client) : nil,
                                    openChat: { chat in path = [.chat(AgentKey(instanceId: key.instanceId, profileId: chat))] })
                .onAppear { client.switchToProfile(key.profileId) }
        }
    }

    private func keepingConnected<V: View>(_ content: V) -> some View {
        content
        // An open chat whose agent was switched off or deleted, or whose computer was
        // forgotten, closes.
        .onChange(of: openableKeys) { _, keys in
            if let open = path.last?.key, !keys.contains(open) { path = [] }
        }
        // A computer that couldn't be reached: try again now and then (the others keep working).
        .task {
            // Stops as soon as the list goes away: a cancelled sleep must never retry (with one
            // computer, a failed attempt swaps this list for the "Not connected" screen, and
            // retrying then brought it straight back: a reconnect loop).
            while (try? await Task.sleep(nanoseconds: 5_000_000_000)) != nil, !Task.isCancelled {
                for client in hosts.clients where client.retryDue {
                    if case .error = client.state { Task { await client.resumeSavedSession() } }
                }
            }
        }
        // Shown offline with the last known chats: try to reconnect after a dropped connection.
        .task(id: disconnectedIds) {
            guard !disconnectedIds.isEmpty else { return }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            // Their own tasks: this one is cancelled as soon as a state changes to
            // "connecting", which must not cancel the connection attempts themselves.
            for client in hosts.clients where client.state == .disconnected {
                Task { await client.resumeSavedSession() }
            }
        }
    }

    // MARK: - Toolbar

    @ViewBuilder
    private var addAgentButton: some View {
        if hosts.hasSeveral {
            Menu {
                Section("Add an Agent On") {
                    ForEach(hosts.clients, id: \.savedHost?.instanceId) { client in
                        Button(name(of: client)) { addingAgentOn = client }
                            .disabled(!isConnected(client))
                    }
                }
                Section("New Group On") {
                    ForEach(hosts.clients, id: \.savedHost?.instanceId) { client in
                        Button(name(of: client)) { newGroupOn = client }
                            .disabled(!isConnected(client) || client.profiles.count < 2)
                    }
                }
            } label: {
                Label("Add", systemImage: "plus")
            }
            .disabled(connectedClients.isEmpty)
        } else {
            Menu {
                Button("Add Agent", systemImage: "person.badge.plus") { addingAgentOn = hosts.clients.first }
                Button("New Group", systemImage: "person.3") { newGroupOn = hosts.clients.first }
                    .disabled((hosts.clients.first?.profiles.count ?? 0) < 2)
            } label: {
                Label("Add", systemImage: "plus")
            }
            .disabled(connectedClients.isEmpty)
        }
    }

    /// Several instances: how the list is arranged (settings are in the left menu).
    private var moreMenu: some View {
        Menu {
            Picker("Arrange", selection: $layoutChoice) {
                Text("Sort by Recent").tag(Layout.recent.rawValue)
                Text("Group by Instance").tag(Layout.byComputer.rawValue)
            }
            .pickerStyle(.inline)
        } label: {
            Label("Arrange", systemImage: "line.3.horizontal.decrease")
        }
    }

    // MARK: - Rows

    /// An agent: its row (opens its Lekora chat), then its latest chats from every app and
    /// All Chats (docs/continuity.md).
    private func agentButton(_ key: AgentKey, client: GatewayClient, profile: ProfileData) -> some View {
        let overview = client.chatsOverview[profile.profile_id]
        let lines = LKHomeChats.lines(latest: overview?.latest, recent: overview?.recent ?? [])
        let chats = ([overview?.latest].compactMap { $0 } + (overview?.recent ?? []))
        return VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            Button {
                open(key, on: client)
            } label: {
                LKAgentRow(row(for: profile, on: client))
            }
            .buttonStyle(.plain)
            if !lines.isEmpty {
                LKAgentChatList(lines, open: { id in
                    if let chat = chats.first(where: { $0.id == id }) { open(chat) }
                }, openAll: { path = [.allChats(key)] }, delete: { id in
                    pendingChatDelete = chats.first { $0.id == id }
                })
                .padding(.leading, LKAgentChatList.indent)
                .padding(.bottom, LK.Spacing.sm)
            }
        }
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: LK.Spacing.xs, leading: LK.Spacing.sm,
                                  bottom: LK.Spacing.xs, trailing: LK.Spacing.lg))
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // The default agent owns Hermes itself: it can't be deleted.
            if profile.profile_id != "default" {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    pendingDelete = .agent(client, profile)
                }
                .disabled(!isConnected(client))
            }
        }
    }

    private func delete(_ item: HomeDelete) {
        deletingName = item.name
        Task {
            defer { deletingName = nil }
            do {
                switch item {
                case .group(let client, let group): try await client.deleteGroup(group.group_id)
                case .agent(let client, let profile): _ = try await client.deleteProfile(profile.profile_id)
                }
            } catch {
                deleteFailure = error.localizedDescription
            }
        }
    }

    /// A host's group chats, as rows (docs/group-chats.md).
    @ViewBuilder
    private func groupButtons(on client: GatewayClient) -> some View {
        ForEach(client.groups) { group in
            let key = AgentKey(instanceId: client.savedHost?.instanceId ?? "", profileId: group.key)
            Button {
                open(key, on: client)
            } label: {
                LKAgentRow(groupRow(group, on: client))
            }
            .buttonStyle(.plain)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: LK.Spacing.xs, leading: LK.Spacing.sm,
                                      bottom: LK.Spacing.xs, trailing: LK.Spacing.lg))
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    pendingDelete = .group(client, group)
                }
                .disabled(!isConnected(client))
            }
        }
    }

    private func groupRow(_ group: GroupData, on gateway: GatewayClient) -> LKAgentRow.Content {
        let last = gateway.timeline.entries(for: group.key).last { $0.role != .system }
        var preview: String
        if let last {
            preview = LKChatText.preview(last.text)
            if preview.isEmpty, let files = last.files { preview = LKFileText.preview(files) }
            if last.role == .user {
                preview = "You: " + preview
            } else if let speaker = last.speaker {
                preview = gateway.agentName(speaker) + ": " + preview
            }
        } else {
            preview = group.members.map(gateway.agentName).joined(separator: ", ")
        }
        let working = gateway.agentActivity[group.key].map { Self.workingLine($0.status) }
        let computer = hosts.hasSeveral && layout == .recent ? name(of: gateway) : nil
        return LKAgentRow.Content(id: group.key, name: group.name, preview: preview, date: last?.date,
                                  unread: gateway.hasUnread(group.key), working: working,
                                  attention: gateway.openPrompt(for: group.key).map(LKPromptText.attention(for:)),
                                  computer: computer, members: group.members, memberPalettes: gateway.avatarPalettes)
    }

    private func open(_ key: AgentKey, on client: GatewayClient) {
        client.switchToProfile(key.profileId)
        path = [.chat(key)]
    }

    /// Every agent that can be open: the ones each computer uses.
    private var openableKeys: Set<AgentKey> {
        Set(hosts.clients.flatMap { client in
            client.enabledProfiles.map { AgentKey(instanceId: client.savedHost?.instanceId ?? "", profileId: $0.profile_id) }
                + client.groups.map { AgentKey(instanceId: client.savedHost?.instanceId ?? "", profileId: $0.key) }
        })
    }

    private var disconnectedIds: [String] {
        hosts.clients.filter { $0.state == .disconnected }.compactMap { $0.savedHost?.instanceId }
    }

    /// Agents with unread replies on the other computers (the chat's back-button count).
    private func unreadElsewhere(than client: GatewayClient) -> Int {
        hosts.clients.filter { $0 !== client }.reduce(0) { total, other in
            total + other.enabledProfiles.filter { other.hasUnread($0.profile_id) }.count
        }
    }

    private func row(for profile: ProfileData, on gateway: GatewayClient) -> LKAgentRow.Content {
        let id = profile.profile_id
        let last = gateway.timeline.entries(for: id).last { $0.role != .system }
        var preview: String
        var date = last?.date
        if let last {
            preview = LKChatText.preview(last.text)
            if last.voice != nil {
                preview = "Voice note" + (last.transcript.map { ": " + $0 } ?? "")
            } else if preview.isEmpty, let files = last.files {
                preview = LKFileText.preview(files)
            }
            if last.role == .user { preview = "You: " + preview }
        } else if let current = gateway.chatsOverview[id].flatMap({ [$0.latest].compactMap { $0 } + $0.recent })?
                    .first(where: \.current), let words = current.preview, !words.isEmpty {
            // Nothing of the Lekora chat on this phone yet: its last words as Hermes keeps them.
            preview = LKChatText.preview(words)
            date = current.lastDate
        } else {
            preview = profile.description.map { "No messages yet · \($0)" } ?? "No messages yet"
        }
        var working: String?
        if let activity = gateway.agentActivity[id] {
            working = Self.workingLine(activity.status)
        }
        let attention = gateway.openPrompt(for: id).map(LKPromptText.attention(for:))
        // The computer's name only where it tells agents apart: several computers, one list.
        let computer = hosts.hasSeveral && layout == .recent ? name(of: gateway) : nil
        return LKAgentRow.Content(id: id, palette: gateway.avatarPalettes[id], name: profile.name, preview: preview, date: date,
                                  unread: gateway.hasUnread(id), working: working, attention: attention, computer: computer)
    }

    /// "is searching the web…" -> "Searching the web…"; nothing said -> "Thinking…".
    static func workingLine(_ status: String?) -> String {
        guard var line = status?.trimmingCharacters(in: .whitespaces), !line.isEmpty else { return "Thinking…" }
        for prefix in ["is ", "has "] where line.hasPrefix(prefix) {
            line.removeFirst(prefix.count)
        }
        return line.prefix(1).uppercased() + line.dropFirst()
    }
}

/// A row swiped to delete on the Agents screen, waiting for its confirmation.
enum HomeDelete: Identifiable {
    case group(GatewayClient, GroupData)
    case agent(GatewayClient, ProfileData)

    var id: String {
        switch self {
        case .group(_, let group): return "group:" + group.group_id
        case .agent(_, let profile): return "agent:" + profile.profile_id
        }
    }

    var name: String {
        switch self {
        case .group(_, let group): return group.name
        case .agent(_, let profile): return profile.name
        }
    }

    var title: String { "Delete \(name)?" }
    var button: String {
        switch self {
        case .group: return "Delete Group"
        case .agent(_, let profile): return "Delete \(profile.name)"
        }
    }

    var message: String {
        switch self {
        case .group: return "Its messages are deleted on every phone. The agents in it stay."
        case .agent(_, let profile):
            return "This deletes the \(profile.name) agent on your Hermes instance, including its settings, memory and chats. A backup is saved on the Hermes instance first."
        }
    }
}

extension GatewayClient: Identifiable {
    public nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}

/// A Hermes instance's heading in "Group by Instance": its name, and whether it's connected.
private struct ComputerSectionHeader: View {
    @ObservedObject var gateway: GatewayClient

    private var status: String? {
        switch gateway.state {
        case .connected: return nil
        case .disconnected, .error: return "Not connected"
        default: return "Connecting…"
        }
    }

    var body: some View {
        HStack(spacing: LK.Spacing.sm) {
            Image(systemName: "server.rack")
            Text(gateway.savedHost?.instanceName ?? "Hermes")
            if let status {
                Text("· \(status)").foregroundStyle(.secondary)
            }
        }
        .font(LK.Typography.subheadline.weight(.semibold))
        .textCase(nil)
        .accessibilityElement(children: .combine)
    }
}
