import SwiftUI

/// Add or change a login (docs/vault.md). What's typed is in `model.draft`, so it's still there after the lock.
struct VaultEditorView: View {
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var model: VaultModel
    var said: (String) -> Void = { _ in }

    @State private var saving = false
    @State private var problem: String?
    @State private var shown = false
    @State private var discarding = false
    @FocusState private var typingPassword: Bool
    @FocusState private var typingName: Bool

    /// Kept while the sheet slides away, so its words don't empty.
    @State private var last: VaultDraft?

    private var draft: VaultDraft { model.draft ?? last ?? VaultDraft(agents: []) }
    private var changing: Bool { draft.original != nil }

    private func binding<Value>(_ path: WritableKeyPath<VaultDraft, Value>) -> Binding<Value> {
        Binding(get: { draft[keyPath: path] }, set: { model.draft?[keyPath: path] = $0 })
    }

    var body: some View {
        let existing = VaultList.existing(draft, in: model.items ?? [])
        NavigationStack {
            LKPage {
                if let problem { LKNotice(.warning, problem) }
                LKRowsCard {
                    McpField(title: "Website", words: "A plain address like google.com is enough.", prompt: "example.com",
                             problem: draft.website.count > 3 && draft.origin == nil ? "That isn't a website address yet." : nil,
                             keyboard: .URL, text: binding(\.website))
                    username
                    password
                }
                if let plain = VaultList.otherAlphabet(draft.website) {
                    LKNotice(.warning, "This address uses letters from another alphabet. It's saved as "
                             + VaultText.wrappingAnywhere(plain) + ".")
                }
                if existing != nil {
                    LKNotice(.info, "You already have this login. Saving changes its password for the agents you choose. Others keep theirs.")
                }
                LKSectionNote("Hermes types the password only into this exact website. Your agents never see it.")
                LKSectionTitle("Who Can Use It")
                LKAgentPicker(gateway: gateway, chosen: binding(\.agents))
                if draft.agents.isEmpty { LKSectionNote("Choose at least one agent.") }
            }
            .navigationTitle(changing ? "Edit Login" : "New Login")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if draft.changed { discarding = true } else { close() } }
                        .disabled(saving)
                        .confirmationDialog("Discard what you typed?", isPresented: $discarding, titleVisibility: .visible) {
                            Button("Discard", role: .destructive) { close() }
                            Button("Keep Editing", role: .cancel) {}
                        }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView().accessibilityLabel("Saving")
                    } else {
                        Button("Save") { save() }
                            .disabled(!draft.ready || !gateway.isOnline)
                    }
                }
            }
        }
        // Only Cancel and Save close it: a swipe could lose a password just typed.
        .interactiveDismissDisabled()
        .onChange(of: model.draft, initial: true) { _, now in
            if let now { last = now } else { last?.password = "" }  // gone from the field as it closes
        }
    }

    private var username: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("User Name").font(LK.Typography.subheadline.weight(.semibold))
            TextField("Email or user name", text: binding(\.username))
                .focused($typingName)
                .keyboardType(.emailAddress)
                .vaultTyping()
                .accessibilityLabel("User Name")
                .padding(.horizontal, 12)
                .frame(minHeight: 48)
                .background(LK.Surface.inset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture { typingName = true }
        }
        .padding(.vertical, 12)
    }

    private var password: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Password").font(LK.Typography.subheadline.weight(.semibold))
            if changing {
                Text("Leave it empty to keep the saved one.").font(LK.Typography.footnote).foregroundStyle(.secondary)
            }
            HStack(spacing: LK.Spacing.sm) {
                Group {
                    if shown {
                        TextField(changing ? "Unchanged" : "Password", text: binding(\.password))
                    } else {
                        SecureField(changing ? "Unchanged" : "Password", text: binding(\.password))
                    }
                }
                .focused($typingPassword)
                .vaultTyping()
                .accessibilityLabel("Password")
                Button {
                    let typing = typingPassword
                    shown.toggle()
                    if typing { typingPassword = true }
                } label: {
                    Image(systemName: shown ? "eye.slash" : "eye")
                        .foregroundStyle(.secondary)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(shown ? "Hide what you typed" : "Show what you typed")
            }
            .padding(.leading, 12)
            .frame(minHeight: 48)
            .background(LK.Surface.inset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .padding(.vertical, 12)
    }

    private func close() {
        model.draft = nil
    }

    private func save() {
        guard let request = draft.request(instanceAgents: gateway.profiles.map(\.profile_id)) else { return }
        let original = draft.original
        saving = true
        problem = nil
        LKKeyboard.dismiss()
        Task {
            defer { saving = false }
            do {
                try await model.save(request, replacing: original)
                close()
                said(original == nil ? "Login saved" : "Changes saved")
            } catch is VaultModel.Locked {
            } catch {
                problem = OneAdd.replyLost(error) ? VaultText.lostSaving
                    : VaultText.isGone(error) ? VaultText.goneSaving : VaultText.problem(error)
                await model.load()
                // Its copies changed meanwhile (or it was saved after all): the next Save is for what's there now.
                if let original,
                   let now = model.current(of: original)
                    ?? model.items?.first(where: {
                        $0.isLogin && $0.website.flatMap(VaultList.origin) == VaultList.origin(request.website)
                            && $0.username == request.username
                    }) {
                    model.draft?.original = now
                }
            }
        }
    }
}
