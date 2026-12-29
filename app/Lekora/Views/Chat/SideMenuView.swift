import SwiftUI

/// The menu that slides in from the left (docs/multiple-instances.md, "The side menu"): Home, the pages of one
/// Hermes instance, and Settings. With several instances, the one the pages are for is chosen at the top.
/// Tapping outside it, or swiping it left, closes it.
struct SideMenuView: View {
    @ObservedObject var hosts: HostsModel
    @Binding var isOpen: Bool
    let openBoard: (GatewayClient) -> Void
    let openSchedules: (GatewayClient) -> Void
    var openAnalytics: (GatewayClient) -> Void = { _ in }
    var openHome: () -> Void = {}
    var openSkills: (GatewayClient) -> Void = { _ in }
    var openMcp: (GatewayClient) -> Void = { _ in }
    var openVault: (GatewayClient) -> Void = { _ in }
    var openKeys: (GatewayClient) -> Void = { _ in }
    var openProjects: (GatewayClient) -> Void = { _ in }
    /// Private, by holding the Projects row (docs/private.md).
    var openPrivate: (GatewayClient) -> Void = { _ in }
    /// The page on screen, marked in the menu.
    var current: Place = .home

    /// A page the menu opens (per Hermes instance, by its id).
    enum Place: Equatable {
        case home
        case projects(String?)
        case board(String?)
        case schedules(String?)
        case analytics(String?)
        case skills(String?)
        case mcp(String?)
        case vault(String?)
        case keys(String?)

        var id: String { "\(self)" }

        /// The instance this page belongs to; Home is everyone's.
        var instance: String? {
            switch self {
            case .home: return nil
            case .projects(let id), .board(let id), .schedules(let id), .analytics(let id), .skills(let id), .mcp(let id), .vault(let id), .keys(let id): return id
            }
        }
    }

    /// The instance the menu's pages are for: the one chosen last, while it's still there; else the first.
    static func chosen(_ remembered: String, of ids: [String]) -> String? {
        ids.contains(remembered) ? remembered : ids.first
    }

    /// What the menu starts on when it opens: the instance of the page on screen, else the one chosen last.
    static func start(page: Place, remembered: String, of ids: [String]) -> String? {
        if let id = page.instance, ids.contains(id) { return id }
        return chosen(remembered, of: ids)
    }

    /// The page on screen belongs to an instance that isn't there any more.
    static func isStranded(_ page: Place, of ids: [String]) -> Bool {
        page != .home && !(page.instance.map(ids.contains) ?? false)
    }

    let openYourName: () -> Void
    let openInstances: () -> Void
    let manageAgents: (GatewayClient) -> Void

    /// The instance chosen last, by its id (a rename doesn't matter), kept on the phone.
    @AppStorage("menuInstance") private var remembered = ""
    /// Let go without closing: it springs back.
    @GestureState(resetTransaction: Transaction(animation: LK.Motion.snap)) private var drag: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject private var appLock = AppLock.shared
    @State private var showingAppLock = false

    /// Wider for large text; what's behind stays in sight, to tap.
    private var width: CGFloat { typeSize.isAccessibilitySize ? 328 : 304 }
    private var ids: [String] { hosts.clients.compactMap { $0.savedHost?.instanceId } }
    private var client: GatewayClient? { Self.chosen(remembered, of: ids).flatMap { hosts.client(for: $0) } }

    var body: some View {
        ZStack(alignment: .leading) {
            if isOpen {
                // Lightens as the menu is swiped away.
                Color.black.opacity(0.4 * (1 + max(-1, min(0, drag) / width)))
                    .ignoresSafeArea()
                    .onTapGesture { close() }
                    .transition(.opacity)
                    .accessibilityElement()
                    .accessibilityLabel("Close Menu")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { close() }
                    .accessibilitySortPriority(-1)  // after the menu itself
                panel
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
                    .background {
                        let shape = UnevenRoundedRectangle(bottomTrailingRadius: LK.Radius.card, topTrailingRadius: LK.Radius.card,
                                                           style: .continuous)
                        shape.fill(LK.Canvas.page)
                            .overlay { shape.strokeBorder(.quaternary, lineWidth: 0.5) }
                            .shadow(color: .black.opacity(0.2), radius: 20, x: 4)
                            .ignoresSafeArea(edges: .vertical)
                    }
                    .offset(x: min(0, drag))
                    .gesture(DragGesture(minimumDistance: 12)
                        .updating($drag) { value, state, _ in state = value.translation.width }
                        .onEnded { value in
                            if value.translation.width < -width / 4 || value.predictedEndTranslation.width < -width / 2 { close() }
                        })
                    .transition(reduceMotion ? .opacity : .move(edge: .leading))
                    .accessibilityAction(.escape) { close() }
            }
        }
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.panel), value: isOpen)
        .onChange(of: isOpen) { _, open in
            if open, let start = Self.start(page: current, remembered: remembered, of: ids) { remembered = start }
        }
        // The instance of the page on screen was forgotten: that page has nothing to show.
        .onChange(of: ids) { _, now in
            if Self.isStranded(current, of: now) { openHome() }
        }
        .sensoryFeedback(.selection, trigger: remembered) { _, _ in isOpen }
        .lkAppLockPage(isPresented: $showingAppLock)
    }

    private var panel: some View {
        // The title stays put; the rest scrolls below it (never under the status bar).
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: LK.Spacing.sm) {
                Image("LekoraMark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 40, height: 40)
                    .accessibilityHidden(true)
                Text("Lekora")
                    .font(LK.Typography.largeTitle)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, LK.Spacing.xl)
            .padding(.top, LK.Spacing.lg)
            .padding(.bottom, LK.Spacing.md)
            ScrollView {
                VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                    if hosts.hasSeveral, let client {
                        chooser(client).padding(.bottom, LK.Spacing.sm)
                    }
                    item("Home", "house.fill", LK.Palette.accent, selected: current == .home) { openHome() }
                    if let client {
                        pages(of: client)
                    }
                    Text("Settings")
                        .font(LK.Typography.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                        .padding(.leading, LK.Spacing.sm)
                        .padding(.top, LK.Spacing.lg)
                        .accessibilityAddTraits(.isHeader)
                    settings
                }
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.bottom, LK.Spacing.xl)
            }
            .scrollBounceBehavior(.basedOnSize)
            .clipped()
        }
    }

    // MARK: - Which instance

    private func chooser(_ client: GatewayClient) -> some View {
        let name = InstanceWords.name(client)
        let state = hosts.shownState(of: client)
        return Menu {
            ForEach(hosts.clients.filter { $0.savedHost != nil }) { other in
                Toggle(isOn: Binding(get: { other === client },
                                     set: { _ in if let id = other.savedHost?.instanceId { remembered = id } })) {
                    Text(InstanceWords.name(other))
                    Text(InstanceWords.short(hosts.shownState(of: other)))
                }
            }
        } label: {
            HStack(spacing: LK.Spacing.md) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(LK.Typography.headline).foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    InstanceStateLine(state: state, text: InstanceWords.short(state))
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(LK.Palette.accent)
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // names stay whole
            .lkSoftCard(padding: 14)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Hermes instance, \(name), \(InstanceWords.short(state))")
        .accessibilityHint("Chooses which instance the pages below are for")
    }

    // MARK: - Rows

    @ViewBuilder
    private func pages(of client: GatewayClient) -> some View {
        let id = client.savedHost?.instanceId
        // Not with a plugin from before projects (docs/projects.md).
        if client.projects != nil {
            if client.hasPrivate {
                // A tap opens Projects as ever; a hold is the way into Private. Nothing shows that it's there.
                row("Projects", "folder.fill", LK.Palette.accent, selected: current == .projects(id))
                    .privateHold(onTap: { close(); openProjects(client) }, onPrivate: { close(); openPrivate(client) })
                    .accessibilityAddTraits(current == .projects(id) ? .isSelected : [])
            } else {
                item("Projects", "folder.fill", LK.Palette.accent, selected: current == .projects(id)) { openProjects(client) }
            }
        }
        item("Board", "square.stack.3d.up.fill", KanbanBoard.ocean, selected: current == .board(id)) { openBoard(client) }
        item("Cron Jobs", "calendar.badge.clock", LK.Palette.warm, selected: current == .schedules(id)) { openSchedules(client) }
        item("Skills", "graduationcap.fill", KanbanBoard.plum, selected: current == .skills(id)) { openSkills(client) }
        item("MCP Servers", "puzzlepiece.extension.fill", KanbanBoard.slate, selected: current == .mcp(id)) { openMcp(client) }
        if client.hasVault {
            item("Vault", "lock.fill", LK.Palette.success, selected: current == .vault(id)) { openVault(client) }
        }
        if client.hasKeys {
            item("Keys", "key.fill", LK.Palette.success, selected: current == .keys(id)) { openKeys(client) }
        }
        item("Analytics", "chart.bar.xaxis", KanbanBoard.sand, selected: current == .analytics(id)) { openAnalytics(client) }
    }

    @ViewBuilder
    private var settings: some View {
        item("Your Name", "person.crop.circle", detail: hosts.clients.compactMap(\.userName).first { !$0.isEmpty }) { openYourName() }
        item("Hermes Instances", "server.rack", detail: InstanceWords.down(hosts.clients.map(hosts.shownState))) { openInstances() }
        if let client {
            item("Manage Agents", "person.2.fill", detail: hosts.hasSeveral ? "On " + InstanceWords.name(client) : nil) { manageAgents(client) }
        }
        item("App Lock", "lock", detail: appLock.isOn ? "On" : "Off") { showingAppLock = true }
    }

    private func item(_ title: String, _ symbol: String, _ tint: Color = .secondary, detail: String? = nil, selected: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button {
            close()
            action()
        } label: {
            row(title, symbol, tint, detail: detail, selected: selected)
        }
        .buttonStyle(.lkPressable)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func row(_ title: String, _ symbol: String, _ tint: Color, detail: String? = nil, selected: Bool) -> some View {
        HStack(spacing: LK.Spacing.md) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
                .frame(width: 34, height: 34)
                .background(tint.opacity(0.16), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(LK.Typography.body.weight(selected ? .semibold : .medium)).foregroundStyle(.primary)
                if let detail {
                    Text(detail).font(LK.Typography.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // words stay whole
        .padding(.horizontal, LK.Spacing.sm)
        .padding(.vertical, 7)
        .frame(minHeight: 48)
        .background {
            if selected { RoundedRectangle(cornerRadius: 16, style: .continuous).fill(LK.Palette.accent.opacity(0.18)) }
        }
        .contentShape(Rectangle())
    }

    private func close() {
        isOpen = false
    }
}
