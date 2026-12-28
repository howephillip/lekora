import SwiftUI

// Home's feed and the agent page (docs/home-feed.md): agent circles, chat cards, the compose
// button and the search field.

// MARK: - Where a chat happened

/// Which app a chat happened in, as a small glyph next to its name ("Desktop", "Lekora", …).
public enum LKAppGlyph {
    public static func symbol(for source: String?) -> String {
        switch source?.lowercased() {
        case "lekora": return "iphone"
        case "desktop", "hermes_app", "app", "electron", "web", "webui": return "desktopcomputer"
        case "tui", "cli", "terminal", "shell": return "terminal"
        case "telegram": return "paperplane"
        case "discord": return "bubble.left.and.bubble.right"
        case "slack": return "number"
        case "whatsapp", "signal", "sms", "imessage", "matrix": return "message"
        case "email", "mail": return "envelope"
        case "cron", "schedule", "scheduler": return "clock"
        case "api", "acp", "mcp": return "chevron.left.forwardslash.chevron.right"
        default: return "app"
        }
    }
}

// MARK: - Sections

/// Cards grouped Today / Yesterday / This Week / Earlier, newest first within each.
public struct LKFeedSection<Item: Identifiable>: Identifiable {
    public let title: String
    public let items: [Item]
    public var id: String { title }
}

public enum LKHomeFeed {
    public static func sections<Item: Identifiable>(_ items: [Item], date: (Item) -> Date?, now: Date = Date(),
                                                    calendar: Calendar = .current) -> [LKFeedSection<Item>] {
        let sorted = newestFirst(items, date: date)
        var buckets: [String: [Item]] = [:]
        for item in sorted {
            buckets[LKChatSections.day(date(item), now: now, calendar: calendar), default: []].append(item)
        }
        return LKChatSections.order.compactMap { title in
            buckets[title].map { LKFeedSection(title: title, items: $0) }
        }
    }

    /// Newest first; ones without a time last, in the order given.
    public static func newestFirst<Item>(_ items: [Item], date: (Item) -> Date?) -> [Item] {
        items.enumerated().sorted { a, b in
            switch (date(a.element), date(b.element)) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
    }
}

// MARK: - A chat as a card

/// One chat as a soft card: who (avatar and name), its title and last words, which app and when.
/// The chat Continue opens (the agent's current Lekora chat) carries a quiet "Current" tag.
public struct LKFeedCard: View {
    public struct Content: Equatable, Identifiable {
        public var id: String
        public var agentId: String
        public var palette: Int?
        /// A group chat: its members, drawn together.
        public var members: [String]?
        public var memberPalettes: [String: Int]
        public var agentName: String
        public var title: String
        public var preview: String?
        /// Searching: the matching words, with the searched words picked out.
        public var match: AttributedString?
        /// The app, for people ("Desktop") and as Hermes names it ("desktop").
        public var app: String?
        public var source: String?
        public var date: Date?
        /// The agent's current Lekora chat: what Continue opens.
        public var current: Bool
        /// Open in another app right now, or a turn is running there.
        public var active: Bool
        public var unread: Bool
        /// What the agent is doing right now ("Searching the web…").
        public var working: String?
        /// What it needs from you ("Needs your approval").
        public var attention: String?
        /// What the list is sorted by, at the end of the title instead of the time (which moves under it).
        public var measure: Measure?
        /// The project it's in, as "🛠 Garden Shed" (docs/projects.md).
        public var project: String?

        /// "$0.42", or a speech bubble and "42".
        public struct Measure: Equatable {
            public var symbol: String?
            public var text: String
            /// For VoiceOver: "42 messages".
            public var spoken: String

            public init(symbol: String? = nil, text: String, spoken: String) {
                self.symbol = symbol
                self.text = text
                self.spoken = spoken
            }
        }

        public init(id: String, agentId: String, palette: Int? = nil, members: [String]? = nil,
                    memberPalettes: [String: Int] = [:], agentName: String, title: String, preview: String? = nil,
                    match: AttributedString? = nil, app: String? = nil, source: String? = nil, date: Date? = nil,
                    current: Bool = false, active: Bool = false, unread: Bool = false, working: String? = nil,
                    attention: String? = nil, measure: Measure? = nil, project: String? = nil) {
            self.id = id
            self.agentId = agentId
            self.palette = palette
            self.members = members
            self.memberPalettes = memberPalettes
            self.agentName = agentName
            self.title = title
            self.preview = preview
            self.match = match
            self.app = app
            self.source = source
            self.date = date
            self.current = current
            self.active = active
            self.unread = unread
            self.working = working
            self.attention = attention
            self.measure = measure
            self.project = project
        }
    }

    private let content: Content
    private let showsAgent: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme

    public init(_ content: Content, showsAgent: Bool = true) {
        self.content = content
        self.showsAgent = showsAgent
    }

    private var look: LKAgentLook { LKAgentLook(id: content.agentId, palette: content.palette) }

    /// Something under the title (words, what it's doing, what it needs); without, the title gets two lines.
    private var hasLine: Bool {
        content.attention != nil || content.working != nil || content.match != nil || !(content.preview ?? "").isEmpty
    }

    public var body: some View {
        HStack(alignment: .top, spacing: LK.Spacing.md) {
            if showsAgent && !typeSize.isAccessibilitySize {
                avatar
            }
            VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                titleRow
                middle
                if let project = content.project {
                    // Beside who and where when there's room, else under them.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: LK.Spacing.sm) {
                            meta
                            projectChip(project)
                        }
                        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                            meta
                            projectChip(project)
                        }
                    }
                    .padding(.top, 1)
                } else {
                    meta.padding(.top, 1)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LK.Canvas.card, in: RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0 : 0.06), radius: 10, y: 3)
        .contentShape(RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityHint(content.current ? "Your current chat. Continue opens it." : "")
    }

    private func projectChip(_ words: String) -> some View {
        Text(words)
            .font(LK.Typography.caption2Strong)
            .foregroundStyle(LK.Palette.accent)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(LK.Palette.accent.opacity(0.13), in: Capsule())
            .accessibilityLabel("Project: \(words)")
    }

    @ViewBuilder
    private var avatar: some View {
        if let members = content.members {
            LKGroupAvatar(members: members, palettes: content.memberPalettes, size: 40, working: content.working != nil)
        } else {
            LKAgentAvatar(id: content.agentId, palette: content.palette, size: 40, working: content.working != nil)
        }
    }

    @ViewBuilder
    private var titleRow: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: LK.Spacing.xxs) {
                title.lineLimit(3)
                time
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
                title.lineLimit(hasLine ? 1 : 2).layoutPriority(1)
                Spacer(minLength: 0)
                time
            }
        }
    }

    private var title: some View {
        HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.xs) {
            if content.active {
                Circle()
                    .fill(LK.Palette.success)
                    .frame(width: 7, height: 7)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
                    .accessibilityLabel("Active now")
            }
            Text(content.title)
                .font(LK.Typography.body.weight(content.unread ? .bold : .semibold))
                .foregroundStyle(.primary)
        }
    }

    @ViewBuilder
    private var time: some View {
        HStack(spacing: 5) {
            if content.unread {
                Circle()
                    .fill(LK.Palette.accent)
                    .frame(width: 8, height: 8)
                    .accessibilityLabel("New messages")
            }
            if let measure = content.measure {
                HStack(spacing: 4) {
                    if let symbol = measure.symbol { Image(systemName: symbol).imageScale(.small).foregroundStyle(.secondary) }
                    Text(measure.text).monospacedDigit()
                }
                .font(LK.Typography.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(measure.spoken)
            } else if let date = content.date {
                Text(LKTime.listLabel(date))
                    .font(LK.Typography.footnote)
                    .foregroundStyle(content.unread ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    @ViewBuilder
    private var middle: some View {
        if let attention = content.attention {
            Label(attention, systemImage: "exclamationmark.circle.fill")
                .font(LK.Typography.subheadline.weight(.semibold))
                .foregroundStyle(LK.Palette.warning)
                .lineLimit(2)
        } else if let working = content.working {
            HStack(spacing: LK.Spacing.sm) {
                LKTypingDots()
                Text(working).lineLimit(2)
            }
            .font(LK.Typography.subheadline)
            .foregroundStyle(.secondary)
            .transition(.opacity)
        } else if let match = content.match {
            Text(match)
                .font(LK.Typography.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        } else if let preview = content.preview, !preview.isEmpty {
            Text(preview)
                .font(LK.Typography.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    @ViewBuilder
    private var meta: some View {
        if typeSize.isAccessibilitySize {
            // Big text: the agent on its own line, the app and the tag under it.
            VStack(alignment: .leading, spacing: LK.Spacing.xxs) {
                if showsAgent {
                    Text(content.agentName).fontWeight(.medium)
                }
                appAndTag
            }
            .font(LK.Typography.caption)
            .foregroundStyle(.secondary)
        } else {
            HStack(spacing: 5) {
                if showsAgent {
                    Text(content.agentName)
                        .fontWeight(.medium)
                        .lineLimit(1)
                }
                appAndTag
            }
            .font(LK.Typography.caption)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var appAndTag: some View {
        if typeSize.isAccessibilitySize {
            LKFlow(spacing: 8, lineSpacing: 2) { appAndTagPieces }  // whole words, on as many lines as it takes
        } else {
            HStack(spacing: 5) { appAndTagPieces }
        }
    }

    @ViewBuilder
    private var appAndTagPieces: some View {
        Group {
            if let app = content.app {
                HStack(spacing: 5) {
                    Image(systemName: LKAppGlyph.symbol(for: content.source))
                        .imageScale(.small)
                        .accessibilityHidden(true)
                    Text(app).lineLimit(1)
                }
            }
            if content.measure != nil, let date = content.date {
                Text((content.app == nil || typeSize.isAccessibilitySize ? "" : "· ") + LKTime.listLabel(date)).lineLimit(1)
            }
            if content.current {
                currentTag
            }
        }
    }

    /// Very quiet: a small capsule washed in the agent's colour.
    private var currentTag: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(LinearGradient(colors: [look.top, look.bottom], startPoint: .top, endPoint: .bottom))
                .frame(width: 6, height: 6)
            Text("Current")
        }
        .font(LK.Typography.caption2Strong)
        .foregroundStyle(.primary.opacity(0.75))
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(look.top.opacity(colorScheme == .dark ? 0.2 : 0.18)))
        .padding(.leading, 3)
        .fixedSize()
        .accessibilityLabel("Current chat")
    }
}

// MARK: - Agent circles

/// An agent (or group) along the top of Home. A ring only when there's something new or it's
/// working; while it works, the ring slowly turns (still with Reduce Motion on).
public struct LKAgentCircle: View {
    public struct Content: Equatable {
        public var id: String
        public var palette: Int?
        public var members: [String]?
        public var memberPalettes: [String: Int]
        public var name: String
        public var unread: Bool
        public var working: Bool
        public var attention: Bool

        public init(id: String, palette: Int? = nil, members: [String]? = nil, memberPalettes: [String: Int] = [:],
                    name: String, unread: Bool = false, working: Bool = false, attention: Bool = false) {
            self.id = id
            self.palette = palette
            self.members = members
            self.memberPalettes = memberPalettes
            self.name = name
            self.unread = unread
            self.working = working
            self.attention = attention
        }
    }

    private let content: Content
    private let size: CGFloat
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(_ content: Content, size: CGFloat = 60) {
        self.content = content
        self.size = size
    }

    private var lit: Bool { content.unread || content.working || content.attention }
    private var look: LKAgentLook {
        if let first = content.members?.first { return LKAgentLook(id: first, palette: content.memberPalettes[first]) }
        return LKAgentLook(id: content.id, palette: content.palette)
    }

    public var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle().fill(look.top.opacity(0.16))
                if let members = content.members {
                    LKGroupAvatar(members: members, palettes: content.memberPalettes, size: size * 0.9, working: content.working)
                } else {
                    LKAgentAvatar(id: content.id, palette: content.palette, size: size, working: content.working)
                }
            }
            .frame(width: size + 12, height: size + 12)
            .overlay { ring }
            .overlay(alignment: .topTrailing) {
                if content.attention {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: size * 0.3, weight: .bold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, LK.Palette.warning)
                        .background(Circle().fill(LK.Canvas.page).padding(-2))
                        .transition(.scale.combined(with: .opacity))
                        .accessibilityHidden(true)
                }
            }
            .animation(LK.Motion.snap, value: lit)
            Text(content.name)
                .font(LK.Typography.caption.weight(lit ? .semibold : .regular))
                .foregroundStyle(lit ? .primary : .secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: typeSize.isAccessibilitySize ? 180 : size + 20)  // large names stay whole
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(content.name)
        .accessibilityValue([content.attention ? "Needs you" : nil, content.working ? "Working" : nil,
                             content.unread ? "New messages" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private var ring: some View {
        if lit {
            LKMoving(paused: !content.working) { time in
                let turn = content.working ? ((time ?? 0) * 72).truncatingRemainder(dividingBy: 360) : 0
                Circle()
                    .strokeBorder(AngularGradient(colors: [look.top, look.bottom, look.top.opacity(content.working ? 0.25 : 1), look.top],
                                                  center: .center), lineWidth: 3)
                    .rotationEffect(.degrees(turn))
            }
            .transition(.opacity.combined(with: .scale(scale: 1.08)))
        }
    }
}

// MARK: - Compose and search

/// The floating New Chat button: glass, in the brand teal.
public struct LKComposeButton: View {
    private let symbol: String
    private let label: String
    private let action: () -> Void

    public init(_ label: String = "New Chat", symbol: String = "square.and.pencil", action: @escaping () -> Void) {
        self.label = label
        self.symbol = symbol
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title2.weight(.semibold))
                .foregroundStyle(LK.Palette.onAccent)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
                .frame(width: 60, height: 60)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(LK.Palette.accent).interactive(), in: Circle())
        .shadow(color: LK.Palette.accent.opacity(0.3), radius: 12, y: 6)
        .accessibilityLabel(label)
    }
}

/// An agent to choose from a list: its bot, its name large, one quiet line to tell it apart.
public struct LKAgentPickRow: View {
    public struct Content: Equatable {
        public var id: String
        public var palette: Int?
        public var name: String
        /// What it's for, or what you last talked about.
        public var detail: String?
        /// The instance it's on, once there are several.
        public var computer: String?

        public init(id: String, palette: Int? = nil, name: String, detail: String? = nil, computer: String? = nil) {
            self.id = id
            self.palette = palette
            self.name = name
            self.detail = detail
            self.computer = computer
        }
    }

    private let content: Content

    public init(_ content: Content) {
        self.content = content
    }

    public var body: some View {
        HStack(spacing: LK.Spacing.lg) {
            LKAgentAvatar(id: content.id, palette: content.palette, size: 46)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(content.name)
                        .font(LK.Typography.title)
                        .foregroundStyle(.primary)
                        .layoutPriority(1)
                    if let computer = content.computer {
                        Text("· \(computer)")
                            .font(LK.Typography.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                if let detail = content.detail, !detail.isEmpty {
                    Text(detail)
                        .font(LK.Typography.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 64)
        .contentShape(Rectangle())
    }
}

/// A search field in the page itself, on glass.
public struct LKSearchField: View {
    private let prompt: String
    @Binding private var text: String
    @FocusState private var focused: Bool

    public init(_ prompt: String, text: Binding<String>) {
        self.prompt = prompt
        self._text = text
    }

    public var body: some View {
        HStack(spacing: LK.Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .focused($focused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // stays inside the field
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(-12)
                .accessibilityLabel("Clear search")
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .glassEffect(LK.Glass.control, in: Capsule())
        .animation(LK.Motion.snap, value: text.isEmpty)
    }
}

public enum LKKeyboard {
    /// Puts the keyboard away. Done before another page opens: iOS brings back a keyboard that was still
    /// up when you left.
    @MainActor public static func dismiss() {
        #if canImport(UIKit)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }
}

/// "Today", "Yesterday", … over a run of cards.
public struct LKDayHeader: View {
    private let text: String

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        Text(text)
            .font(LK.Typography.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 6)
            .padding(.top, 6)
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// Feed cards settle in as they scroll into view (a little faded and smaller at the edges).
    public func lkFeedScrollTransition(reduceMotion: Bool) -> some View {
        scrollTransition(.animated(LK.Motion.snap)) { content, phase in
            content
                .opacity(phase.isIdentity ? 1 : 0.55)
                .scaleEffect(phase.isIdentity || reduceMotion ? 1 : 0.95)
        }
    }

    /// A zoom from `sourceID` when there is one (the circle or card it was opened from).
    @ViewBuilder
    public func lkZoom(from sourceID: String?, in namespace: Namespace.ID) -> some View {
        if let sourceID {
            #if os(iOS)
            navigationTransition(.zoom(sourceID: sourceID, in: namespace))
            #else
            self
            #endif
        } else {
            self
        }
    }
}

#Preview("Home feed pieces") {
    let palettes = LKAgentLook.assignPalettes(["default", "ted", "ashlyn", "carl"])
    ScrollView {
        VStack(alignment: .leading, spacing: 12) {
            LKSearchField("Search every chat", text: .constant(""))
            HStack(spacing: 14) {
                LKAgentCircle(.init(id: "default", palette: palettes["default"], name: "Lauren", unread: true))
                LKAgentCircle(.init(id: "ted", palette: palettes["ted"], name: "Ted", working: true))
                LKAgentCircle(.init(id: "ashlyn", palette: palettes["ashlyn"], name: "Ashlyn"))
                LKAgentCircle(.init(id: "carl", palette: palettes["carl"], name: "Carl", attention: true))
            }
            LKDayHeader("Today")
            LKFeedCard(.init(id: "1", agentId: "default", palette: palettes["default"], agentName: "Lauren", title: "Golf weekend",
                             preview: "Booked Lakeside for 7:40 Saturday. Want me to add it to your calendar?",
                             app: "Desktop", source: "desktop", date: Date().addingTimeInterval(-600)))
            LKFeedCard(.init(id: "2", agentId: "ted", palette: palettes["ted"], agentName: "Ted", title: "Stock trading losses",
                             preview: "Price saving is running.", app: "Lekora", source: "lekora", date: Date().addingTimeInterval(-3000),
                             current: true, unread: true, working: "Searching the web…"))
        }
        .padding(16)
    }
    .background(LK.Canvas.page)
}
