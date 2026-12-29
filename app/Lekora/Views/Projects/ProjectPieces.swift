import SwiftUI

// Projects' pieces on Home (docs/projects.md): the row of cards between the agents and the chats.

/// One project on one instance.
struct ProjectKey: Hashable {
    let instanceId: String
    let projectId: String
}

enum ProjectText {
    static let defaultIcon = "📁"
    static let maxName = 60
    static let maxGoal = 200

    /// The last emoji typed, or nil when what was typed has none (a project's icon is one emoji).
    static func emoji(in text: String) -> String? {
        text.last { character in
            guard let first = character.unicodeScalars.first else { return false }
            // Digits, "#" and "©" count as emoji to Unicode, but only as a longer sequence. Symbols further up
            // (a hammer, a plane) are emoji even without the mark that asks for the picture.
            return first.properties.isEmojiPresentation
                || (first.properties.isEmoji && (character.unicodeScalars.count > 1 || first.value > 0x238C))
        }.map(String.init)
    }
}

/// A project on Home: emoji, name, one status line and a thin progress bar.
struct ProjectCardView: View {
    let project: ProjectSummary
    /// Said under it only when two projects have the same name on different instances.
    var instanceName: String?
    /// The full width of the page, on the Projects page (Home's cards sit side by side).
    var wide = false

    var body: some View {
        ProjectCardFrame(name: project.name,
                         line: [project.statusLine, instanceName].compactMap { $0 }.joined(separator: " · "),
                         needsYou: project.needs_you > 0, progress: project.progress, wide: wide,
                         spoken: [project.name, project.statusLine, instanceName].compactMap { $0 }.joined(separator: ", ")) {
            Text(project.icon)
        }
    }
}

/// The card itself. Private projects are drawn with it too, from plain words, with a lock for the emoji.
struct ProjectCardFrame<Icon: View>: View {
    let name: String
    let line: String
    var needsYou = false
    var progress: Double = 0
    var wide = false
    /// For VoiceOver.
    let spoken: String
    @ViewBuilder let icon: Icon
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 164

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: LK.Spacing.xxs) {
            icon.font(.title2).accessibilityHidden(true)
            Text(name)
                .font(LK.Typography.body.weight(.semibold))
                .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
            Text(line)
                .font(LK.Typography.caption)
                .foregroundStyle(needsYou ? AnyShapeStyle(LK.Palette.warning) : AnyShapeStyle(.secondary))
                .lineLimit(1)
            ProjectProgressBar(value: progress).padding(.top, LK.Spacing.sm)
        }
        .padding(14)
        .frame(width: wide ? nil : min(width, 280), alignment: .leading)
        .frame(maxWidth: wide ? .infinity : nil, alignment: .leading)
        .background(LK.Canvas.card, in: shape)
        .overlay { shape.strokeBorder(LK.Palette.accent.opacity(0.5), lineWidth: needsYou ? 1 : 0) }
        .shadow(color: .black.opacity(colorScheme == .dark ? 0 : 0.06), radius: 10, y: 3)
        .contentShape(shape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(.isButton)
    }
}

struct ProjectProgressBar: View {
    let value: Double

    var body: some View {
        Capsule()
            .fill(Color.secondary.opacity(0.18))
            .frame(height: 5)
            .overlay(alignment: .leading) {
                GeometryReader { room in
                    Capsule().fill(LK.Palette.accent).frame(width: room.size.width * value)
                }
            }
            .accessibilityHidden(true)
    }
}

/// The small "+" that ends the row.
struct ProjectAddTile: View {
    var body: some View {
        Image(systemName: "plus")
            .font(.title3.weight(.semibold))
            .foregroundStyle(LK.Palette.accent)
            .frame(width: 48)
            .frame(maxHeight: .infinity)
            .background(LK.Canvas.card.opacity(0.6), in: RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
            .accessibilityLabel("New Project")
    }
}
