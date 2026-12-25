import SwiftUI

// The top of a chat: who it is, what they run on, and the Auto-approve badge (docs/chat-screen.md).

/// The amber "Auto-approve" badge: the agent runs risky commands without asking.
struct LKAutoApproveBadge: View {
    var compact = false

    var body: some View {
        // An HStack, not a Label: in the navigation bar a Label shrinks to its icon.
        HStack(spacing: 3) {
            Image(systemName: "bolt.shield.fill")
            Text(compact ? "Auto" : "Auto-approve")
        }
        .font(.caption2.weight(.semibold))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(LK.Palette.warning.opacity(0.18), in: Capsule())
        .foregroundStyle(LK.Palette.warning)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Auto-approve is on: risky commands run without asking")
    }
}

/// The agent at the top of a chat: avatar, name, model and the amber badge. Its own view
/// so the navigation bar redraws it whenever the chat's settings change.
struct ChatHeaderTitle: View {
    @ObservedObject var gateway: GatewayClient
    let profileName: String
    /// The computer it's on, once there are several.
    let computer: String?
    /// What's happening while not connected; nil = connected (shows the model).
    let connection: String?
    let working: Bool

    private var subtitle: String? {
        if let connection { return connection }  // offline: just that, so it fits beside the buttons
        let detail = gateway.chatSettings[gateway.activeProfileId]?.model?.model.components(separatedBy: "/").last
        guard let computer else { return detail }
        return detail.map { "\(computer) · \($0)" } ?? computer
    }

    private var runsWithoutAsking: Bool {
        gateway.chatSettings[gateway.activeProfileId]?.runsWithoutAsking == true
    }

    var body: some View {
        HStack(spacing: LK.Spacing.sm) {
            if let group = gateway.group(for: gateway.activeProfileId) {
                LKGroupAvatar(members: group.members, palettes: gateway.avatarPalettes, size: 30, working: working)
            } else {
                LKAgentAvatar(id: gateway.activeProfileId, palette: gateway.avatarPalettes[gateway.activeProfileId],
                              size: 28, working: working)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(profileName)
                    .font(.headline)
                    .foregroundStyle(.primary)
                HStack(spacing: 4) {
                    if runsWithoutAsking { LKAutoApproveBadge(compact: true) }
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(runsWithoutAsking ? "Auto-approve is on" : "")
    }
}
