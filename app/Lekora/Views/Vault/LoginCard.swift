import Combine
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// The login card (docs/vault.md, "A card in the chat"): an agent is on a sign-in page with no saved login.

/// What's being typed on a login card. Held only here, never written anywhere: gone once the card is settled,
/// and the password as soon as Lekora leaves the foreground.
@MainActor
final class LoginCardForm: ObservableObject {
    @Published var username = ""
    @Published var password = ""
    @Published var shown = false
    @Published private(set) var failure: String?
    private var watching: Set<AnyCancellable> = []

    init(center: NotificationCenter = .default) {
        #if canImport(UIKit)
        func on(_ name: Notification.Name, _ work: @escaping @MainActor (LoginCardForm) -> Void) {
            center.publisher(for: name).sink { [weak self] _ in
                MainActor.assumeIsolated { if let self { work(self) } }
            }.store(in: &watching)
        }
        on(UIApplication.willResignActiveNotification) { $0.shown = false }  // not in the app-switcher picture
        on(UIApplication.didEnterBackgroundNotification) {
            $0.password = ""
            $0.shown = false
        }
        #endif
    }

    private var name: String { username.trimmingCharacters(in: .whitespacesAndNewlines) }

    var ready: Bool { !name.isEmpty && !password.isEmpty }

    /// Nothing typed is wanted any more.
    func settle() {
        username = ""
        password = ""
        shown = false
        failure = nil
    }

    /// Sends what was typed. It stays in the fields only if it may need sending again.
    func save(with send: (_ username: String, _ password: String) async throws -> String) async {
        guard ready else { return }
        failure = nil
        do {
            if try await send(name, password) == "pending" {
                password = ""  // Hermes has it; the card's next update says how it went
                shown = false
            } else {
                settle()
            }
        } catch {
            failure = Self.problem(error)
        }
    }

    /// What to say on the card, in the host's plain words where it has some. Never what was typed.
    static func problem(_ error: Error) -> String {
        if let host = error as? HostError, !["TIMEOUT", "DISCONNECTED"].contains(host.code) { return host.reason }
        return "Couldn't tell whether it was saved. Check the Vault."
    }
}

struct LKLoginCard: View {
    let card: PromptCard
    let agentName: String
    let actions: LKPromptActions

    @StateObject private var form = LoginCardForm()
    @State private var declining = false
    @State private var trouble: String?
    @FocusState private var typing: Field?
    @Environment(\.dynamicTypeSize) private var typeSize

    private enum Field { case username, password }

    private var owner: String { actions.loginOwner ?? agentName }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let open = card.isOpen(now: context.date)
            let saving = card.isPending && actions.savingLogin
            VStack(alignment: .leading, spacing: LK.Spacing.md) {
                LKCardHead("\(agentName) needs your login", "key.fill", tint: open || saving ? LK.Palette.accent : nil)
                website
                if open || saving {
                    Text("It's saved in \(owner)'s Vault, and Hermes types it into this website. \(owner) can see the user name, never the password.")
                        .font(LK.Typography.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    fields.disabled(saving || declining)
                    buttons(saving: saving)
                    if open, !saving, let expiry = card.expiryDate {
                        Text(LKPromptText.timeLeft(until: expiry, now: context.date))
                            .font(LK.Typography.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                } else {
                    LKPromptOutcome(LKPromptText.outcome(of: card, now: context.date, agentName: owner))
                }
                if let problem = form.failure ?? trouble, card.isPending { LKCardProblem(problem) }
            }
            .onChange(of: open, initial: true) { _, open in
                if !open && !saving { form.settle() }  // answered here or elsewhere, or out of time
            }
        }
    }

    /// The website the password would go into, and a warning when the connection to it isn't private.
    /// Never cut short: its end is the only way to tell the real page from a lookalike.
    private var website: some View {
        let site = card.site ?? card.website ?? ""
        return VStack(alignment: .leading, spacing: LK.Spacing.xxs) {
            Text(VaultText.wrappingAnywhere(site))
                .font(LK.Typography.body.weight(.semibold))
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(site)
            if card.website?.lowercased().hasPrefix("http://") == true {
                Label {
                    Text("Not a secure website (http)")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LK.Palette.warning)
                }
                .font(LK.Typography.footnote.weight(.semibold))
            }
        }
    }

    private var fields: some View {
        VStack(spacing: LK.Spacing.sm) {
            field {
                TextField("Email or user name", text: $form.username)
                    .focused($typing, equals: .username)
                    .keyboardType(.emailAddress)
                    .vaultTyping()
                    .submitLabel(.next)
                    .onSubmit { typing = .password }
                    .accessibilityLabel("User name")
            }
            .onTapGesture { typing = .username }
            field {
                HStack(spacing: LK.Spacing.xs) {
                    Group {
                        if form.shown {
                            TextField("Password", text: $form.password)
                        } else {
                            SecureField("Password", text: $form.password)
                        }
                    }
                    .focused($typing, equals: .password)
                    .vaultTyping()
                    .submitLabel(.done)
                    .accessibilityLabel("Password")
                    Button {
                        let was = typing
                        form.shown.toggle()
                        if was == .password { typing = .password }
                    } label: {
                        Image(systemName: form.shown ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(form.shown ? "Hide what you typed" : "Show what you typed")
                }
            }
            .onTapGesture { typing = .password }
        }
    }

    private func field(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .background(LK.Canvas.page, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
    }

    private func buttons(saving: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: typeSize.isAccessibilitySize ? LK.Spacing.xl : LK.Spacing.md) { choices(saving: saving) }
            VStack(alignment: .leading, spacing: LK.Spacing.lg) { choices(saving: saving) }
        }
        .controlSize(.regular)
    }

    @ViewBuilder
    private func choices(saving: Bool) -> some View {
        Button { notNow() } label: {
            HStack(spacing: LK.Spacing.xs) {
                if declining { ProgressView().controlSize(.small) }
                Text("Not now").lineLimit(1).frame(minWidth: 56)
            }
        }
        .buttonStyle(.bordered)
        .disabled(saving || declining)

        Button { save() } label: {
            HStack(spacing: LK.Spacing.xs) {
                if saving { ProgressView().controlSize(.small) }
                Text(saving ? "Saving…" : "Save").lineLimit(1).frame(minWidth: 56)
            }
        }
        .buttonStyle(.lkProminent)
        .tint(LK.Palette.accent)
        .disabled(saving || declining || !form.ready)
    }

    private func save() {
        guard form.ready else { return }
        typing = nil
        trouble = nil
        Task { await form.save(with: actions.saveLogin) }
    }

    private func notNow() {
        typing = nil
        trouble = nil
        declining = true
        Task {
            do {
                try await actions.approve("not_now", nil)
                form.settle()
            } catch {
                trouble = "Couldn't send your answer: \(error.localizedDescription)"
            }
            declining = false
        }
    }
}
