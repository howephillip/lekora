import SwiftUI

extension View {
    /// The standard screen background: base surface with a soft accent wash at the top,
    /// which also gives Liquid Glass controls some colour to pick up.
    public func lkScreenBackground() -> some View {
        background {
            ZStack {
                // In dark mode, the icon's ink navy, very faintly (docs/home-feed.md).
                Rectangle().fill(Color.lkAdaptive(light: (1, 1, 1), dark: (0.035, 0.055, 0.067)))
                LinearGradient(
                    colors: [LK.Palette.accent.opacity(0.14), LK.Palette.accent.opacity(0)],
                    startPoint: .top,
                    endPoint: .center
                )
            }
            .ignoresSafeArea()
        }
    }
}

extension View {
    /// Home's soft card (docs/home-feed.md), for any content: white (ink in the dark), round, a light
    /// shadow. `tint` washes it very lightly, for a card that wants attention.
    public func lkSoftCard(padding: CGFloat = 14, tint: Color? = nil) -> some View {
        modifier(LKSoftCardModifier(padding: padding, tint: tint))
    }
}

private struct LKSoftCardModifier: ViewModifier {
    let padding: CGFloat
    let tint: Color?
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                ZStack {
                    shape.fill(LK.Canvas.card)
                        // Only the card's: on the whole view, every pill and word in it would cast one too.
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0 : 0.06), radius: 10, y: 3)
                    if let tint { shape.fill(tint.opacity(colorScheme == .dark ? 0.12 : 0.08)) }
                }
            }
            .contentShape(shape)
    }
}

/// A small rounded button in a card ("Answer", "Approve"): filled for the main one, washed for others.
public struct LKPillButton: View {
    private let title: String
    private let systemImage: String?
    private let filled: Bool
    private let tint: Color
    private let action: () -> Void

    public init(_ title: String, systemImage: String? = nil, filled: Bool = false, tint: Color = LK.Palette.accent,
                action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.filled = filled
        self.tint = tint
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            LKPillLabel(title, systemImage: systemImage, filled: filled, tint: tint)
        }
        .buttonStyle(.lkPressable)
    }
}

/// The look of `LKPillButton`, for menus.
public struct LKPillLabel: View {
    private let title: String
    private let systemImage: String?
    private let filled: Bool
    private let tint: Color
    @Environment(\.isEnabled) private var isEnabled

    public init(_ title: String, systemImage: String? = nil, filled: Bool = false, tint: Color = LK.Palette.accent) {
        self.title = title
        self.systemImage = systemImage
        self.filled = filled
        self.tint = tint
    }

    public var body: some View {
        HStack(spacing: 6) {
            if let systemImage { Image(systemName: systemImage).imageScale(.small).accessibilityHidden(!title.isEmpty) }
            Text(title).lineLimit(1)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // one line, whole
        .font(LK.Typography.subheadline.weight(.semibold))
        // Off, it's grey, and its words can still be read ("Trying…").
        .foregroundStyle(!isEnabled ? Color.primary.opacity(0.6) : filled ? LK.Palette.onAccent : tint)
        .padding(.horizontal, 14)
        .frame(minHeight: 36)
        .background(!isEnabled ? Color.secondary.opacity(0.16) : filled ? tint : tint.opacity(0.13), in: Capsule())
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

/// Grouped content on a raised surface.
public struct LKCard<Content: View>: View {
    private let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        content
            .padding(LK.Spacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(LK.Canvas.card, in: RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
    }
}

/// An inline message about connection state: in progress, a problem, or information.
public struct LKNotice: View {
    public enum Kind {
        case progress
        case warning
        case info
    }

    private let kind: Kind
    private let message: String

    public init(_ kind: Kind, _ message: String) {
        self.kind = kind
        self.message = message
    }

    public var body: some View {
        HStack(alignment: .top, spacing: LK.Spacing.md) {
            switch kind {
            case .progress:
                ProgressView()
            case .warning:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(LK.Palette.warning)
            case .info:
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(LK.Palette.accent)
            }
            Text(message)
                .font(LK.Typography.callout)
                .foregroundStyle(kind == .progress ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .padding(LK.Spacing.lg)
        .background(LK.Canvas.card, in: RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// Covers the screen while something must finish before the user continues.
public struct LKBlockingProgress: View {
    private let title: String
    private let cancel: (() -> Void)?

    /// `cancel`: for a wait that can be given up.
    public init(_ title: String, cancel: (() -> Void)? = nil) {
        self.title = title
        self.cancel = cancel
    }

    public var body: some View {
        ZStack {
            Color.black.opacity(0.2).ignoresSafeArea()
            VStack(spacing: LK.Spacing.md) {
                VStack(spacing: LK.Spacing.md) {
                    ProgressView()
                    Text(title)
                        .font(LK.Typography.callout)
                }
                .accessibilityElement(children: .combine)
                if let cancel { LKPillButton("Cancel", action: cancel) }
            }
            .padding(LK.Spacing.xl)
            .glassEffect(LK.Glass.bar, in: RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
        }
        // VoiceOver stays here too, and says what it's waiting for.
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .onChange(of: title, initial: true) { LKSpoken.now(title) }
    }
}
