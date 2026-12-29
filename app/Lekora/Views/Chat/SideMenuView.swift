import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// How the side menu follows a finger: the arithmetic, apart from the screen (docs/multiple-instances.md).
enum SideMenuMotion {
    /// A drag that draws the menu out starts this near the left edge.
    static let edge: CGFloat = 24
    /// Let go faster than this (points a second) and the direction decides; slower, how far out the menu is.
    static let flick: CGFloat = 300

    /// How much of the menu shows (0 to 1) once a finger has moved `travel` points sideways (rightwards is
    /// positive) with the menu, which was open or closed when it took hold.
    static func shown(open: Bool, travel: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return open ? 1 : 0 }
        return min(1, max(0, (open ? 1 : 0) + travel / width))
    }

    /// Let go with this much showing, moving sideways at `velocity`: open, or closed?
    static func settlesOpen(shown: CGFloat, velocity: CGFloat) -> Bool {
        abs(velocity) > flick ? velocity > 0 : shown > 0.5
    }

    /// Whether a drag is the menu's: more sideways than up or down, and the way the menu can go.
    static func claims(opening: Bool, across: CGFloat, down: CGFloat) -> Bool {
        abs(across) > abs(down) && (opening ? across > 0 : across < 0)
    }

    /// A drag that draws the menu out also has to start at the edge.
    static func startsAtEdge(_ x: CGFloat) -> Bool { x <= edge }
}

/// What a finger has of the side menu, kept apart so only the menu is drawn again as it moves.
@Observable
final class SideMenuPull {
    /// How much of the menu shows (0 to 1) while a finger has it; nil when none does.
    var shown: CGFloat?

    /// The finger let go: on to open or closed. With Reduce Motion it's simply there.
    @MainActor func settle(_ isOpen: Binding<Bool>, to open: Bool, reduceMotion: Bool) {
        var motion = Transaction(animation: LK.Motion.panel)
        if reduceMotion {
            motion = Transaction()
            motion.disablesAnimations = true
        }
        withTransaction(motion) {
            isOpen.wrappedValue = open
            shown = nil
        }
    }
}

/// The side menu for a screen that covers Home and offers it too (Private's first page). Home builds it, so what's
/// chosen is done there.
struct SideMenuElsewhere {
    /// The menu over a page of this instance. `leave` closes that screen; then Home does what was chosen.
    let menu: @MainActor (_ isOpen: Binding<Bool>, _ pull: SideMenuPull, _ instanceId: String?,
                          _ leave: @escaping () -> Void) -> SideMenuView
}

extension EnvironmentValues {
    @Entry var sideMenuElsewhere: SideMenuElsewhere? = nil
}

extension View {
    /// A drag in from the left edge of this page draws the side menu out, following the finger. Only for a first
    /// page (`enabled`): on a page pushed over it, that drag stays Back.
    func sideMenuEdge(isOpen: Binding<Bool>, pull: SideMenuPull, enabled: Bool) -> some View {
        modifier(SideMenuEdge(isOpen: isOpen, pull: pull, enabled: enabled))
    }
}

private struct SideMenuEdge: ViewModifier {
    @Binding var isOpen: Bool
    let pull: SideMenuPull
    let enabled: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(SideMenuPan(opening: true, enabled: enabled, width: SideMenuView.width(typeSize),
                                 isOpen: $isOpen, pull: pull, reduceMotion: reduceMotion))
            // The page went from under the finger.
            .onDisappear { pull.shown = nil }
        #else
        content
        #endif
    }
}

#if os(iOS)
/// The finger on the side menu: in from the left edge to draw it out, or leftwards over it to put it away. Only a
/// sideways drag that way: up and down stays the page's scroll, and a tap stays a tap.
private struct SideMenuPan: UIGestureRecognizerRepresentable {
    let opening: Bool
    let enabled: Bool
    let width: CGFloat
    @Binding var isOpen: Bool
    let pull: SideMenuPull
    let reduceMotion: Bool

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var opening = true
        var enabled = false

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            enabled && (!opening || SideMenuMotion.startsAtEdge(touch.location(in: nil).x))
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            var way = pan.velocity(in: nil)
            if way == .zero { way = pan.translation(in: nil) }
            return SideMenuMotion.claims(opening: opening, across: way.x, down: way.y)
        }

        /// Ahead of the page's scroll and its rows' swipes, which go on as soon as this one gives up.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        context.coordinator.opening = opening
        context.coordinator.enabled = enabled
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.opening = opening
        context.coordinator.enabled = enabled
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        // In the window's terms: the menu moves under the finger.
        let shown = SideMenuMotion.shown(open: !opening, travel: pan.translation(in: nil).x, width: width)
        switch pan.state {
        case .began, .changed:
            pull.shown = shown
        case .ended:
            guard pull.shown != nil else { return }  // put away meanwhile (Private locked)
            pull.settle($isOpen, to: SideMenuMotion.settlesOpen(shown: shown, velocity: pan.velocity(in: nil).x),
                        reduceMotion: reduceMotion)
        case .cancelled, .failed:
            guard pull.shown != nil else { return }
            pull.settle($isOpen, to: isOpen, reduceMotion: reduceMotion)
        default:
            break
        }
    }
}
#endif

/// The menu that slides in from the left (docs/multiple-instances.md, "The side menu"): Home, the pages of one
/// Hermes instance, and Settings. With several instances, the one the pages are for is chosen at the top.
/// It follows the finger: drawn out from the left edge (`sideMenuEdge`), and dragged back left to close.
/// Tapping outside it closes it too.
struct SideMenuView: View {
    @ObservedObject var hosts: HostsModel
    @Binding var isOpen: Bool
    /// The finger's hold on it.
    let pull: SideMenuPull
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
    /// False over Private: no page in the menu is the one on screen.
    var marks = true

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
    let openAppLock: () -> Void

    /// The instance chosen last, by its id (a rename doesn't matter), kept on the phone.
    @AppStorage("menuInstance") private var remembered = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject private var appLock = AppLock.shared

    /// Wider for large text; what's behind stays in sight, to tap.
    static func width(_ typeSize: DynamicTypeSize) -> CGFloat { typeSize.isAccessibilitySize ? 328 : 304 }
    private var width: CGFloat { Self.width(typeSize) }
    /// How much of it shows, 0 to 1: the finger's while one has it.
    private var shown: CGFloat { pull.shown ?? (isOpen ? 1 : 0) }
    private var ids: [String] { hosts.clients.compactMap { $0.savedHost?.instanceId } }
    private var client: GatewayClient? { Self.chosen(remembered, of: ids).flatMap { hosts.client(for: $0) } }

    var body: some View {
        let shown = self.shown
        // With Reduce Motion it fades in and out where it is; under a finger it still follows.
        let fades = reduceMotion && pull.shown == nil
        // Always there, off to the left, so it can come out under a finger.
        ZStack(alignment: .leading) {
            // Darkens as the menu comes out.
            Color.black.opacity(0.4 * shown)
                .ignoresSafeArea()
                .onTapGesture { close() }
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
                        .shadow(color: .black.opacity(0.2 * shown), radius: 20, x: 4)
                        .ignoresSafeArea(edges: .vertical)
                }
                .offset(x: fades ? 0 : (shown - 1) * width)
                .opacity(fades ? shown : 1)
                .accessibilityAction(.escape) { close() }
        }
        #if os(iOS)
        .gesture(SideMenuPan(opening: false, enabled: isOpen, width: width, isOpen: $isOpen, pull: pull,
                             reduceMotion: reduceMotion))
        #endif
        .allowsHitTesting(isOpen)
        .accessibilityHidden(!isOpen)
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.panel), value: isOpen)
        .onChange(of: shown > 0) { _, showing in
            guard showing else { return }
            LKKeyboard.dismiss()
            if let start = Self.start(page: current, remembered: remembered, of: ids) { remembered = start }
        }
        // The instance of the page on screen was forgotten: that page has nothing to show.
        .onChange(of: ids) { _, now in
            if marks && Self.isStranded(current, of: now) { openHome() }
        }
        .sensoryFeedback(.selection, trigger: remembered) { _, _ in isOpen }
    }

    private func isCurrent(_ place: Place) -> Bool { marks && current == place }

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
                    item("Home", "house.fill", LK.Palette.accent, selected: isCurrent(.home)) { openHome() }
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
                row("Projects", "folder.fill", LK.Palette.accent, selected: isCurrent(.projects(id)))
                    .privateHold(onTap: { close(); openProjects(client) }, onPrivate: { close(); openPrivate(client) })
                    .accessibilityAddTraits(isCurrent(.projects(id)) ? .isSelected : [])
            } else {
                item("Projects", "folder.fill", LK.Palette.accent, selected: isCurrent(.projects(id))) { openProjects(client) }
            }
        }
        item("Board", "square.stack.3d.up.fill", KanbanBoard.ocean, selected: isCurrent(.board(id))) { openBoard(client) }
        item("Cron Jobs", "calendar.badge.clock", LK.Palette.warm, selected: isCurrent(.schedules(id))) { openSchedules(client) }
        item("Skills", "graduationcap.fill", KanbanBoard.plum, selected: isCurrent(.skills(id))) { openSkills(client) }
        item("MCP Servers", "puzzlepiece.extension.fill", KanbanBoard.slate, selected: isCurrent(.mcp(id))) { openMcp(client) }
        if client.hasVault {
            item("Vault", "lock.fill", LK.Palette.success, selected: isCurrent(.vault(id))) { openVault(client) }
        }
        if client.hasKeys {
            item("Keys", "key.fill", LK.Palette.success, selected: isCurrent(.keys(id))) { openKeys(client) }
        }
        item("Analytics", "chart.bar.xaxis", KanbanBoard.sand, selected: isCurrent(.analytics(id))) { openAnalytics(client) }
    }

    @ViewBuilder
    private var settings: some View {
        item("Your Name", "person.crop.circle", detail: hosts.clients.compactMap(\.userName).first { !$0.isEmpty }) { openYourName() }
        item("Hermes Instances", "server.rack", detail: InstanceWords.down(hosts.clients.map(hosts.shownState))) { openInstances() }
        if let client {
            item("Manage Agents", "person.2.fill", detail: hosts.hasSeveral ? "On " + InstanceWords.name(client) : nil) { manageAgents(client) }
        }
        item("App Lock", "lock", detail: appLock.isOn ? "On" : "Off") { openAppLock() }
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
