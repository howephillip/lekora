import SwiftUI

/// The "Private" choice for the New Project sheet. It is chosen only when a project is made: there's no turning an
/// existing project private, or back. Show it only for a new project, on a plugin that has Private.
///
/// With it on, don't call `createProject`: close the sheet and set a `PrivateRoomRequest(creating:)`, which asks for
/// (or chooses) the private PIN and makes the project inside Private. Private projects have no emoji.
struct PrivateProjectChoice: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.md) {
                Image(systemName: isOn ? "lock.fill" : "lock")
                    .foregroundStyle(LK.Palette.accent)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Private").font(LK.Typography.body.weight(.semibold))
                    Text(isOn ? "To open it, hold “Projects” in the side menu until your iPhone buzzes."
                         : "Only opens with your private PIN. Choose now: it can’t be changed later.")
                        .font(LK.Typography.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .tint(LK.Palette.accent)
        .lkSoftCard()
        .sensoryFeedback(.selection, trigger: isOn)
    }
}
