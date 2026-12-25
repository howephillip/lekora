import SwiftUI

// The pieces every page is made of, in Home's look (docs/design-system.md, "Pages"): a page of soft cards,
// tiles with a number, chips to choose with, rows that say a thing and change it, and one look for loading,
// nothing there and something wrong.

// MARK: - The page

/// A scrolling page of cards on Home's canvas. Pull to refresh with `.refreshable` on it.
struct LKPage<Content: View>: View {
    var spacing: CGFloat = LK.Spacing.md
    /// Room at the end for a floating button (96) or a bottom bar.
    var bottom: CGFloat = LK.Spacing.xl
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: spacing) { content }
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.top, LK.Spacing.xs)
                .padding(.bottom, bottom)
        }
        .scrollDismissesKeyboard(.immediately)
        .background(LK.Canvas.page.ignoresSafeArea())
    }
}

extension View {
    /// For a scroll with something under it: what's cut at its bottom edge fades out instead. Leave
    /// `LK.Spacing.xl` of room at the scroll's end, so its last line can come clear.
    func lkFadedBottom(_ on: Bool = true) -> some View {
        mask {
            VStack(spacing: 0) {
                Color.black
                LinearGradient(colors: [.black, on ? .clear : .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: LK.Spacing.xl)
            }
        }
    }

    /// The page's main button, always in reach at the bottom; what scrolls under it fades out.
    func lkBottomBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
        let bar = bar()
        return safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: LK.Spacing.sm) { bar }
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // leaves the page room
                .frame(maxWidth: .infinity)
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.top, LK.Spacing.lg)
                .padding(.bottom, LK.Spacing.sm)
                .background {
                    LinearGradient(stops: [.init(color: LK.Canvas.page.opacity(0), location: 0),
                                           .init(color: LK.Canvas.page.opacity(0.94), location: 0.35)],
                                   startPoint: .top, endPoint: .bottom)
                        .ignoresSafeArea(edges: .bottom)
                        .allowsHitTesting(false)
                }
        }
    }
}

/// A part of the page: "Paused 3".
struct LKSectionTitle: View {
    let title: String
    var count: Int?

    init(_ title: String, count: Int? = nil) {
        self.title = title
        self.count = count
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(title).foregroundStyle(.primary)
            if let count { Text("\(count)").monospacedDigit().foregroundStyle(.secondary) }
        }
        .font(LK.Typography.title)
        .padding(.leading, 4)
        .padding(.top, LK.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Small words under a card.
struct LKSectionNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(LK.Typography.footnote).foregroundStyle(LK.Palette.quietText)
            .padding(.horizontal, LK.Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One soft card with a row for each thing in it, a thin line between them.
struct LKRowsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group(subviews: content) { rows in
                ForEach(rows) { row in
                    if row.id != rows.first?.id { Divider() }
                    row
                }
            }
        }
        .padding(.vertical, -8)
        .lkSoftCard(padding: 14)
    }
}

// MARK: - Loading, nothing there, something wrong

/// "Asking Hermes…" while the first answer is on its way.
struct LKLoading: View {
    let text: String

    init(_ text: String = "Asking Hermes…") { self.text = text }

    var body: some View {
        VStack(spacing: LK.Spacing.md) {
            ProgressView()
            Text(text).font(LK.Typography.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 80)
        .accessibilityElement(children: .combine)
    }
}

/// Nothing here, not connected, or it didn't load: a symbol, a few plain words, and what to do.
struct LKEmpty: View {
    let symbol: String
    let title: String
    let words: String
    var tint: Color
    var button: String?
    var action: (() -> Void)?

    init(_ title: String, _ words: String, symbol: String = "checkmark.seal", tint: Color = LK.Palette.accent,
         button: String? = nil, action: (() -> Void)? = nil) {
        self.title = title
        self.words = words
        self.symbol = symbol
        self.tint = tint
        self.button = button
        self.action = action
    }

    var body: some View {
        VStack(spacing: LK.Spacing.sm) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(tint).accessibilityHidden(true)
            Text(title).font(LK.Typography.headline).multilineTextAlignment(.center)
            Text(words).font(LK.Typography.subheadline).foregroundStyle(LK.Palette.quietText).multilineTextAlignment(.center)
            if let button, let action {
                LKPillButton(button, filled: true, action: action).padding(.top, LK.Spacing.xs)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, LK.Spacing.xxl)
        .padding(.horizontal, LK.Spacing.lg)
    }

    /// The instance can't be reached.
    static func notConnected(_ what: String, _ instance: String?) -> LKEmpty {
        LKEmpty("Not Connected", "\(what) on \(instance ?? "your Hermes instance"). It shows when Lekora can reach it.", symbol: "wifi.slash")
    }

    static func failed(_ title: String, _ reason: String, retry: @escaping () -> Void) -> LKEmpty {
        LKEmpty(title, reason, symbol: "exclamationmark.triangle", tint: LK.Palette.warning, button: "Try Again", action: retry)
    }
}

// MARK: - Tiles, tags and chips

/// A number to see at a glance ("3 Needs You"); with an action it can be tapped, to show only those.
struct LKStatTile: View {
    let symbol: String
    let tint: Color
    let value: String
    let title: String
    /// Nothing to report (a zero): the number is quieter.
    var quiet = false
    var selected = false
    var dimmed = false
    var action: (() -> Void)?

    init(_ symbol: String, tint: Color, value: String, title: String, quiet: Bool = false, selected: Bool = false,
         dimmed: Bool = false, action: (() -> Void)? = nil) {
        self.symbol = symbol
        self.tint = tint
        self.value = value
        self.title = title
        self.quiet = quiet
        self.selected = selected
        self.dimmed = dimmed
        self.action = action
    }

    var body: some View {
        if let action {
            Button(action: action) { tile }
                .buttonStyle(.lkPressable)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(title), \(value)")
                .accessibilityHint(selected ? "Shows everything" : "Shows only these")
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        } else {
            tile
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(title), \(value)")
        }
    }

    private var tile: some View {
        VStack(alignment: .leading, spacing: 2) {
            Image(systemName: symbol)
                .font(.footnote.weight(.bold))
                .foregroundStyle(tint)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
                .frame(width: 28, height: 28)
                .background(tint.opacity(0.16), in: Circle())
            // The hidden ones keep each line's height when its words had to shrink, so tiles side by side match.
            ZStack(alignment: .leadingLastTextBaseline) {
                Text("0").font(.system(.title, design: .rounded).weight(.bold)).hidden()
                Text(value)
                    .font(.system(.title, design: .rounded).weight(.bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .contentTransition(.numericText())
                    .foregroundStyle(quiet ? .secondary : .primary)
            }
            ZStack(alignment: .leadingLastTextBaseline) {
                Text("0").font(LK.Typography.caption.weight(.medium)).hidden()
                Text(title)
                    .font(LK.Typography.caption.weight(.medium))
                    .foregroundStyle(LK.Palette.quietText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
        }
        .lkSoftCard(padding: 12, tint: selected ? tint : nil)
        .overlay {
            RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous)
                .strokeBorder(tint, lineWidth: selected ? 2 : 0)
        }
        .opacity(dimmed ? 0.6 : 1)
    }
}

/// Tiles side by side. At large text sizes four go two by two, and three go one under the other at the
/// largest: never a hole beside the last one.
struct LKStatGrid<Content: View>: View {
    let columns: Int
    @ViewBuilder let content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    private var across: Int {
        guard typeSize >= .xxxLarge, columns > 2 else { return columns }
        return columns.isMultiple(of: 2) ? 2 : typeSize.isAccessibilitySize ? 1 : columns
    }

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: across), spacing: 10) { content }
    }
}

/// A small word in its colour ("Paused", "Not vetted").
struct LKTag: View {
    let text: String
    var symbol: String?
    var tint: Color

    init(_ text: String, symbol: String? = nil, tint: Color = .secondary) {
        self.text = text
        self.symbol = symbol
        self.tint = tint
    }

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).imageScale(.small).foregroundStyle(tint).accessibilityHidden(!text.isEmpty) }
            Text(text).foregroundStyle(.primary.opacity(0.8)).lineLimit(1)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // one line, whole
        .font(LK.Typography.caption2Strong)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tint.opacity(0.14), in: Capsule())
    }
}

/// A capsule to choose with (a board, a status).
struct LKChip: View {
    var icon: String?
    var symbol: String?
    var tint: Color = LK.Palette.accent
    let title: String
    var count: Int?
    /// Behind it while it isn't chosen (`LK.Canvas.page` for chips inside a card, where the card's own colour wouldn't show).
    var fill: Color = LK.Canvas.card
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon, !icon.isEmpty {
                    Text(icon).accessibilityHidden(!title.isEmpty)
                } else if let symbol {
                    Image(systemName: symbol).imageScale(.small).foregroundStyle(tint).accessibilityHidden(!title.isEmpty)
                }
                Text(title).fontWeight(.semibold).lineLimit(1)
                if let count {
                    Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // one line, whole
            .font(LK.Typography.subheadline)
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(minHeight: 38)
            .background { Capsule().fill(selected ? AnyShapeStyle(tint.opacity(0.2)) : AnyShapeStyle(fill)) }
            .overlay { Capsule().strokeBorder(tint, lineWidth: selected ? 1.5 : 0) }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.lkPressable)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Small things side by side that go to the next line when there's no room.
struct LKFlow: SwiftUI.Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 6

    /// The width we get back when placing is the one we asked for, rounded to the screen's pixels. Without this
    /// slack the last item went to a second line that the card had no room for ("Add Files" over the next card).
    static let slack: CGFloat = 1

    /// Which items go on which line.
    static func lines(_ widths: [CGFloat], in width: CGFloat, spacing: CGFloat) -> [[Int]] {
        var lines: [[Int]] = []
        var x: CGFloat = 0
        for (index, item) in widths.enumerated() {
            if lines.isEmpty || x + item > width + slack {
                lines.append([])
                x = 0
            }
            lines[lines.count - 1].append(index)
            x += item + spacing
        }
        return lines
    }

    private func rows(_ width: CGFloat, _ subviews: Subviews) -> [(items: [(index: Int, size: CGSize)], height: CGFloat)] {
        let sizes = subviews.map { view in
            let size = view.sizeThatFits(.unspecified)
            return size.width > width + Self.slack ? view.sizeThatFits(ProposedViewSize(width: width, height: nil)) : size
        }
        return Self.lines(sizes.map(\.width), in: width, spacing: spacing).map { line in
            (items: line.map { ($0, sizes[$0]) }, height: line.map { sizes[$0].height }.max() ?? 0)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(proposal.width ?? .infinity, subviews)
        let width = rows.map { $0.items.reduce(0) { $0 + $1.size.width } + spacing * CGFloat(max($0.items.count - 1, 0)) }.max() ?? 0
        return CGSize(width: width, height: rows.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(rows.count - 1, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(bounds.width, subviews) {
            var x = bounds.minX
            for item in row.items {
                subviews[item.index].place(at: CGPoint(x: x, y: y + (row.height - item.size.height) / 2), proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }
}

/// A heading with its button at the end, or under it when they don't fit side by side.
struct LKHeadRow<Heading: View, Action: View>: View {
    @ViewBuilder let heading: Heading
    @ViewBuilder let button: Action

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { heading; Spacer(); button }
            // A button wider than the card gets smaller words, not cut ones.
            VStack(alignment: .leading, spacing: LK.Spacing.xs) { heading; button.minimumScaleFactor(0.5) }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Rows that say a thing and change it (in an LKRowsCard)

/// "Due — Tomorrow ›": what something is; tap to change it.
struct LKFactRow: View {
    let title: String
    let symbol: String
    let value: String
    var tint: Color?
    let action: () -> Void

    init(_ title: String, _ symbol: String, value: String, tint: Color? = nil, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.value = value
        self.tint = tint
        self.action = action
    }

    var body: some View {
        Button(action: action) { LKFactLabel(title: title, symbol: symbol, value: value, tint: tint, glyph: "chevron.right") }
            .buttonStyle(.plain)
    }
}

/// The same with a few fixed choices.
struct LKMenuRow<Choices: View>: View {
    let title: String
    let symbol: String
    let value: String
    /// What it does, in a line under its name.
    var words: String?
    var tint: Color?
    let choices: Choices

    init(_ title: String, _ symbol: String, words: String? = nil, value: String, tint: Color? = nil,
         @ViewBuilder choices: () -> Choices) {
        self.title = title
        self.symbol = symbol
        self.words = words
        self.value = value
        self.tint = tint
        self.choices = choices()
    }

    var body: some View {
        Menu { choices } label: { LKFactLabel(title: title, symbol: symbol, words: words, value: value, tint: tint, glyph: "chevron.up.chevron.down") }
            .buttonStyle(.plain)
    }
}

private struct LKFactLabel: View {
    let title: String
    let symbol: String
    var words: String?
    let value: String
    let tint: Color?
    let glyph: String
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24

    var body: some View {
        HStack(spacing: LK.Spacing.md) {
            Image(systemName: symbol).foregroundStyle(tint ?? LK.Palette.accent).frame(width: iconWidth)
                .accessibilityHidden(true)
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading) { name; valueText }
                Spacer(minLength: 0)
            } else {
                name
                Spacer(minLength: LK.Spacing.sm)
                valueText
            }
            Image(systemName: glyph).font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // words stay whole
        .foregroundStyle(.primary)
        .padding(.vertical, words == nil ? 0 : 8)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var name: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let words {
                Text(words).font(LK.Typography.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var valueText: some View {
        Text(value).foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary)).lineLimit(2)
            .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
    }
}

/// A row with a switch.
struct LKToggleRow: View {
    let title: String
    let symbol: String
    var words: String?
    /// Its icon and switch (amber for something risky that's on).
    var tint: Color
    @Binding var isOn: Bool
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ title: String, _ symbol: String, words: String? = nil, tint: Color = LK.Palette.accent, isOn: Binding<Bool>) {
        self.title = title
        self.symbol = symbol
        self.words = words
        self.tint = tint
        self._isOn = isOn
    }

    var body: some View {
        // At the largest sizes the words go under the switch, with the whole width.
        let below = typeSize.isAccessibilitySize ? words : nil
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            Toggle(isOn: $isOn) {
                HStack(spacing: LK.Spacing.md) {
                    Image(systemName: symbol).foregroundStyle(tint).frame(width: iconWidth).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                        if let words, below == nil { Text(words).font(LK.Typography.caption).foregroundStyle(LK.Palette.quietText) }
                    }
                }
            }
            .accessibilityHint(below ?? "")
            if let below { Text(below).font(LK.Typography.caption).foregroundStyle(LK.Palette.quietText).accessibilityHidden(true) }
        }
        .tint(tint)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // words stay whole
        .padding(.vertical, 8)
        .frame(minHeight: 48)
    }
}

// MARK: - What just happened

/// Something VoiceOver should say by itself, over whatever it's reading (nothing without VoiceOver).
enum LKSpoken {
    static func now(_ text: String) {
        var words = AttributedString(text)
        words.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(words).post()
    }
}

/// What just happened, for a few seconds, with Undo when there's a way back.
struct LKToast: Equatable {
    var id = UUID()
    var text: String
    var undo: (() -> Void)?
    static func == (a: LKToast, b: LKToast) -> Bool { a.id == b.id }

    /// What VoiceOver says: also where Undo is.
    var spoken: String {
        guard undo != nil else { return text }
        return text + (text.hasSuffix(".") ? "" : ".") + " Undo is near the bottom of the screen."
    }

    /// How long it stays, in seconds: with VoiceOver there's time to find Undo.
    func stays(voiceOver: Bool) -> Double { voiceOver && undo != nil ? 20 : 5 }
}

struct LKToastView: View {
    let toast: LKToast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: LK.Spacing.md) {
            Text(toast.text).font(LK.Typography.subheadline.weight(.medium)).lineLimit(6)
            if let undo = toast.undo {
                Button(action: undo) {
                    Text("Undo").font(LK.Typography.subheadline.weight(.bold)).foregroundStyle(LK.Palette.accent)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .padding(.vertical, -13)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        // Solid enough to read over cards.
        .background(LK.Canvas.card.opacity(0.92), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.quaternary, lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
        .padding(.horizontal, LK.Spacing.lg)
        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
    }
}

extension View {
    /// Shows it at the bottom for five seconds (20 with VoiceOver when there's Undo), `above` whatever floats there
    /// (100 for a compose button).
    func lkToast(_ toast: Binding<LKToast?>, above: CGFloat = 12) -> some View {
        modifier(LKToastModifier(toast: toast, above: above))
    }
}

private struct LKToastModifier: ViewModifier {
    @Binding var toast: LKToast?
    let above: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let toast { LKToastView(toast: toast).padding(.bottom, above) }
            }
            .animation(LK.Motion.respecting(reduceMotion, LK.Motion.snap), value: toast)
            .task(id: toast) {
                guard let shown = toast else { return }
                AccessibilityNotification.Announcement(shown.spoken).post()
                try? await Task.sleep(for: .seconds(shown.stays(voiceOver: voiceOver)))
                guard !Task.isCancelled else { return }
                toast = nil
            }
    }
}
