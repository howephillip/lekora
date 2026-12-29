import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The links Lekora opens from what an agent wrote: web pages, mail and phone numbers. Any other kind could make
/// Lekora or another app do something (a pairing link, a shortcut), so it stays plain text.
enum LKLinks {
    static func opens(_ url: URL) -> Bool {
        ["http", "https", "mailto", "tel"].contains(url.scheme?.lowercased() ?? "")
    }
}

extension EnvironmentValues {
    /// Set in Private (`privateSurface`): what's shown can't be selected or shared, and a copy stays on this
    /// iPhone for a minute.
    @Entry var lkPrivateText = false
}

extension View {
    /// Selectable, except in Private.
    @ViewBuilder
    func lkSelectable(unless isPrivate: Bool) -> some View {
        if isPrivate { textSelection(.disabled) } else { textSelection(.enabled) }
    }
}

/// One chat bubble. The user's sit on the right in the accent colour; the agent's on the
/// left on an inset surface. Bubbles are content, so they are solid, not glass.
public struct LKMessageBubble: View {
    public enum Sender {
        case user
        case agent
    }

    public enum Delivery: Equatable {
        case delivered
        case sending
        /// Written offline: sent once connected.
        case waiting
        case failed(String)
        /// The agent is still writing this reply: show a cursor at the end.
        case streaming
    }

    private let text: String
    private let sender: Sender
    private let delivery: Delivery
    /// Set: the long-press menu also offers Read Aloud (private chats).
    private let readAloud: (() -> Void)?

    public init(_ text: String, from sender: Sender, delivery: Delivery = .delivered,
                readAloud: (() -> Void)? = nil) {
        self.readAloud = readAloud
        self.text = text
        self.sender = sender
        self.delivery = delivery
    }

    private var isUser: Bool { sender == .user }

    /// Agents write Markdown: show **bold**, *italic*, `code` and links, keep line breaks,
    /// and drop blank lines around the text. The user's own text is shown exactly as typed.
    private var rendered: AttributedString {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = isUser ? AttributedString(trimmed) : Self.markdown(trimmed)
        if delivery == .streaming {
            result += AttributedString(" ▍")
        }
        return result
    }

    static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible)
        // Headings ("## Report") aren't inline Markdown: show them as bold lines.
        let headed = text.replacingOccurrences(of: #"(?m)^\s{0,3}#{1,6}\s+(.+?)\s*#*\s*$"#,
                                               with: "**$1**", options: .regularExpression)
        var result = (try? AttributedString(markdown: headed, options: options)) ?? AttributedString(text)
        for run in result.runs {
            if let link = run.link, !LKLinks.opens(link) { result[run.range].link = nil }
        }
        return result
    }

    public var body: some View {
        HStack {
            if isUser { Spacer(minLength: LK.Size.bubbleSideMargin) }

            VStack(alignment: isUser ? .trailing : .leading, spacing: LK.Spacing.xs) {
                Text(rendered)
                    .font(LK.Typography.body)
                    .foregroundStyle(isUser ? LK.Palette.onAccent : .primary)
                    .padding(.horizontal, LK.Spacing.md + LK.Spacing.xxs)
                    .padding(.vertical, LK.Spacing.sm + 1)
                    .background(isUser ? LK.Surface.accent : LK.Surface.inset,
                                in: RoundedRectangle(cornerRadius: LK.Radius.bubble, style: .continuous))
                    .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: LK.Radius.bubble, style: .continuous))
                    #if canImport(UIKit)
                    // What's shown, without Markdown marks (and not the typing cursor).
                    .modifier(LKCopyMenu(isUser ? text : String(Self.markdown(text).characters), readAloud: readAloud))
                    #endif
                    .opacity(delivery == .sending ? 0.6 : 1)

                switch delivery {
                case .delivered, .streaming:
                    EmptyView()
                case .sending:
                    Text("Sending…")
                        .font(LK.Typography.caption)
                        .foregroundStyle(.secondary)
                case .waiting:
                    Label("Offline · sends when connected", systemImage: "clock")
                        .font(LK.Typography.caption)
                        .foregroundStyle(.secondary)
                case .failed(let reason):
                    Label {
                        Text("Not delivered: \(reason)").foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(LK.Palette.danger)
                    }
                    .font(LK.Typography.caption)
                }
            }

            if !isUser { Spacer(minLength: LK.Size.bubbleSideMargin) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isUser ? "You: \(text)" : String(Self.markdown(text).characters))  // no ** read out
    }
}

/// The floating message bar, as in Messages: the + on the left, then the text field with its
/// action inside on the right (Send, or the mic while there's nothing to send).
public struct LKComposer: View {
    private let placeholder: String
    @Binding private var text: String
    private let canSend: Bool
    private let onSend: () -> Void
    private var focus: FocusState<Bool>.Binding
    /// Before the text field, e.g. the + for photos and files (docs/files.md).
    private let accessory: AnyView?
    /// Shown instead of the whole bar (recording or reviewing a voice note; docs/voice.md).
    private let replacement: AnyView?
    /// Which replacement it is: a new one animates in.
    private let replacementID: String?
    /// Shown inside the field instead of Send (the mic while there's nothing to send).
    private let action: AnyView?
    /// Photos and files pasted into the field (docs/files.md).
    private let onPaste: (([NSItemProvider]) -> Void)?
    /// Goes up each time the chat wants the keyboard.
    private let focusRequest: Int
    /// The text field's width, once it's on screen.
    @State private var width: CGFloat?
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(_ placeholder: String, text: Binding<String>, canSend: Bool,
                focus: FocusState<Bool>.Binding, accessory: AnyView? = nil, replacement: AnyView? = nil,
                replacementID: String? = nil, action: AnyView? = nil,
                onPaste: (([NSItemProvider]) -> Void)? = nil, focusRequest: Int = 0, onSend: @escaping () -> Void) {
        self.onPaste = onPaste
        self.focusRequest = focusRequest
        self.replacementID = replacementID
        self.placeholder = placeholder
        self._text = text
        self.canSend = canSend
        self.focus = focus
        self.accessory = accessory
        self.replacement = replacement
        self.action = action
        self.onSend = onSend
    }

    public var body: some View {
        GlassEffectContainer(spacing: LK.Spacing.sm) {
            if let replacement {
                replacement
                    .id(replacementID)
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.92, anchor: .trailing).combined(with: .opacity),
                        removal: .scale(scale: 0.96, anchor: .trailing).combined(with: .opacity)))
            } else {
                HStack(alignment: .bottom, spacing: LK.Spacing.sm) {
                    if let accessory { accessory }
                    LKTextField(shownPlaceholder, text: $text, style: .glass, axis: .vertical,
                                trailing: action ?? AnyView(sendButton), focus: focus, focusRequest: focusRequest,
                                onPaste: onPaste)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                }
                .transition(.scale(scale: 0.96, anchor: .trailing).combined(with: .opacity))
            }
        }
        .padding(.horizontal, LK.Spacing.lg)
        .padding(.vertical, LK.Spacing.sm)
    }

    private var sendButton: some View {
        LKSendArrow(enabled: canSend, action: onSend)
    }

    /// "Message Research Assistant", or "Message" when that would run under the mic (VoiceOver keeps the name).
    private var shownPlaceholder: String {
        #if canImport(UIKit)
        // The field's own edges, and the round button inside it.
        guard let width else { return placeholder }
        return Self.placeholder(placeholder, room: width - LK.Spacing.lg - LK.Spacing.xs * 2 - LK.Spacing.xxs - 32, typeSize: typeSize)
        #else
        return placeholder
        #endif
    }

    #if canImport(UIKit)
    /// The whole placeholder, or only its first word when it doesn't fit on one line.
    static func placeholder(_ whole: String, room: CGFloat, typeSize: DynamicTypeSize) -> String {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
        let needed = (whole as NSString).size(withAttributes: [.font: font]).width
        return needed <= room ? whole : String(whole.prefix { $0 != " " })
    }
    #endif
}

/// The round Send arrow (inside the message bar, and on a recorded voice note).
public struct LKSendArrow: View {
    private let enabled: Bool
    private let action: () -> Void
    /// Sends so far: a little hop and a tap of the haptics on each.
    @State private var sends = 0

    public init(enabled: Bool = true, action: @escaping () -> Void) {
        self.enabled = enabled
        self.action = action
    }

    public var body: some View {
        Button {
            sends += 1
            action()
        } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(LK.Palette.onAccent)
                .symbolEffect(.bounce.up, options: .speed(1.5), value: sends)
                .frame(width: 32, height: 32)
                .background(enabled ? LK.Palette.accent : Color.secondary.opacity(0.4), in: Circle())
                .animation(LK.Motion.snap, value: enabled)
        }
        .buttonStyle(.lkPressable)
        .sensoryFeedback(.impact(weight: .light), trigger: sends)
        .disabled(!enabled)
        .accessibilityLabel("Send")
    }
}

/// Shown while an agent works: softly pulsing dots (like iMessage), what it's doing when
/// Hermes says ("Bruce is searching the web…"), and how long it has been at it.
public struct LKTypingIndicator: View {
    private let status: String?
    private let since: Date?

    public init(status: String? = nil, since: Date? = nil) {
        self.status = status
        self.since = since
    }

    public var body: some View {
        HStack {
            HStack(spacing: LK.Spacing.sm) {
                LKTypingDots()
                if let line = statusLine {
                    Text(line)
                        .font(LK.Typography.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .contentTransition(.opacity)
                        .animation(.easeInOut(duration: 0.25), value: line)
                }
            }
            .padding(.horizontal, LK.Spacing.md + LK.Spacing.xxs)
            .padding(.vertical, LK.Spacing.md)
            .background(LK.Surface.inset, in: RoundedRectangle(cornerRadius: LK.Radius.bubble, style: .continuous))

            Spacer(minLength: LK.Size.bubbleSideMargin)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(statusLine.map { "Agent is working: \($0)" } ?? "Agent is typing")
    }

    /// "Searching the web · 3 min"; elapsed time from the first minute on.
    private var statusLine: String? {
        var parts: [String] = []
        if let status, !status.isEmpty { parts.append(status) }
        if let since {
            let minutes = Int(Date().timeIntervalSince(since) / 60)
            if minutes >= 1 { parts.append("\(minutes) min") }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Three dots that fade and swell in a continuous wave, redrawn every frame.
public struct LKTypingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { index in
                    let level = reduceMotion ? 0.6 : Self.level(time: time, index: index)
                    Circle()
                        .frame(width: 8, height: 8)
                        .scaleEffect(0.8 + 0.2 * level)
                        .opacity(0.3 + 0.7 * level)
                }
            }
            .foregroundStyle(.secondary)
        }
        .frame(height: 10)
    }

    /// 0…1: a smooth wave that passes from dot to dot every 1.3 s.
    static func level(time: TimeInterval, index: Int) -> Double {
        let period = 1.3
        let phase = (time / period) * 2 * .pi - Double(index) * 0.75
        let wave = (sin(phase) + 1) / 2
        return wave * wave * (3 - 2 * wave)  // ease in and out at the peaks
    }
}

/// Hermes' own notices ("Gateway online…"): a quiet centered line, not a chat bubble.
public struct LKSystemNotice: View {
    private let text: String
    @Environment(\.lkPrivateText) private var isPrivate

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        // Hermes' notices can be a few lines (e.g. after switching models); code marks are
        // dropped so the line reads as one piece.
        Text(LKMessageBubble.markdown(text.trimmingCharacters(in: .whitespacesAndNewlines)
                                        .replacingOccurrences(of: "`", with: "")))
            .font(LK.Typography.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .lineLimit(8)
            .truncationMode(.tail)
            .lkSelectable(unless: isPrivate)
            .padding(.horizontal, LK.Spacing.xl)
            .padding(.vertical, LK.Spacing.xs)
            .frame(maxWidth: .infinity)
    }
}

// MARK: - Drag left to see times

#if canImport(UIKit)
/// A pan that only starts for a leftward, mostly-horizontal drag, so vertical scrolling and
/// the system's swipe-right-to-go-back keep working. Reports how far left (0…) it is.
public struct LKLeftwardPan: UIGestureRecognizerRepresentable {
    private let onChange: (CGFloat) -> Void
    private let onEnd: () -> Void

    public init(onChange: @escaping (CGFloat) -> Void, onEnd: @escaping () -> Void) {
        self.onChange = onChange
        self.onEnd = onEnd
    }

    public func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    public func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    public func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        switch pan.state {
        case .began, .changed:
            onChange(max(0, -pan.translation(in: pan.view).x))
        case .ended, .cancelled, .failed:
            onEnd()
        default:
            break
        }
    }

    public final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        public func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return velocity.x < 0 && abs(velocity.x) > abs(velocity.y)
        }

        public func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                                      shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}
#endif

#if canImport(UIKit)
/// Long-press a message for Copy and Select Text… (as in Messages). Voice notes copy what was said.
/// In Private there's no Select Text or Share, and Copy doesn't reach the general clipboard's other devices.
public struct LKCopyMenu: ViewModifier {
    let text: String?
    let copyLabel: String
    let readAloud: (() -> Void)?
    @State private var selecting = false
    @Environment(\.lkPrivateText) private var isPrivate

    public init(_ text: String?, copyLabel: String = "Copy", readAloud: (() -> Void)? = nil) {
        self.readAloud = readAloud
        self.text = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.copyLabel = copyLabel
    }

    public func body(content: Content) -> some View {
        if let text, !text.isEmpty {
            content
                .contextMenu {
                    ForEach(Self.items(isPrivate: isPrivate, readsAloud: readAloud != nil), id: \.self) { item in
                        switch item {
                        case .copy:
                            Button(copyLabel, systemImage: "doc.on.doc") { Self.copy(text, isPrivate: isPrivate) }
                        case .select:
                            Button("Select Text…", systemImage: "text.cursor") { selecting = true }
                        case .readAloud:
                            if let readAloud { Button("Read Aloud", systemImage: "speaker.wave.2", action: readAloud) }
                        case .share:
                            ShareLink(item: text) { Label("Share…", systemImage: "square.and.arrow.up") }
                        }
                    }
                }
                .sheet(isPresented: $selecting) { LKSelectTextView(text: text) }
        } else {
            content
        }
    }

    enum Item {
        case copy, select, readAloud, share
    }

    static func items(isPrivate: Bool, readsAloud: Bool) -> [Item] {
        let all: [Item] = [.copy, .select, .readAloud, .share]
        return all.filter { item in
            switch item {
            case .copy: return true
            case .readAloud: return readsAloud
            case .select, .share: return !isPrivate
            }
        }
    }

    /// Private: as a Vault copy, on this iPhone only and gone after a minute.
    @MainActor
    static func copy(_ text: String, isPrivate: Bool, to board: UIPasteboard = .general) {
        if isPrivate {
            VaultPasteboard(board: board).copy(text)
        } else {
            board.string = text
        }
    }
}

/// The whole message, to select any part of it and copy.
struct LKSelectTextView: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SelectableText(text: text)
                .padding(.horizontal, LK.Spacing.lg)
                .background(LK.Canvas.page.ignoresSafeArea())
                .navigationTitle("Select Text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                    ToolbarItem(placement: .navigation) {
                        Button("Copy All") {
                            UIPasteboard.general.string = text
                            dismiss()
                        }
                    }
                }
        }
        .tint(LK.Palette.accent)
        .presentationDetents([.medium, .large])
    }

    private struct SelectableText: UIViewRepresentable {
        let text: String

        func makeCoordinator() -> Coordinator { Coordinator() }

        /// The links found in the text: only the kinds Lekora opens react to a tap or a long press.
        final class Coordinator: NSObject, UITextViewDelegate {
            private func opens(_ item: UITextItem) -> Bool {
                if case .link(let url) = item.content { return LKLinks.opens(url) }
                return true
            }

            func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
                opens(textItem) ? defaultAction : nil
            }

            func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem,
                          defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
                opens(textItem) ? UITextItem.MenuConfiguration(menu: defaultMenu) : nil
            }
        }

        func makeUIView(context: Context) -> UITextView {
            let view = UITextView()
            view.delegate = context.coordinator
            view.isEditable = false
            view.isSelectable = true
            view.font = .preferredFont(forTextStyle: .body)
            view.adjustsFontForContentSizeCategory = true
            view.backgroundColor = .clear
            view.dataDetectorTypes = [.link]
            view.textContainerInset = UIEdgeInsets(top: LK.Spacing.md, left: 0, bottom: LK.Spacing.xl, right: 0)
            view.text = text
            return view
        }

        func updateUIView(_ view: UITextView, context: Context) {
            if view.text != text { view.text = text }
        }
    }
}
#endif
