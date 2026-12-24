import SwiftUI

// MARK: - Buttons

/// The main action on a screen: prominent Liquid Glass in the accent tint, full width.
public struct LKPrimaryButton: View {
    private let title: String
    private let systemImage: String?
    private let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    public init(_ title: String, systemImage: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            LKButtonLabel(title: title, systemImage: systemImage)
                .foregroundStyle(isEnabled ? AnyShapeStyle(LK.Palette.onAccent) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.glassProminent)
        .tint(LK.Palette.accent)
        .controlSize(.large)
        // Can't be used yet: grey glass, but the page doesn't show through its words.
        .background { if !isEnabled { Capsule().fill(LK.Canvas.page) } }
    }
}

/// The system's bordered prominent button with the label in `onAccent` (white on the deep light-mode
/// teal, ink navy on the bright dark-mode teal), so its text stays readable in both.
public struct LKProminentButtonStyle: PrimitiveButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role, action: configuration.trigger) {
            configuration.label.foregroundStyle(LK.Palette.onAccent)
        }
        .buttonStyle(.borderedProminent)
    }
}

extension PrimitiveButtonStyle where Self == LKProminentButtonStyle {
    /// Bordered prominent, readable on the brand teal in light and dark mode.
    public static var lkProminent: LKProminentButtonStyle { LKProminentButtonStyle() }
}

/// Cards and tiles you tap: they press in a little, with a soft spring (a fade with Reduce Motion).
public struct LKPressableStyle: ButtonStyle {
    private let scale: CGFloat

    public init(scale: CGFloat = 0.97) {
        self.scale = scale
    }

    public func makeBody(configuration: Configuration) -> some View {
        LKPressable(configuration: configuration, scale: scale)
    }

    private struct LKPressable: View {
        let configuration: Configuration
        let scale: CGFloat
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
                .opacity(configuration.isPressed && reduceMotion ? 0.7 : 1)
                .animation(configuration.isPressed ? .spring(duration: 0.18, bounce: 0) : LK.Motion.snap,
                           value: configuration.isPressed)
        }
    }
}

extension ButtonStyle where Self == LKPressableStyle {
    /// A card or tile that presses in when touched.
    public static var lkPressable: LKPressableStyle { LKPressableStyle() }
}

/// Secondary actions: regular Liquid Glass. Pass `role: .destructive` for things like Forget Host.
public struct LKSecondaryButton: View {
    private let title: String
    private let systemImage: String?
    private let role: ButtonRole?
    private let action: () -> Void

    public init(_ title: String, systemImage: String? = nil, role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.role = role
        self.action = action
    }

    public var body: some View {
        Button(role: role, action: action) {
            LKButtonLabel(title: title, systemImage: systemImage)
                .foregroundStyle(role == .destructive ? LK.Palette.danger : .primary)
        }
        .buttonStyle(.glass)
        .controlSize(.large)
    }
}

private struct LKButtonLabel: View {
    let title: String
    let systemImage: String?

    var body: some View {
        Group {
            if let systemImage {
                Label(title, systemImage: systemImage)
            } else {
                Text(title)
            }
        }
        .font(LK.Typography.headline)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Text input

/// A single text field. `.surface` sits in content (forms); `.glass` floats in a bar.
public struct LKTextField: View {
    public enum Style {
        case surface
        case glass
    }

    private let placeholder: String
    @Binding private var text: String
    private let style: Style
    private let axis: Axis
    /// Inside the field on the right, e.g. the message bar's mic or Send (as in Messages).
    private let trailing: AnyView?
    /// Set: Paste also takes photos and files (the message bar), which go here.
    private let onPaste: (([NSItemProvider]) -> Void)?
    private let focus: FocusState<Bool>.Binding?
    private let focusRequest: Int

    public init(_ placeholder: String, text: Binding<String>, style: Style = .surface, axis: Axis = .horizontal,
                trailing: AnyView? = nil, focus: FocusState<Bool>.Binding? = nil, focusRequest: Int = 0,
                onPaste: (([NSItemProvider]) -> Void)? = nil) {
        self.focusRequest = focusRequest
        self.placeholder = placeholder
        self._text = text
        self.style = style
        self.axis = axis
        self.trailing = trailing
        self.focus = focus
        self.onPaste = onPaste
    }

    @ViewBuilder
    private var input: some View {
        #if canImport(UIKit)
        if let onPaste {
            LKPasteTextView(placeholder: placeholder, text: $text, focus: focus, focusRequest: focusRequest,
                            maxLines: 5, onPaste: onPaste)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
        } else {
            plainField
        }
        #else
        plainField
        #endif
    }

    @ViewBuilder
    private var plainField: some View {
        if let focus {
            TextField(placeholder, text: $text, axis: axis)
                .font(LK.Typography.body)
                .lineLimit(1...5)
                .padding(.vertical, LK.Spacing.md)
                .focused(focus)
        } else {
            TextField(placeholder, text: $text, axis: axis)
                .font(LK.Typography.body)
                .lineLimit(1...5)
                .padding(.vertical, LK.Spacing.md)
        }
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: LK.Radius.field, style: .continuous)
        let field = HStack(alignment: .bottom, spacing: LK.Spacing.xs) {
            input
            if let trailing {
                trailing
                    .padding(.vertical, (LK.Spacing.md * 2 + 22 - 32) / 2)  // centred on the first line
            }
        }
        .padding(.leading, LK.Spacing.lg)
        .padding(.trailing, trailing == nil ? LK.Spacing.lg : LK.Spacing.xs + 2)

        switch style {
        case .surface:
            field.background(LK.Surface.inset, in: shape)
        case .glass:
            field.glassEffect(LK.Glass.control, in: shape)
        }
    }
}

// MARK: - Status

/// A small glass capsule showing connection state.
public struct LKStatusBadge: View {
    public enum Status: Equatable {
        case connected
        case connecting
        case offline
        case problem
    }

    private let status: Status
    private let label: String?

    public init(_ status: Status, label: String? = nil) {
        self.status = status
        self.label = label
    }

    private var color: Color {
        switch status {
        case .connected: return LK.Palette.success
        case .connecting: return LK.Palette.accent
        case .offline: return .secondary
        case .problem: return LK.Palette.warning
        }
    }

    private var defaultLabel: String {
        switch status {
        case .connected: return "Connected"
        case .connecting: return "Connecting"
        case .offline: return "Offline"
        case .problem: return "Problem"
        }
    }

    public var body: some View {
        HStack(spacing: LK.Spacing.xs + LK.Spacing.xxs) {
            if status == .connecting {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: LK.Size.statusDot, height: LK.Size.statusDot)
            }
            Text(label ?? defaultLabel)
                .font(LK.Typography.captionStrong)
        }
        .padding(.horizontal, LK.Spacing.md)
        .padding(.vertical, LK.Spacing.xs + LK.Spacing.xxs)
        .glassEffect(LK.Glass.bar, in: Capsule())
        .accessibilityElement(children: .combine)
    }
}
