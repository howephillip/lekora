import SwiftUI

// The way in to Private (docs/designs/next/private-projects.png, 7 and 8): press and hold the side menu's
// "Projects" row. A tap still opens Projects; nothing on screen says the hold is there.

/// How long the hold takes.
enum PrivateHoldTiming {
    /// Up to here it's a tap. Past it the row grows and fills, and letting go does nothing.
    static let tap: TimeInterval = 0.35
    /// From touching the row to the buzz.
    static let full: TimeInterval = 1.5
    /// A row that moves this far under the finger is being scrolled or swiped away.
    static let slip: CGFloat = 6
}

extension View {
    /// Makes this row's label a button: a tap does `onTap`; holding it about 1.5 s grows and fills it, buzzes and
    /// offers "Private", which does `onPrivate`. Letting go early, scrolling or swiping gives up. VoiceOver gets
    /// "Private" as an action. Apply it to the label itself, not to a `Button`.
    func privateHold(cornerRadius: CGFloat = 16, onTap: @escaping () -> Void,
                     onPrivate: @escaping () -> Void) -> some View {
        modifier(PrivateHoldModifier(cornerRadius: cornerRadius, onTap: onTap, onPrivate: onPrivate))
    }
}

private struct PrivateHoldModifier: ViewModifier {
    let cornerRadius: CGFloat
    let onTap: () -> Void
    let onPrivate: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// 0 to 1: how much of the row is filled.
    @State private var fill: CGFloat = 0
    @State private var lifted = false
    @State private var hold: Task<Void, Never>?
    /// This touch is no longer a tap.
    @State private var held = false
    @State private var offered = false
    @State private var chose = false
    @State private var buzzes = 0

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Button {
            if held { held = false } else { onTap() }
        } label: {
            content
        }
        .buttonStyle(PrivateHoldStyle(lifted: lifted, resting: !lifted && fill == 0, pressed: press) {
            ZStack {
                shape.fill(LK.Canvas.card)
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                    .opacity(lifted ? 1 : 0)
                if reduceMotion {
                    // Nothing moves: the whole row darkens instead.
                    shape.fill(LK.Palette.accent.opacity(0.42)).opacity(fill)
                } else {
                    shape.fill(LK.Palette.accent.opacity(0.14)).opacity(lifted ? 1 : 0)
                    Rectangle().fill(LK.Palette.accent.opacity(0.36))
                        .scaleEffect(x: fill, anchor: .leading)
                        .clipShape(shape)
                }
            }
        })
        // The list scrolled, or the menu is being swiped shut.
        .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { old, new in
            guard hold != nil, !offered, hypot(new.x - old.x, new.y - old.y) > PrivateHoldTiming.slip else { return }
            held = true
            giveUp()
        }
        .popover(isPresented: $offered, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
            choice.presentationCompactAdaptation(.popover)
        }
        .onChange(of: offered) { _, open in
            if !open { settle() }
        }
        .onDisappear { giveUp() }
        // The little menu isn't left showing for whoever picks the phone up.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .background else { return }
            offered = false
            giveUp()
        }
        .sensoryFeedback(.impact(weight: .heavy, intensity: 1), trigger: buzzes)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Private") { onPrivate() }
    }

    private var choice: some View {
        Button {
            chose = true
            offered = false
        } label: {
            HStack(spacing: LK.Spacing.xl) {
                Text("Private").lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "lock").accessibilityHidden(true)
            }
            .font(LK.Typography.body.weight(.semibold))
            .padding(.horizontal, 18)
            .frame(minWidth: 210, minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        // Once the little menu has gone: what comes next can't be presented over it.
        .onDisappear {
            guard chose else { return }
            chose = false
            onPrivate()
        }
    }

    private func press(_ down: Bool) {
        guard down else {
            giveUp()
            // The button's own action comes as the finger lifts; a touch after this one starts afresh.
            Task { @MainActor in held = false }
            return
        }
        held = false
        hold?.cancel()
        hold = Task { @MainActor in
            try? await Task.sleep(for: .seconds(PrivateHoldTiming.tap))
            guard !Task.isCancelled else { return }
            held = true
            let rest = PrivateHoldTiming.full - PrivateHoldTiming.tap
            withAnimation(LK.Motion.snap) { lifted = !reduceMotion }
            withAnimation(.linear(duration: rest)) { fill = 1 }
            try? await Task.sleep(for: .seconds(rest))
            guard !Task.isCancelled else { return }
            buzzes += 1
            offered = true
        }
    }

    private func giveUp() {
        hold?.cancel()
        hold = nil
        if !offered { settle() }
    }

    private func settle() {
        withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) {
            fill = 0
            lifted = false
        }
    }
}

/// The row under the finger: it presses in like the menu's other rows, then grows as it fills.
private struct PrivateHoldStyle<Behind: View>: ButtonStyle {
    let lifted: Bool
    /// Nothing of the hold is showing yet.
    let resting: Bool
    let pressed: (Bool) -> Void
    @ViewBuilder let behind: () -> Behind

    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration, lifted: lifted, resting: resting, pressed: pressed, behind: behind())
    }

    private struct Row: View {
        let configuration: Configuration
        let lifted: Bool
        let resting: Bool
        let pressed: (Bool) -> Void
        let behind: Behind
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let dipped = configuration.isPressed && resting
            configuration.label
                .background { behind.accessibilityHidden(true) }
                .scaleEffect(reduceMotion ? 1 : lifted ? 1.06 : dipped ? 0.97 : 1)
                .opacity(dipped && reduceMotion ? 0.7 : 1)
                .animation(LK.Motion.snap, value: dipped)
                .onChange(of: configuration.isPressed) { _, down in pressed(down) }
        }
    }
}

#Preview("Hold Projects") {
    ScrollView {
        HStack(spacing: LK.Spacing.md) {
            Image(systemName: "folder.fill").foregroundStyle(LK.Palette.accent)
                .frame(width: 34, height: 34)
                .background(LK.Palette.accent.opacity(0.16), in: Circle())
            Text("Projects").font(LK.Typography.body.weight(.medium)).foregroundStyle(.primary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, LK.Spacing.sm)
        .padding(.vertical, 7)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
        .privateHold(onTap: {}, onPrivate: {})
        .padding(LK.Spacing.lg)
    }
    .background(LK.Canvas.page)
}
