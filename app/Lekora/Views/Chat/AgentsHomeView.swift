import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Home (docs/home-feed.md): search every chat; your agents as circles along the top (a ring when
/// there's something new, slowly turning while they work); then one feed of every agent's chats from
/// every app, newest first, as soft cards grouped by day. Tap a circle for that agent's page, a card
/// to open its chat (a Lekora chat, or another app's to read and Continue Here), the compose button
/// for a new chat. With several instances, every instance's agents are here (docs/multiple-instances.md).
public struct AgentsHomeView: View {
    /// How the feed is arranged once there are several computers.
    public enum Layout: String {
        case recent
        case byComputer
    }

    /// Where Home can go: an agent's Lekora chat, its page, its All Chats, or a chat from any app to
    /// read. `zoom`: the card it zooms out of, if any.
    enum Route: Hashable {
        case chat(AgentKey)
        case agent(AgentKey)
        case allChats(AgentKey)
        case read(ChatSessionInfo, zoom: String? = nil)
        case project(ProjectKey)

        var key: AgentKey? {
            switch self {
            case .chat(let key), .agent(let key), .allChats(let key): return key
            case .read(let chat, _):
                guard let instance = chat.instance_id, let profile = chat.profile_id else { return nil }
                return AgentKey(instanceId: instance, profileId: profile)
            case .project: return nil
            }
        }

        /// The circle or card this page zooms out of.
        var zoomSource: String? {
            switch self {
            case .agent(let key): return AgentsHomeView.circleZoomId(key)
            case .read(_, let zoom): return zoom
            case .project(let project): return AgentsHomeView.projectZoomId(project)
            default: return nil
            }
        }
    }

    static func circleZoomId(_ key: AgentKey) -> String { "circle:" + key.instanceId + "/" + key.profileId }
    static func projectZoomId(_ key: ProjectKey) -> String { "project:" + key.instanceId + "/" + key.projectId }

    @ObservedObject public var hosts: HostsModel
    @State private var path: [Route] = [] {
        didSet { if !path.isEmpty, path != oldValue { LKKeyboard.dismiss() } }
    }
    @Namespace private var zoom
    /// Search across every agent's chats (docs/continuity.md).
    @State private var searchText = ""
    @State private var searchResults: [ChatSessionInfo]?
    /// A chat to delete, once confirmed (press and hold a chat).
    @State private var pendingChatDelete: ChatSessionInfo?
    @State private var pendingChatRename: ChatSessionInfo?
    /// A chat for "Add to Project" (docs/projects.md), and the instance a new project is made on from the row's "+".
    @State private var addingToProject: ProjectChatTarget?
    @State private var newProjectOn: OnInstance?
    /// Private, opened by holding Projects in the side menu (docs/private.md).
    @State private var privateRequest: PrivateRoomRequest?
    @State private var searching = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The computer an agent is being added to / whose agents are being managed.
    @State private var addingAgentOn: OnInstance?
    @State private var newGroupOn: OnInstance?
    /// Waiting for the confirmation (rule 8: confirm before any delete).
    @State private var pendingDelete: HomeDelete?
    @State private var deletingName: String?
    @State private var deleteFailure: String?
    @State private var managingAgentsOn: OnInstance?
    @State private var showingComputers = false
    @State private var editingName = false
    /// The compose button: which agent the new chat is with.
    @State private var choosingNewChat = false
    @State private var startingNewChat: String?
    @State private var newChatFailure: String?
    @State private var newChatStops: NewChatStop?

    private struct NewChatStop { let key: AgentKey; let name: String }
    /// Haptics: a new chat started, a chat deleted.
    @State private var newChats = 0
    /// Counts taps on cards: only the latest one's chat is shown when its answer comes.
    @State private var openTaps = 0
    @State private var deletedChats = 0
    /// The top-level page on screen (nil while something is open on top of it).
    @State private var shownPage: String? = SideMenuView.Place.home.id
    /// "Restart Hermes?", after leaving Keys with a change that waits for one (docs/restart.md).
    @State private var restartQuestion: RestartQuestion?
    @State private var restartProblem: String?
    @State private var restartToast: LKToast?
    /// The left menu (docs/kanban.md), and the page opened from it.
    @State private var menuOpen = false
    /// The finger on it, as it's dragged out or back.
    @State private var menuPull = SideMenuPull()
    @State private var showingAppLock = false
    @State private var currentPage = SideMenuView.Place.home
    @AppStorage("homeLayout") private var layoutChoice = Layout.recent.rawValue

    public init(hosts: HostsModel) {
        self.hosts = hosts
    }

    /// An instance a sheet is for, by its id: paired again, it has another client.
    struct OnInstance: Identifiable {
        let id: String

        @MainActor init?(_ client: GatewayClient?) {
            guard let id = client?.savedHost?.instanceId else { return nil }
            self.id = id
        }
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

    /// Not connected (dropped, or couldn't be reached), also while it's tried again.
    private func isDown(_ client: GatewayClient) -> Bool {
        InstanceWords.health(hosts.shownState(of: client)) == .down
    }

    /// Only while something isn't connected: what's happening ("Connecting…").
    private var subtitle: String {
        if let client = hosts.clients.first(where: { $0.restartingFrom != nil }) {
            let which = hosts.hasSeveral ? name(of: client) : "Hermes"
            if client.restartOverdue { return "\(which) isn't back. Check its computer." }
            return client.restartWaiting && isConnected(client) ? "Waiting to restart \(which)" : "Restarting \(which)…"
        }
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
                // On a top-level page (Home, Board, Cron Jobs, Analytics, Skills, MCP, Vault, Keys), a drag in
                // from the left edge draws the menu out (owner, 2026-12-23). Inside a chat it stays Back.
                .sideMenuEdge(isOpen: $menuOpen, pull: menuPull,
                              enabled: path.isEmpty && !menuOpen && shownPage != nil)
                // A task, skill… opened from a page: there the left edge is Back, not the menu.
                .onAppear { [id = currentPage.id] in shownPage = id }
                .onDisappear { [id = currentPage.id] in if shownPage == id { shownPage = nil } }
                .navigationDestination(for: Route.self) { route in
                    destination(route)
                        .lkZoom(from: reduceMotion ? nil : route.zoomSource, in: zoom)
                })
        }
        // A fresh title bar for each page: Home's tall one stayed, unseen, over the next page's top and took its taps.
        .id(currentPage.id)
        // The left menu covers the whole screen, bars included; VoiceOver stays in it while it's open.
        .accessibilityHidden(menuOpen)
        .overlay { sideMenu(isOpen: $menuOpen, pull: menuPull) }
        .lkAppLockPage(isPresented: $showingAppLock)
        .sensoryFeedback(.success, trigger: newChats)
        .sensoryFeedback(.impact(weight: .medium), trigger: deletedChats)
        .privateRoom($privateRequest, gateway: { $0.instanceId.flatMap { hosts.client(for: $0) } })
        return keepingConnected(home)
            .onChange(of: currentPage) { old, new in leftPage(old, for: new) }
            .alert(RestartWords.title, isPresented: Binding(get: { restartQuestion != nil },
                                                            set: { if !$0 { restartQuestion = nil } }),
                   presenting: restartQuestion) { question in
                Button(RestartWords.now, role: RestartWords.isIdle(question.status) ? nil : .destructive) {
                    restart(question.client, now: !RestartWords.isIdle(question.status))
                }
                if RestartWords.canWait(question.status), !RestartWords.isIdle(question.status) {
                    Button(RestartWords.wait) { restart(question.client, now: false) }
                }
                Button("Not Now", role: .cancel) {}
            } message: { question in
                Text(RestartWords.afterKeys(question.status))
            }
            .alert("Couldn't restart Hermes", isPresented: Binding(get: { restartProblem != nil },
                                                                   set: { if !$0 { restartProblem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(restartProblem ?? "")
            }
            .lkToast($restartToast)
            // Private's first page offers the same menu (its cover is over this one).
            .environment(\.sideMenuElsewhere, SideMenuElsewhere { isOpen, pull, instanceId, leave in
                sideMenu(isOpen: isOpen, pull: pull, overPrivate: (instanceId, leave))
            })
    }

    // MARK: - The side menu

    /// The left menu. `overPrivate`: it's out over Private's first page, on that instance; a choice leaves
    /// Private (which locks it) and is then done here.
    private func sideMenu(isOpen: Binding<Bool>, pull: SideMenuPull,
                          overPrivate: (instanceId: String?, leave: () -> Void)? = nil) -> SideMenuView {
        // A page can change under Private as it slides away; a sheet waits until it has gone.
        func choose(page: Bool, _ action: @escaping () -> Void) {
            guard let overPrivate else { return action() }
            overPrivate.leave()
            afterPrivate(atOnce: page, action)
        }
        func go(to place: SideMenuView.Place) { choose(page: true) { show(place) } }
        return SideMenuView(
            hosts: hosts, isOpen: isOpen, pull: pull,
            openBoard: { go(to: .board($0.savedHost?.instanceId)) },
            openSchedules: { go(to: .schedules($0.savedHost?.instanceId)) },
            openAnalytics: { go(to: .analytics($0.savedHost?.instanceId)) },
            openHome: { go(to: .home) },
            openSkills: { go(to: .skills($0.savedHost?.instanceId)) },
            openMcp: { go(to: .mcp($0.savedHost?.instanceId)) },
            openVault: { go(to: .vault($0.savedHost?.instanceId)) },
            openKeys: { go(to: .keys($0.savedHost?.instanceId)) },
            openProjects: { go(to: .projects($0.savedHost?.instanceId)) },
            openPrivate: { client in
                let id = client.savedHost?.instanceId
                // Already in that one: the menu closes, and that's all.
                if let overPrivate, overPrivate.instanceId == id { return }
                choose(page: false) { privateRequest = PrivateRoomRequest(instanceId: id) }
            },
            current: overPrivate.map { SideMenuView.Place.projects($0.instanceId) } ?? currentPage,
            marks: overPrivate == nil,
            openYourName: { choose(page: false) { editingName = true } },
            openInstances: { choose(page: false) { showingComputers = true } },
            manageAgents: { client in choose(page: false) { managingAgentsOn = OnInstance(client) } },
            openAppLock: { choose(page: false) { showingAppLock = true } })
    }

    private func afterPrivate(atOnce: Bool, _ action: @escaping () -> Void) {
        // Private opened over a New Project sheet: that goes too, before anything changes under it.
        if atOnce, path.isEmpty, addingToProject == nil, newProjectOn == nil { return action() }
        Task {
            await Self.nothingPresented()
            addingToProject = nil
            newProjectOn = nil
            action()
        }
    }

    /// Waits until no sheet or cover is up (2 seconds at most).
    private static func nothingPresented() async {
        #if os(iOS)
        for _ in 0..<40 {
            let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .compactMap(\.keyWindow).first
            guard window?.rootViewController?.presentedViewController != nil else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        #endif
    }

    private struct RestartQuestion { let client: GatewayClient; let status: HermesRestartReply? }

    private func leftPage(_ old: SideMenuView.Place, for new: SideMenuView.Place) {
        guard case .keys(let id) = old, new != old, let client = id.flatMap({ hosts.client(for: $0) }),
              client.takeRestartQuestion() else { return }
        Task { restartQuestion = RestartQuestion(client: client, status: await client.restartStatus()) }
    }

    private func restart(_ client: GatewayClient, now: Bool) {
        restartToast = LKToast(text: now ? RestartWords.restarting : RestartWords.waiting + "…")
        Task {
            do { try await client.restartHermes(now: now) } catch {
                restartToast = nil
                restartProblem = RestartWords.problem(error)
            }
        }
    }

    // MARK: - Pages (owner, 2026-11-22): Home, Board, Cron Jobs and Analytics are siblings, switched
    // from the left menu; each keeps the menu button where a Back button would be.

    /// The page on screen, with its instance's client of now. A new client (paired again) starts the page anew:
    /// what was loaded, and what's open on it, came from the old one, which is shut down.
    @ViewBuilder
    private var page: some View {
        if let client = currentPage.instance.flatMap({ hosts.client(for: $0) }) {
            Group {
                switch currentPage {
                case .board: BoardView(gateway: client)
                case .schedules: SchedulesView(gateway: client)
                case .analytics: AnalyticsView(gateway: client)
                case .skills: SkillsView(gateway: client)
                case .mcp: McpView(gateway: client)
                case .vault: VaultView(gateway: client)
                case .keys: KeysView(gateway: client)
                case .projects: projectsPage(client)
                case .home: EmptyView()  // (no instance)
                }
            }
            .id(client.id)
            .toolbar { menuToolbar }
        } else {
            homeFeed.toolbar { homeToolbar }
        }
    }

    private func show(_ place: SideMenuView.Place) {
        path = []
        currentPage = place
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
            // Hermes stops a working agent for a new chat without asking: so Lekora asks.
            .alert("\(newChatStops?.name ?? "") is still working",
                   isPresented: Binding(get: { newChatStops != nil }, set: { if !$0 { newChatStops = nil } }),
                   presenting: newChatStops) { stop in
                Button("Stop and Start New", role: .destructive) { startNewChat(stop.key, stoppingWork: true) }
                Button("Keep Working", role: .cancel) {}
            } message: { _ in
                Text("A new chat stops what it's doing. The chat stays in All Chats.")
            }
            .alert("Couldn't start a new chat", isPresented: Binding(get: { newChatFailure != nil },
                                                                     set: { if !$0 { newChatFailure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(newChatFailure ?? "")
            }
            .overlay {
                if let deletingName { LKBlockingProgress("Deleting \(deletingName)…") }
                if let startingNewChat { LKBlockingProgress("Starting a new chat with \(startingNewChat)…") }
            }
            .sheet(isPresented: $choosingNewChat) {
                NewChatPicker(agents: newChatAgents, hosts: hosts) { key in
                    choosingNewChat = false
                    startNewChat(key)
                }
            }
            // By the instance's id: paired again while one is open, it goes on with the new client.
            .sheet(item: $addingAgentOn) { on in
                if let client = hosts.client(for: on.id) {
                    AddAgentView(gateway: client, instanceName: name(of: client)) { created in
                        // The new agent is switched on and becomes the current chat.
                        path = [.chat(AgentKey(instanceId: on.id, profileId: created.profile_id))]
                    }
                }
            }
            .sheet(item: $newGroupOn) { on in
                if let client = hosts.client(for: on.id) {
                    GroupEditorView(gateway: client, group: nil) { made in
                        client.switchToProfile(made.key)
                        path = [.chat(AgentKey(instanceId: on.id, profileId: made.key))]
                    }
                }
            }
            .sheet(item: $managingAgentsOn) { on in
                if let client = hosts.client(for: on.id) {
                    ChooseProfilesView(gateway: client, mode: .edit)
                }
            }
            .addingToProjects($addingToProject, gateway: { chat in chat.instanceId.flatMap { hosts.client(for: $0) } })
            .sheet(item: $newProjectOn) { on in
                if let client = hosts.client(for: on.id) {
                    ProjectEditorSheet(gateway: client, project: nil) { made in
                        path = [.project(ProjectKey(instanceId: on.id, projectId: made.id))]
                    }
                }
            }
            // Its instance was forgotten: nothing left to do there.
            .onChange(of: hosts.clients.compactMap { $0.savedHost?.instanceId }) { _, ids in
                if let on = addingAgentOn, !ids.contains(on.id) { addingAgentOn = nil }
                if let on = newGroupOn, !ids.contains(on.id) { newGroupOn = nil }
                if let on = managingAgentsOn, !ids.contains(on.id) { managingAgentsOn = nil }
                if let on = newProjectOn, !ids.contains(on.id) { newProjectOn = nil }
                if path.contains(where: { if case .project(let key) = $0 { return !ids.contains(key.instanceId) }; return false }) { path = [] }
            }
            .sheet(isPresented: $showingComputers) {
                ComputersView(hosts: hosts)
            }
            .sheet(isPresented: $editingName) {
                YourNameView(hosts: hosts)
            }
            // A computer just paired (e.g. from a link) whose setup isn't done, or whose agents haven't been
            // chosen yet. One that can't be reached waits: the others can be used meanwhile.
            // "Add Hermes Instance" shows this itself.
            .sheet(item: Binding(get: { showingComputers ? nil : hosts.clients.first {
                $0.needsProfileChoice || ($0.isSettingUp && ($0.isOnline || $0.setupPages.status != nil && !$0.lastTryFailed))
            } },
                                 set: { _ in })) { client in
                SetupInstanceSheet(gateway: client)
                    .interactiveDismissDisabled()
            }
    }

    // MARK: - Home

    /// How often Home is drawn again while a chat or page covers it. Not never: swiping back shows it before the
    /// swipe is done, so it should be right by then.
    private static let coveredPause: TimeInterval = 2

    /// The feed, the search and the circles.
    private var homeList: some View {
        let agents = hosts.agentsByRecency
        let items = feedItems(agents)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: LK.Spacing.md) {
                LKSearchField("Search every chat", text: $searchText)
                    .padding(.bottom, 6)
                if !searchQuery.isEmpty {
                    searchList
                } else {
                    restartWaitingCards
                    circles(agents)
                    projectsRow
                    feed(items)
                }
            }
            .padding(.horizontal, LK.Spacing.lg)
            .padding(.bottom, 96)  // room for the compose button
            .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: items.map(\.id))
        }
        .scrollDismissesKeyboard(.immediately)
        .background(LK.Canvas.page.ignoresSafeArea())
    }

    private var homeFeed: some View {
        ZStack(alignment: .bottomTrailing) {
            // Every word an agent writes changes something here, also while its chat covers Home.
            CoveredHome(turn: path.isEmpty ? nil : Int(Date().timeIntervalSinceReferenceDate / Self.coveredPause)) { homeList }
                .equatable()
            LKComposeButton { compose() }
                .disabled(connectedClients.isEmpty)
                .padding(LK.Spacing.xl)
        }
        .renamingChats($pendingChatRename, gateway: { chat in chat.instance_id.flatMap { hosts.client(for: $0) } })
        .deletingChats($pendingChatDelete, gateway: { chat in chat.instance_id.flatMap { hosts.client(for: $0) } }) { chat in
            searchResults?.removeAll { $0.id == chat.id }
            deletedChats += 1
        }
        .navigationTitle("Lekora")
        .navigationSubtitle(subtitle)
        // One search for every agent's chats, on every instance (docs/continuity.md).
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

    /// While a restart waits for what's running (docs/restart.md): the way to stop waiting.
    @ViewBuilder
    private var restartWaitingCards: some View {
        ForEach(hosts.clients.filter { $0.restartWaiting && isConnected($0) }, id: \.id) { client in
            VStack(alignment: .leading, spacing: LK.Spacing.md) {
                Text(hosts.hasSeveral ? "Waiting to restart " + name(of: client) : RestartWords.waiting)
                    .font(LK.Typography.body.weight(.semibold))
                Text(RestartWords.waitingNote).font(LK.Typography.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                LKPillButton(RestartWords.now, systemImage: "arrow.clockwise", tint: LK.Palette.danger) {
                    restart(client, now: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .lkSoftCard(padding: 16)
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
            note("Search needs a connection to your Hermes instance.")
        } else if let results = searchResults?.filter({ !isDeleted($0) }), !results.isEmpty {
            ForEach(results) { chat in
                if let client = chat.instance_id.flatMap({ hosts.client(for: $0) }), let profile = chat.profile_id {
                    let item = HomeFeedItem(key: AgentKey(instanceId: client.savedHost?.instanceId ?? "", profileId: profile),
                                            client: client, chat: chat,
                                            card: HomeFeed.card(chat, agentName: agentLabel(profile, on: client), on: client,
                                                                highlighting: searchQuery))
                    feedCard(item)
                }
            }
        } else if searching || searchResults == nil {
            HStack { Spacer(); ProgressView(); Spacer() }
                .padding(.vertical, LK.Spacing.xl)
        } else {
            note("No chats with “\(searchQuery)”.")
        }
    }

    /// Deleted (here or on another phone) since the results came.
    private func isDeleted(_ chat: ChatSessionInfo) -> Bool {
        chat.instance_id.flatMap { hosts.client(for: $0) }?.isDeleted(chat) ?? false
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(LK.Typography.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center)
            .padding(.vertical, LK.Spacing.xl)
    }

    /// The agent's name, and its instance's once there are several.
    private func agentLabel(_ profileId: String, on client: GatewayClient) -> String {
        let agent = agentName(profileId, on: client)
        return hosts.hasSeveral ? agent + " · " + name(of: client) : agent
    }

    // MARK: Projects (docs/projects.md)

    /// Every instance's projects, the one changed last first. Nothing at all while there are none.
    private var allProjects: [(client: GatewayClient, project: ProjectSummary)] {
        hosts.clients.flatMap { client in (client.projects ?? []).map { (client: client, project: $0) } }
            .enumerated()
            .sorted {
                let (a, b) = ($0.element.project.updated_at ?? 0, $1.element.project.updated_at ?? 0)
                return a != b ? a > b : $0.offset < $1.offset
            }
            .map(\.element)
    }

    /// The side menu's Projects page: one instance's projects, and where a new one starts.
    private func projectsPage(_ client: GatewayClient) -> some View {
        let instance = client.savedHost?.instanceId ?? ""
        return ProjectsView(gateway: client, zoom: zoom, instanceId: instance,
                            open: { path = [.project(ProjectKey(instanceId: instance, projectId: $0))] },
                            create: { newProjectOn = OnInstance(client) })
    }

    @ViewBuilder
    private var projectsRow: some View {
        let all = allProjects
        if !all.isEmpty {
            LKDayHeader("Projects")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: LK.Spacing.md) {
                    ForEach(all, id: \.project.id) { item in projectCard(item, among: all) }
                    newProjectButton
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.vertical, LK.Spacing.xs)
            }
            .scrollClipDisabled()
            .padding(.horizontal, -LK.Spacing.lg)
        }
    }

    private func projectCard(_ item: (client: GatewayClient, project: ProjectSummary),
                             among all: [(client: GatewayClient, project: ProjectSummary)]) -> some View {
        let key = ProjectKey(instanceId: item.client.savedHost?.instanceId ?? "", projectId: item.project.id)
        let twice = all.contains { $0.client !== item.client && $0.project.name == item.project.name }
        return Button {
            path = [.project(key)]
        } label: {
            ProjectCardView(project: item.project, instanceName: twice ? name(of: item.client) : nil)
        }
        .buttonStyle(.lkPressable)
        .matchedTransitionSource(id: Self.projectZoomId(key), in: zoom)
    }

    @ViewBuilder
    private var newProjectButton: some View {
        let able = connectedClients.filter { $0.projects != nil }
        if able.count > 1 {
            Menu {
                Section("New Project On") {
                    ForEach(able, id: \.savedHost?.instanceId) { client in
                        Button(name(of: client)) { newProjectOn = OnInstance(client) }
                    }
                }
            } label: {
                ProjectAddTile()
            }
        } else {
            Button { newProjectOn = OnInstance(able.first) } label: { ProjectAddTile() }
                .buttonStyle(.lkPressable)
                .disabled(able.isEmpty)
        }
    }

    // MARK: Circles

    /// Every agent, then the group chats (docs/group-chats.md), along the top.
    private func circles(_ agents: [(key: AgentKey, client: GatewayClient, profile: ProfileData)]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(agents, id: \.key) { item in
                    agentCircle(item.key, client: item.client, profile: item.profile)
                }
                ForEach(hosts.clients, id: \.savedHost?.instanceId) { client in
                    ForEach(client.groups) { group in
                        groupCircle(group, on: client)
                    }
                }
            }
            .padding(.horizontal, LK.Spacing.lg)
            .padding(.vertical, LK.Spacing.xs)
        }
        .scrollClipDisabled()
        .padding(.horizontal, -LK.Spacing.lg)
        .padding(.bottom, LK.Spacing.xs)
    }

    private func agentCircle(_ key: AgentKey, client: GatewayClient, profile: ProfileData) -> some View {
        let id = profile.profile_id
        // Any of its chats (docs/multiple-chats.md).
        let content = LKAgentCircle.Content(id: id, palette: client.avatarPalettes[id], name: profile.name,
                                            unread: client.agentHasUnread(id), working: client.agentWorking(id),
                                            attention: client.agentNeedsYou(id))
        return Button {
            path = [.agent(key)]
        } label: {
            LKAgentCircle(content)
        }
        .buttonStyle(.lkPressable)
        .matchedTransitionSource(id: Self.circleZoomId(key), in: zoom)
        .contextMenu {
            Button("Continue", systemImage: "arrow.right.circle") { open(key, on: client) }
            Button("New Chat", systemImage: "square.and.pencil") { startNewChat(key) }
                .disabled(!isConnected(client))
            Button("All Chats", systemImage: "clock.arrow.circlepath") { path = [.allChats(key)] }
            // The default agent owns Hermes itself: it can't be deleted.
            if id != "default" {
                Divider()
                Button("Delete \(profile.name)…", systemImage: "trash", role: .destructive) {
                    pendingDelete = .agent(client, profile)
                }
                .disabled(!isConnected(client))
            }
        }
        .accessibilityHint(hosts.hasSeveral ? "On \(name(of: client))" : "")
    }

    private func groupCircle(_ group: GroupData, on client: GatewayClient) -> some View {
        let key = AgentKey(instanceId: client.savedHost?.instanceId ?? "", profileId: group.key)
        let content = LKAgentCircle.Content(id: group.key, members: group.members, memberPalettes: client.avatarPalettes,
                                            name: group.name, unread: client.hasUnread(group.key),
                                            working: client.agentActivity[group.key] != nil,
                                            attention: client.openPrompt(for: group.key) != nil)
        return Button {
            open(key, on: client)
        } label: {
            LKAgentCircle(content)
        }
        .buttonStyle(.lkPressable)
        .contextMenu {
            Button("Open", systemImage: "arrow.right.circle") { open(key, on: client) }
            Divider()
            Button("Delete Group…", systemImage: "trash", role: .destructive) {
                pendingDelete = .group(client, group)
            }
            .disabled(!isConnected(client))
        }
    }

    // MARK: Feed

    /// Every agent's chats (from Hermes' overview, the Lekora one kept live from this phone) and
    /// the group chats, newest first.
    private func feedItems(_ agents: [(key: AgentKey, client: GatewayClient, profile: ProfileData)]) -> [HomeFeedItem] {
        let chats = agents.flatMap { item in
            HomeFeed.items(for: item.key, client: item.client, profile: item.profile,
                           agentName: agentLabel(item.profile.profile_id, on: item.client))
        }
        let groups = hosts.clients.flatMap { client in
            client.groups.compactMap { group in
                HomeFeed.groupItem(group, on: client, label: hosts.hasSeveral ? group.name + " · " + name(of: client) : group.name)
            }
        }
        return LKHomeFeed.newestFirst(chats + groups, date: \.card.date)
    }

    @ViewBuilder
    private func feed(_ items: [HomeFeedItem]) -> some View {
        if items.isEmpty {
            emptyFeed
        } else if layout == .byComputer {
            ForEach(hosts.clients, id: \.savedHost?.instanceId) { client in
                ComputerSectionHeader(name: name(of: client), state: hosts.shownState(of: client))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 6)
                    .padding(.top, 6)
                ForEach(items.filter { $0.client === client }) { item in feedCard(item) }
            }
        } else {
            ForEach(LKHomeFeed.sections(items, date: \.card.date)) { section in
                LKDayHeader(section.title)
                ForEach(section.items) { item in feedCard(item) }
            }
        }
    }

    private var emptyFeed: some View {
        VStack(spacing: LK.Spacing.sm) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.largeTitle)
                .foregroundStyle(LK.Palette.accent)
                .symbolEffect(.bounce, options: .nonRepeating)
            Text("No chats yet")
                .font(LK.Typography.headline)
            Text(hosts.agentsByRecency.isEmpty
                 ? "Your agents show up here once your Hermes instance is connected."
                 : "Tap \(Image(systemName: "square.and.pencil")) to start one, or tap an agent above.")
                .font(LK.Typography.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // clear of the compose button
        .frame(maxWidth: .infinity)
        .padding(.vertical, LK.Spacing.xxl)
    }

    private func feedCard(_ item: HomeFeedItem) -> some View {
        let zoomId = "home:" + item.id
        return Button {
            open(item, zoom: zoomId)
        } label: {
            LKFeedCard(item.card)
        }
        .buttonStyle(.lkPressable)
        .matchedTransitionSource(id: zoomId, in: zoom)
        .contextMenu {
            if item.chat.map({ item.client.hasMultipleChats ? item.client.opensAtOnce($0) : $0.current }) ?? true {
                Button("Continue", systemImage: "arrow.right.circle") { open(item, zoom: nil) }
            } else {
                Button("Read", systemImage: "text.bubble") { open(item, zoom: nil) }
            }
            if let chat = item.chat {
                Button("Rename", systemImage: "pencil") { pendingChatRename = chat }
                if item.client.projects != nil, let target = ProjectChatTarget(chat) {
                    Button("Add to Project", systemImage: "folder.badge.plus") { addingToProject = target }
                }
                Button("Delete…", systemImage: "trash", role: .destructive) { pendingChatDelete = chat }
            }
        }
        .lkFeedScrollTransition(reduceMotion: reduceMotion)
        .transition(reduceMotion ? .opacity : .asymmetric(
            insertion: .move(edge: .top).combined(with: .opacity),
            removal: .scale(scale: 0.94).combined(with: .opacity)))
    }

    /// A card: its chat, ready to type (one of several live ones, the Lekora chat, or a group), or another
    /// app's to read, where the first message continues it (docs/multiple-chats.md).
    private func open(_ item: HomeFeedItem, zoom zoomId: String?) {
        openTaps += 1  // a chat still being opened from an earlier tap stays where it is
        let client = item.client
        guard client.hasMultipleChats else {
            if let chat = item.chat, !chat.current {
                path = [.read(chat, zoom: zoomId)]
            } else {
                open(item.key, on: client)
            }
            return
        }
        guard let chat = item.chat else { return open(item.key, on: client, chat: item.live) }
        if let live = client.liveKey(for: chat) {
            open(item.key, on: client, chat: live)
        } else if client.opensAtOnce(chat) {
            // A past Lekora chat becomes a live one again.
            let before = path
            openTaps += 1
            let tap = openTaps
            Task {
                do {
                    let opened = try await client.openChat(chat.session_id, in: item.key.profileId)
                    guard path == before, tap == openTaps else { return }  // gone elsewhere meanwhile
                    client.showChat(opened)
                    path = [.chat(item.key)]
                } catch {
                    if path == before, tap == openTaps { path = [.read(chat)] }  // e.g. it's replying elsewhere
                }
            }
        } else {
            path = [.read(chat, zoom: zoomId)]
        }
    }

    // MARK: New chat

    /// Every agent a new chat can be with, on connected instances.
    private var newChatAgents: [(key: AgentKey, client: GatewayClient, profile: ProfileData)] {
        hosts.agentsByRecency.filter { isConnected($0.client) }
    }

    private func compose() {
        let agents = newChatAgents
        if agents.count == 1, let only = agents.first {
            startNewChat(only.key)
        } else if !agents.isEmpty {
            choosingNewChat = true
        }
    }

    /// A new chat, ready at once, beside the others (docs/multiple-chats.md). With a plugin that keeps one
    /// chat per agent: Hermes' own New Chat (`/new`), then that agent's chat, fresh. Choosing it is the
    /// go-ahead. From an agent's page, Back returns to the page.
    private func startNewChat(_ key: AgentKey, stoppingWork: Bool = false) {
        guard let client = hosts.client(for: key.instanceId) else { return }
        if client.newChat(with: key.profileId) != nil {
            newChats += 1
            if path.last == .agent(key) {
                path.append(.chat(key))
            } else {
                path = [.chat(key)]
            }
            return
        }
        startingNewChat = agentName(key.profileId, on: client)
        Task {
            defer { startingNewChat = nil }
            do {
                try await client.startNewChat(in: key.profileId, stoppingWork: stoppingWork)
                newChats += 1
                client.openAgent(key.profileId)
                if path.last == .agent(key) {
                    path.append(.chat(key))
                } else {
                    path = [.chat(key)]
                }
            } catch is NewChatWouldStopWork {
                newChatStops = NewChatStop(key: key, name: agentName(key.profileId, on: client))
            } catch {
                newChatFailure = error.localizedDescription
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
        case .agent(let key):
            if let client = hosts.client(for: key.instanceId),
               let profile = client.profiles.first(where: { $0.profile_id == key.profileId }) {
                AgentPageView(gateway: client, key: key, profile: profile,
                              instanceName: hosts.hasSeveral ? name(of: client) : nil, zoom: zoom,
                              continueChat: {
                                  client.openAgent(client.newestChat(of: key.profileId))
                                  path.append(.chat(key))
                              },
                              showChat: { chat in
                                  client.openAgent(chat)
                                  path.append(.chat(key))
                              },
                              newChat: { startNewChat(key) },
                              read: { chat, zoomId in path.append(.read(chat, zoom: zoomId)) },
                              openAll: { path.append(.allChats(key)) })
            }
        case .allChats(let key):
            if let client = hosts.client(for: key.instanceId) {
                PastChatsView(gateway: client, profileId: key.profileId, agentName: agentName(key.profileId, on: client),
                              openCurrent: { open(key, on: client) },
                              continued: { showOpened(key, on: client) },
                              showLive: { showOpened(key, on: client) })
            }
        case .project(let project):
            if let client = hosts.client(for: project.instanceId) {
                ProjectPageView(gateway: client, hosts: hosts, projectId: project.projectId,
                                openChat: { chat in
                                    openChat(AgentKey(instanceId: project.instanceId, profileId: ChatKey.agent(of: chat)),
                                             chat: chat, fromProject: project, on: client)
                                },
                                read: { chat in path.append(.read(chat)) })
                    .id(client.id)
            }
        case .read(let chat, _):
            if let key = route.key, let client = hosts.client(for: key.instanceId) {
                ChatReaderView(gateway: client, profileId: key.profileId, agentName: agentName(key.profileId, on: client),
                               chat: chat, continued: { showOpened(key, on: client) })
            }
        }
    }

    private func agentName(_ profileId: String, on client: GatewayClient) -> String {
        client.group(for: profileId)?.name ?? client.profiles.first { $0.profile_id == profileId }?.name ?? profileId
    }

    @ViewBuilder
    private func chat(for key: AgentKey) -> some View {
        if let client = hosts.client(for: key.instanceId) {
            WalkingSkeletonPingView(gateway: client, instanceName: name(of: client),
                                    profileName: agentName(key.profileId, on: client),
                                    unreadElsewhere: unreadElsewhere(than: client),
                                    computerName: hosts.hasSeveral ? name(of: client) : nil,
                                    openChat: { chat in path = [.chat(AgentKey(instanceId: key.instanceId, profileId: chat))] },
                                    openProject: { project in openProject(ProjectKey(instanceId: key.instanceId, projectId: project)) })
                // Back from a project page: the chat of this agent that was open stays open.
                .onAppear { if client.activeAgentId != key.profileId { client.switchToProfile(key.profileId) } }
        }
    }

    /// `key`: which of the agent's chats to show.
    private func openChat(_ chat: AgentKey, chat key: String, fromProject project: ProjectKey, on client: GatewayClient) {
        let next = Self.path(path, opening: chat, fromProject: project)
        guard path.last == .project(project) else { return }  // the page was left meanwhile
        let another = path.contains { if case .chat = $0 { return $0 != .chat(chat) } else { return false } }
        guard another else {
            client.openAgent(key)
            path = next
            return
        }
        // Another agent's chat was open underneath: it closes first. Swapped in one step, SwiftUI
        // kept showing the old one.
        let under = Array(next.dropLast())
        path = under
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard path == under else { return }  // gone somewhere else meanwhile
            client.openAgent(key)
            path = next
        }
    }

    /// A chat opened from a project's page. Nothing changes once that page is no longer on top (New Chat
    /// takes a few seconds). There's only ever one chat open (two copies would split what was typed): the
    /// same one underneath is gone back to, and another one takes its place, with what was over it.
    static func path(_ path: [Route], opening chat: AgentKey, fromProject project: ProjectKey) -> [Route] {
        guard path.last == .project(project) else { return path }
        guard let index = path.firstIndex(where: { if case .chat = $0 { return true } else { return false } }) else {
            return path + [.chat(chat)]
        }
        if path[index] == .chat(chat) { return Array(path[...index]) }
        return Array(path[..<index]) + [.chat(chat)]
    }

    /// From a chat: its project. Back to it when the chat was opened from there.
    private func openProject(_ key: ProjectKey) {
        if let index = path.lastIndex(of: .project(key)) {
            path.removeSubrange((index + 1)...)
        } else {
            path.append(.project(key))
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
                        Button(name(of: client)) { addingAgentOn = OnInstance(client) }
                            .disabled(!isConnected(client))
                    }
                }
                Section("New Group On") {
                    ForEach(hosts.clients, id: \.savedHost?.instanceId) { client in
                        Button(name(of: client)) { newGroupOn = OnInstance(client) }
                            .disabled(!isConnected(client) || client.profiles.count < 2)
                    }
                }
            } label: {
                Label("Add", systemImage: "plus")
            }
            .disabled(connectedClients.isEmpty)
        } else {
            Menu {
                Button("Add an Agent", systemImage: "person.badge.plus") { addingAgentOn = OnInstance(hosts.clients.first) }
                Button("New Group", systemImage: "person.3") { newGroupOn = OnInstance(hosts.clients.first) }
                    .disabled((hosts.clients.first?.profiles.count ?? 0) < 2)
            } label: {
                Label("Add", systemImage: "plus")
            }
            .disabled(connectedClients.isEmpty)
        }
    }

    /// Several instances: how the feed is arranged (settings are in the left menu).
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

    /// The instance's client of now (another one once it's paired again).
    private func current(_ client: GatewayClient) -> GatewayClient {
        client.savedHost.flatMap { hosts.client(for: $0.instanceId) } ?? client
    }

    private func delete(_ item: HomeDelete) {
        deletingName = item.name
        Task {
            defer { deletingName = nil }
            do {
                switch item {
                case .group(let client, let group): try await current(client).deleteGroup(group.group_id)
                case .agent(let client, let profile): _ = try await current(client).deleteProfile(profile.profile_id)
                }
            } catch {
                deleteFailure = error.localizedDescription
            }
        }
    }

    /// The agent's chat (`chat`: which one; else the one used last).
    private func open(_ key: AgentKey, on client: GatewayClient, chat: String? = nil) {
        client.openAgent(chat ?? client.newestChat(of: key.profileId))
        path = [.chat(key)]
    }

    /// A chat that was just continued or opened, and so is the one on show already.
    private func showOpened(_ key: AgentKey, on client: GatewayClient) {
        if client.activeAgentId != key.profileId { client.openAgent(key.profileId) }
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
            total + other.enabledProfiles.filter { other.agentHasUnread($0.profile_id) }.count
        }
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

// MARK: - The feed's cards (docs/home-feed.md)

/// A card on Home or an agent's page: the chat it opens and how it looks.
struct HomeFeedItem: Identifiable {
    let key: AgentKey
    let client: GatewayClient
    /// The chat as Hermes lists it; nil for a group chat, or for the Lekora chat before Hermes lists it.
    let chat: ChatSessionInfo?
    var card: LKFeedCard.Content
    /// With several chats per agent: the live chat this card is, if it is one.
    var live: String? = nil
    var id: String { card.id }
}

@MainActor
enum HomeFeed {
    /// An agent's chats from every app (Hermes' overview: the latest and a few more), newest first; its live
    /// ones kept up to date from this phone. Then the ones Hermes doesn't list (yet).
    static func items(for key: AgentKey, client: GatewayClient, profile: ProfileData, agentName: String) -> [HomeFeedItem] {
        let id = profile.profile_id
        let overview = client.chatsOverview[id]
        var seen: Set<String> = []
        let chats = ([overview?.latest].compactMap { $0 } + (overview?.recent ?? []))
            .filter { seen.insert($0.session_id).inserted && !client.isDeleted($0) }
        let items = chats.map { chat in
            HomeFeedItem(key: key, client: client, chat: chat, card: card(chat, agentName: agentName, on: client),
                         live: client.liveKey(for: chat))
        }
        // Older than the chats listed, and nothing new in it: All Chats has it.
        return items + unlisted(key, client: client, agentName: agentName, beside: items,
                                since: chats.compactMap(\.lastDate).min())
    }

    /// What's on this phone that Hermes' list (`listed`) doesn't have: the Lekora chat, or, with several
    /// chats, each live one that has something new or is newer than `since`.
    static func unlisted(_ key: AgentKey, client: GatewayClient, agentName: String, beside listed: [HomeFeedItem],
                         since: Date?) -> [HomeFeedItem] {
        guard client.hasMultipleChats else {
            if !listed.contains(where: \.card.current), let lekora = lekoraCard(key, agentName: agentName, on: client) {
                return [HomeFeedItem(key: key, client: client, chat: nil, card: lekora)]
            }
            return []
        }
        let shown = Set(listed.compactMap(\.live))
        return client.chatKeys(of: key.profileId).filter { !shown.contains($0) }.compactMap { chat in
            guard let card = liveCard(chat, of: key, agentName: agentName, on: client) else { return nil }
            let news = card.unread || card.working != nil || card.attention != nil || client.isDraftOnly(chat)
            if !news, let since, (card.date ?? .distantPast) < since { return nil }
            return HomeFeedItem(key: key, client: client, chat: nil, card: card, live: chat)
        }
    }

    /// A chat as a card. A live one (or the Lekora chat) also says what the agent is doing, and its newest words.
    static func card(_ chat: ChatSessionInfo, agentName: String, on client: GatewayClient,
                     highlighting query: String? = nil) -> LKFeedCard.Content {
        let chat = client.retitled(chat)   // a rename from any phone shows straight away
        let profileId = chat.profile_id ?? ""
        var card = LKFeedCard.Content(
            id: chat.id, agentId: profileId, palette: client.avatarPalettes[profileId], agentName: agentName,
            title: LKChatText.preview(chat.nameInResults),
            preview: chat.title != nil ? chat.preview.map(LKChatText.preview) : nil,
            match: chat.match.map { LKChatText.highlighted(LKChatText.preview($0), query: query ?? "") },
            app: chat.sourceTag, source: chat.source, date: chat.lastDate,
            // With several chats every one opens ready to type: none is marked "Current".
            current: chat.current && !client.hasMultipleChats, active: chat.active ?? false)
        card.project = client.project(for: profileId, session: chat.session_id).map { $0.icon + " " + $0.name }
        let key = client.hasMultipleChats ? client.liveKey(for: chat) : chat.current ? profileId : nil
        if let key, query == nil { live(&card, profileId: key, on: client, session: chat.session_id, untitled: chat.title == nil) }
        return card
    }

    /// The Lekora chat from this phone's own messages, when Hermes' list doesn't have it (yet).
    static func lekoraCard(_ key: AgentKey, agentName: String, on client: GatewayClient) -> LKFeedCard.Content? {
        liveCard(key.profileId, of: key, agentName: agentName, on: client)
    }

    /// A chat this phone holds, without Hermes' summary of it. Nil: there's nothing in it.
    static func liveCard(_ chat: String, of key: AgentKey, agentName: String, on client: GatewayClient) -> LKFeedCard.Content? {
        let id = key.profileId
        let held = client.liveChats[chat]
        let hasMessages = client.timeline.entries(for: chat).contains { $0.role != .system }
        if client.isDraftOnly(chat) { return draftCard(chat, of: key, agentName: agentName, on: client) }
        guard hasMessages || client.chatWorking(chat) != nil || held?.preview != nil || held?.title != nil else { return nil }
        let title = [held?.title, client.chatSettings[chat]?.title].compactMap { $0 }.first { !$0.isEmpty }
        var card = LKFeedCard.Content(id: key.instanceId + "/" + chat + "/lekora", agentId: id,
                                      palette: client.avatarPalettes[id], agentName: agentName,
                                      title: title ?? held?.preview.map(LKChatText.preview) ?? "Lekora chat",
                                      app: "Lekora", source: "lekora", date: held?.lastDate,
                                      current: !client.hasMultipleChats)
        let session = client.currentChat[chat]
        card.project = client.project(for: chat, session: session).map { $0.icon + " " + $0.name }
        live(&card, profileId: chat, on: client, session: session, untitled: title == nil)
        return card
    }

    /// A new chat with something written or attached and nothing sent.
    static func draftCard(_ chat: String, of key: AgentKey, agentName: String, on client: GatewayClient) -> LKFeedCard.Content {
        let id = key.profileId
        let words = client.drafts[chat].map(LKChatText.preview) ?? ""
        let held = client.draftAttachments[chat]?.isEmpty == false ? "Files waiting to be sent"
            : client.draftRecordings[chat] != nil ? "A voice note waiting to be sent" : nil
        var card = LKFeedCard.Content(id: key.instanceId + "/" + chat + "/lekora", agentId: id,
                                      palette: client.avatarPalettes[id], agentName: agentName, title: "Draft",
                                      preview: words.isEmpty ? held : words, app: "Lekora", source: "lekora",
                                      date: client.liveChats[chat]?.lastDate, current: false)
        card.project = client.project(for: chat, session: nil).map { $0.icon + " " + $0.name }
        return card
    }

    /// A group chat's card: its last words, who said them (docs/group-chats.md).
    static func groupItem(_ group: GroupData, on client: GatewayClient, label: String) -> HomeFeedItem? {
        guard let last = client.timeline.entries(for: group.key).last(where: { $0.role != .system }) else { return nil }
        var preview = LKChatText.preview(last.text)
        if preview.isEmpty, let files = last.files { preview = LKFileText.preview(files) }
        // A login card's words name its website: said here in the same plain form as on the card.
        if let card = last.card, card.kind == .login { preview = "Needs your login for " + VaultList.cardSite(card) }
        if last.role == .user {
            preview = "You: " + preview
        } else if let speaker = last.speaker {
            preview = client.agentName(speaker) + ": " + preview
        }
        let key = AgentKey(instanceId: client.savedHost?.instanceId ?? "", profileId: group.key)
        let card = LKFeedCard.Content(
            id: key.instanceId + "/group/" + group.group_id, agentId: group.key, members: group.members,
            memberPalettes: client.avatarPalettes, agentName: label, title: group.name, preview: preview,
            app: "Group", source: "lekora", date: last.date, unread: client.hasUnread(group.key),
            working: client.agentActivity[group.key].map { AgentsHomeView.workingLine($0.status) },
            attention: client.openPrompt(for: group.key).map(LKPromptText.attention(for:)))
        return HomeFeedItem(key: key, client: client, chat: nil, card: card)
    }

    /// A live chat (`profileId`: its key): its newest words on this phone, what it's doing now,
    /// what it needs, whether there's something new.
    /// `untitled`: the chat has no title yet, so its newest words stand in for one (not repeated under it).
    /// `session`: the conversation it's on (words from an earlier one, or questions asked in the chat, don't count).
    static func live(_ card: inout LKFeedCard.Content, profileId: String, on client: GatewayClient, session: String? = nil,
                     untitled: Bool = false) {
        let last = client.timeline.entries(for: profileId).last { entry in
            entry.role != .system && entry.card == nil && (session == nil || entry.session == nil || entry.session == session)
        }
        if let last {
            var preview = LKChatText.preview(last.text)
            if last.voice != nil {
                preview = "Voice note" + (last.transcript.map { ": " + $0 } ?? "")
            } else if preview.isEmpty, let files = last.files {
                preview = LKFileText.preview(files)
            }
            if last.role == .user { preview = "You: " + preview }
            if !preview.isEmpty {
                if untitled { card.title = preview; card.preview = nil } else { card.preview = preview }
            }
            if let date = last.date, date > (card.date ?? .distantPast) { card.date = date }
        }
        card.working = client.chatWorking(profileId).map { AgentsHomeView.workingLine($0) }
        card.attention = client.chatAttention(profileId)
        card.unread = client.hasUnread(profileId)
    }
}

/// The compose button's question: which agent the new chat is with. One full-width row each, most
/// recent on top (the same order as Home's circles), in a sheet just tall enough for them.
struct NewChatPicker: View {
    let agents: [(key: AgentKey, client: GatewayClient, profile: ProfileData)]
    @ObservedObject var hosts: HostsModel
    let pick: (AgentKey) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var rowsHeight: CGFloat = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(agents, id: \.key) { agent in
                        Button {
                            pick(agent.key)
                        } label: {
                            LKAgentPickRow(row(agent))
                        }
                        .buttonStyle(.lkPressable)
                        .accessibilityLabel(label(agent))
                        .accessibilityHint("Starts a new chat")
                    }
                }
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.vertical, LK.Spacing.sm)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle("New Chat")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        // The rows and the bar above them; more agents than fit: the full height, scrolling.
        .presentationDetents(rowsHeight > 0 ? [.height(rowsHeight + 72)] : [.medium])
        .presentationDragIndicator(.visible)
    }

    private func label(_ agent: (key: AgentKey, client: GatewayClient, profile: ProfileData)) -> String {
        let content = row(agent)
        return [content.name, content.computer, content.detail].compactMap { $0 }.joined(separator: ", ")
    }

    private func row(_ agent: (key: AgentKey, client: GatewayClient, profile: ProfileData)) -> LKAgentPickRow.Content {
        let id = agent.profile.profile_id
        return .init(id: id, palette: agent.client.avatarPalettes[id], name: agent.profile.name,
                     detail: Self.detail(agent.key, agent.client, agent.profile),
                     computer: hosts.hasSeveral ? agent.client.savedHost?.instanceName ?? "Hermes" : nil)
    }

    /// What it's for; without that, the name of the last chat with it (untitled ones say nothing useful). The
    /// private project's picker says the same.
    static func detail(_ key: AgentKey, _ client: GatewayClient, _ profile: ProfileData) -> String? {
        let about = profile.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !about.isEmpty { return LKChatText.preview(about) }
        let last = HomeFeed.items(for: key, client: client, profile: profile, agentName: profile.name)
            .filter { $0.chat.map { client.retitled($0) }?.title?.isEmpty == false }
            .max { ($0.card.date ?? .distantPast) < ($1.card.date ?? .distantPast) }
        return last.map { "Last: " + $0.card.title }
    }
}

/// An agent or group waiting for its delete confirmation (press and hold its circle).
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

    /// Says which instance: two can have an agent or a group with the same name.
    @MainActor var message: String {
        switch self {
        case .group(let client, let group): return Self.groupWarning(group.name, on: InstanceWords.name(client))
        case .agent(let client, let profile): return AgentChoice.deleteWarning(profile.name, on: InstanceWords.name(client))
        }
    }

    static func groupWarning(_ name: String, on instance: String) -> String {
        "This deletes the \(name) group on \(instance). Its messages are deleted on every phone. The agents in it stay."
    }
}

// MARK: - Several chats per agent: what the screens ask (docs/multiple-chats.md)

/// With a plugin that keeps one chat per agent, each of these answers for the agent, as before.
extension GatewayClient {
    /// The keys of an agent's chats, the one used last first; its main chat always among them.
    func chatKeys(of agent: String) -> [String] {
        guard hasMultipleChats else { return [agent] }
        let live = liveChats(of: agent).map(\.key)
        return live.contains(agent) ? live : live + [agent]
    }

    /// The chat Continue opens: the one used last (not a new one left empty).
    func newestChat(of agent: String) -> String {
        guard hasMultipleChats, !GroupData.isKey(agent) else { return agent }
        return liveChats(of: agent).first {
            !isNotMadeYet($0.key) || !timeline.entries(for: $0.key).isEmpty || isDraftOnly($0.key)
        }?.key ?? agent
    }

    /// The live chat on a listed conversation, if one is.
    func liveKey(for chat: ChatSessionInfo) -> String? {
        guard hasMultipleChats, let agent = chat.profile_id, !GroupData.isKey(agent) else { return nil }
        if let on = liveChats(of: agent).first(where: { (currentChat[$0.key] ?? $0.session_id) == chat.session_id }) {
            return on.key
        }
        // The list says so, and nothing newer says that chat is on another conversation.
        guard let said = chat.chat_id ?? (chat.current ? agent : nil), ChatKey.agent(of: said) == agent,
              (currentChat[said] ?? liveChats[said]?.session_id) == nil else { return nil }
        return said
    }

    /// Whether tapping it goes straight to a chat you can type in: a live one, or a past Lekora chat.
    /// Another app's is read first; the first message continues it.
    func opensAtOnce(_ chat: ChatSessionInfo) -> Bool {
        guard hasMultipleChats else { return false }
        if liveKey(for: chat) != nil { return true }
        guard case .connected = state else { return false }
        return chat.source == "lekora"
    }

    /// What it's doing now in one chat ("" nothing said); nil while it isn't working there.
    func chatWorking(_ key: String) -> String? {
        if let activity = agentActivity[key] { return activity.status ?? "" }
        return liveChats[key]?.working == true ? "" : nil
    }

    /// What one chat waits on you for.
    func chatAttention(_ key: String) -> String? {
        if let card = openPrompt(for: key) { return LKPromptText.attention(for: card) }
        return liveChats[key]?.needs_you == true ? "Waiting for your answer" : nil
    }

    func agentWorking(_ agent: String) -> Bool { chatKeys(of: agent).contains { chatWorking($0) != nil } }

    func agentNeedsYou(_ agent: String) -> Bool { chatKeys(of: agent).contains { chatAttention($0) != nil } }

    /// The agent's other chats with a reply not read yet, or a question for you.
    func otherChatsWithNews(than key: String) -> Int {
        guard hasMultipleChats, !GroupData.isKey(key) else { return 0 }
        return chatKeys(of: ChatKey.agent(of: key))
            .filter { $0 != key && (hasUnread($0) || chatAttention($0) != nil) }.count
    }

    /// The agent is at work in another of its chats.
    func otherChatsWorking(than key: String) -> Bool {
        guard hasMultipleChats, !GroupData.isKey(key) else { return false }
        return chatKeys(of: ChatKey.agent(of: key)).contains { $0 != key && chatWorking($0) != nil }
    }

    /// Which of the agent's chats this is, in words; nil while nothing tells it apart.
    func chatName(_ key: String) -> String? {
        if isNotMadeYet(key) { return "New chat" }
        let chat = liveChats[key]
        if let title = [chat?.title, chatSettings[key]?.title].compactMap({ $0 }).first(where: { !$0.isEmpty }) { return title }
        return chat?.preview.map(LKChatText.preview).flatMap { $0.isEmpty ? nil : $0 }
    }
}

extension GatewayClient: Identifiable {
    public nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}

/// Home's list, left as it is while something covers it: worked out again only when `turn` changes (nil, not
/// covered: every time). Going through every agent's chats for each word that arrived made an open chat hitch.
private struct CoveredHome<Content: View>: View, Equatable {
    let turn: Int?
    let content: () -> Content

    nonisolated static func == (a: Self, b: Self) -> Bool { a.turn != nil && a.turn == b.turn }

    var body: some View { content() }
}

/// A Hermes instance's heading in "Group by Instance": its name, and whether it's connected.
private struct ComputerSectionHeader: View {
    let name: String
    let state: GatewayConnectionState

    private var status: String? {
        InstanceWords.health(state) == .connected ? nil : InstanceWords.short(state)
    }

    var body: some View {
        HStack(spacing: LK.Spacing.sm) {
            Image(systemName: "server.rack")
            Text(name)
            if let status {
                Text("· \(status)").foregroundStyle(.secondary)
            }
        }
        .font(LK.Typography.subheadline.weight(.semibold))
        .textCase(nil)
        .accessibilityElement(children: .combine)
    }
}
