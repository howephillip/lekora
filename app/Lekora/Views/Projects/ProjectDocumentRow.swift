import SwiftUI

/// A document card an agent made in one of the project's chats, on the Files tab: what it is, who made it and when.
struct ProjectDocumentRow: View {
    let document: ProjectDocument
    let agent: String
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let kind = ArtifactRendering.kindName(document.kind, language: document.language)
        let tint = ArtifactList.tint(ArtifactList.kind(document.card))
        let when = ArtifactWords.date(document.updated_at).map { LKTime.listLabel($0) }
        let version = document.version > 1 ? "v\(document.version)" : nil
        Button(action: open) {
            LKFileRowLayout(spacing: LK.Spacing.md) {
                Image(systemName: ArtifactRendering.symbol(document.kind))
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: 40, height: 40)
                    .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(document.title).font(LK.Typography.subheadline.weight(.semibold))
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    Text([kind, agent, when, version].compactMap { $0 }.joined(separator: " · "))
                        .font(LK.Typography.caption).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
            }
            .lkSoftCard(padding: 12)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([document.title, kind, "from \(agent)", when].compactMap { $0 }.joined(separator: ", "))
        }
        .buttonStyle(.lkPressable)
        .accessibilityHint("Opens it")
    }
}
