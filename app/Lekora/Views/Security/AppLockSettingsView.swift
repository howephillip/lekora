import SwiftUI

/// The App Lock page, from the side menu's Settings (docs/app-lock.md): one switch, and when it locks.
struct AppLockSettingsView: View {
    @ObservedObject var lock: AppLock
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LKPage {
                if !lock.isOn {
                    Image(systemName: "lock")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(LK.Palette.accent)
                        .frame(width: 88, height: 88)
                        .background(LK.Canvas.card, in: Circle())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, LK.Spacing.xl)
                        .accessibilityHidden(true)
                }
                Toggle("Lock Lekora", isOn: Binding(get: { lock.isOn }, set: { on in Task { await lock.setOn(on) } }))
                    .font(LK.Typography.body.weight(.semibold))
                    .tint(LK.Palette.accent)
                    .disabled(lock.isAsking)
                    .padding(.vertical, 4)
                    .lkSoftCard(padding: 16)
                LKSectionNote("Opens with this iPhone's \(lock.method == .passcode ? "passcode." : "\(lock.method.name), or its passcode.")")
                if let problem = lock.problem {
                    LKSectionNote(problem)
                }
                if lock.isOn { delays }
            }
            .navigationTitle("App Lock")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Label("Back", systemImage: "chevron.backward") }
                }
            }
        }
        .tint(LK.Palette.accent)
        .onDisappear { lock.forgetProblem() }
    }

    @ViewBuilder
    private var delays: some View {
        Text("LOCK AFTER YOU LEAVE THE APP")
            .font(LK.Typography.footnote.weight(.semibold))
            .foregroundStyle(LK.Palette.quietText)
            .padding(.horizontal, LK.Spacing.xs)
            .padding(.top, LK.Spacing.md)
            .accessibilityAddTraits(.isHeader)
        LKRowsCard {
            ForEach(AppLockDelay.allCases) { delay in
                let chosen = lock.settings.delay == delay
                Button {
                    Task { await lock.setDelay(delay) }
                } label: {
                    HStack {
                        Text(delay.title).font(LK.Typography.body.weight(.medium)).foregroundStyle(.primary)
                        Spacer(minLength: LK.Spacing.md)
                        if chosen {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(LK.Palette.accent)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: 56)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(lock.isAsking)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .sensoryFeedback(.selection, trigger: lock.settings.delay)
    }
}

extension View {
    /// The App Lock page over whatever's there.
    func lkAppLockPage(isPresented: Binding<Bool>) -> some View {
        #if os(iOS)
        fullScreenCover(isPresented: isPresented) { AppLockSettingsView(lock: .shared) }
        #else
        sheet(isPresented: isPresented) { AppLockSettingsView(lock: .shared) }
        #endif
    }
}
