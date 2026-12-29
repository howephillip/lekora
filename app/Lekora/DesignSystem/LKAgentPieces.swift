import SwiftUI

// Agents, wherever a page lists what they have or lets you choose (docs/design-system.md, "Pages").

/// An agent as a circle to filter with: its bot, its name, and how many; a ring when it's chosen.
struct LKAgentFilterCircle<Avatar: View>: View {
    let name: String
    let count: Int
    /// What the number counts, for VoiceOver ("open").
    let unit: String
    let picked: Bool
    let dimmed: Bool
    @ViewBuilder let avatar: Avatar
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                avatar
                    .padding(5)
                    .overlay { Circle().strokeBorder(LK.Palette.accent, lineWidth: picked ? 2.5 : 0) }
                    .overlay(alignment: .topTrailing) {
                        Text("\(count)")
                            .font(LK.Typography.caption2Strong)
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(LK.Canvas.card, in: Capsule())
                            .overlay { Capsule().strokeBorder(LK.Canvas.page, lineWidth: 1.5) }
                            .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // bigger would cover the face
                    }
                Text(name)
                    .font(LK.Typography.caption.weight(picked ? .semibold : .regular))
                    .foregroundStyle(picked ? .primary : .secondary)
                    .lineLimit(1)
                    .frame(maxWidth: typeSize.isAccessibilitySize ? 180 : 72)
            }
            .opacity(dimmed ? 0.45 : 1)
        }
        .buttonStyle(.lkPressable)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), \(count) \(unit)")
        .accessibilityAddTraits(picked ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(picked ? "Shows everyone's" : "Shows only theirs")
    }
}

/// Every agent that has some, as circles in a row: tap one to see only its own. Nothing with one agent.
struct LKAgentFilter: View {
    @ObservedObject var gateway: GatewayClient
    let counts: [String: Int]
    let unit: String
    @Binding var picked: String?

    var body: some View {
        let shown = gateway.profiles.filter { (counts[$0.profile_id] ?? 0) > 0 || picked == $0.profile_id }
        if shown.count > 1 || picked != nil {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(shown) { profile in
                        let id = profile.profile_id
                        LKAgentFilterCircle(name: profile.name, count: counts[id] ?? 0, unit: unit, picked: picked == id,
                                      dimmed: picked != nil && picked != id) {
                            LKAgentAvatar(id: id, palette: gateway.avatarPalettes[id], size: 46)
                        } action: {
                            withAnimation(LK.Motion.snap) { picked = picked == id ? nil : id }
                        }
                    }
                }
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.vertical, 4)
            }
            .padding(.horizontal, -LK.Spacing.lg)
            .sensoryFeedback(.selection, trigger: picked)
        }
    }
}

/// The agents that have something, small: their bots (faded where it's off) and their names, or "All agents".
struct LKAgentsLine: View {
    @ObservedObject var gateway: GatewayClient
    let agents: [(id: String, on: Bool)]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let all = agents.count == gateway.profiles.count && agents.count > 1
        HStack(spacing: 6) {
            HStack(spacing: 3) {
                ForEach(agents.prefix(6), id: \.id) { agent in
                    LKAgentAvatar(id: agent.id, palette: gateway.avatarPalettes[agent.id], size: 20)
                        .opacity(agent.on ? 1 : 0.35)
                }
            }
            Text(all ? "All agents" : agents.map { gateway.agentName($0.id) }.joined(separator: ", "))
                .font(LK.Typography.caption)
                .foregroundStyle(.secondary)
                .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Agents: " + agents.map { gateway.agentName($0.id) + ($0.on ? "" : " (off)") }.joined(separator: ", "))
    }
}

/// One agent and whether it has something: its bot, its name, a few words, and what to do at the end
/// (a switch, Add, a menu).
struct LKAgentAccessRow<Trailing: View>: View {
    @ObservedObject var gateway: GatewayClient
    let id: String
    let words: String
    var wordsTint: Color?
    var faded = false
    var busy = false
    @ViewBuilder let trailing: Trailing

    var body: some View {
        LKHeadRow {
            HStack(spacing: LK.Spacing.md) {
                LKAgentAvatar(id: id, palette: gateway.avatarPalettes[id], size: 36).opacity(faded ? 0.45 : 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(gateway.agentName(id)).font(LK.Typography.body.weight(.medium)).lineLimit(1)
                    Text(words).font(LK.Typography.caption)
                        .foregroundStyle(wordsTint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
                }
            }
        } button: {
            if busy { ProgressView().frame(minWidth: 44, minHeight: 44) } else { HStack(spacing: LK.Spacing.sm) { trailing } }
        }
        .padding(.vertical, 6)
        .frame(minHeight: 56)
    }
}

/// Which agents get something: tap to choose, with All and None when there are several.
struct LKAgentPicker: View {
    @ObservedObject var gateway: GatewayClient
    @Binding var chosen: Set<String>
    /// Only these agents are offered; nil for every one.
    var among: [String]? = nil

    var body: some View {
        let profiles = gateway.profiles.filter { among?.contains($0.profile_id) ?? true }
        let ids = Set(profiles.map(\.profile_id))
        LKRowsCard {
            if ids.count > 2 {
                let all = chosen.isSuperset(of: ids)
                Button { chosen = all ? [] : ids } label: {
                    Text(all ? "Choose None" : "Choose All").font(LK.Typography.subheadline.weight(.semibold))
                        .foregroundStyle(LK.Palette.accent)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            ForEach(profiles) { profile in
                let id = profile.profile_id
                let on = chosen.contains(id)
                Button {
                    if on { chosen.remove(id) } else { chosen.insert(id) }
                } label: {
                    HStack(spacing: LK.Spacing.md) {
                        LKAgentAvatar(id: id, palette: gateway.avatarPalettes[id], size: 32)
                        Text(profile.name).foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title3)
                            .foregroundStyle(on ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(.tertiary))
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .sensoryFeedback(.selection, trigger: chosen)
    }
}
