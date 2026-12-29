import SwiftUI

// An agent's private calling line: the user types their own key and ids (docs/private-calls.md). What's typed lives
// in this sheet and goes with it. A saved key is never shown again.

struct PrivateCallSetupSheet: View {
    let model: PrivateCallModel
    let profileId: String
    let agentName: String

    @Environment(\.dismiss) private var dismiss
    @State private var line: PrivateCallLine?
    @State private var key = ""
    @State private var voiceAgentId = ""
    @State private var numberId = ""
    @State private var ownAccount = false
    @State private var busy = false
    @State private var problem: String?
    @State private var confirmingRemove = false
    @FocusState private var typing: Bool

    static let intro = "Calls go out from your own phone number, and each one waits for you to allow it."
    static let needs = "You need your own Fish Audio account with a phone number that can call out and a voice agent "
        + "used for nothing else. Calls cost money on that account."
    static let agentNeeds = "In that voice agent: put {{call_brief}} in its instructions, turn audio recording off, "
        + "turn on Hang up call and add no other tools or webhooks, keep its data for at least 1 hour, and publish it."
    static let unseenQuestion = "My agents can’t see calls on this account"
    static let unseen = "Turn on only if no key your agents hold can see this account’s calls. A restricted key is "
        + "enough, so you don’t need a second account. Otherwise they could find your private calls there."
    static let training = "The calling service may use what is said on calls to train its models."

    private var canSave: Bool {
        !busy && line != nil && !voiceAgentId.trimmed.isEmpty && !numberId.trimmed.isEmpty
            && (line?.has_key == true || !key.trimmed.isEmpty)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: LK.Spacing.lg) {
                    Text(Self.intro).font(LK.Typography.callout)
                    Text(Self.needs).font(LK.Typography.footnote).foregroundStyle(.secondary)
                    Text(Self.training).font(LK.Typography.footnote).foregroundStyle(.secondary)
                    if line == nil, problem == nil {
                        LKLoading()
                    } else if line != nil {
                        fields
                    }
                }
                .padding(LK.Spacing.lg)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(LK.Canvas.page.ignoresSafeArea())
            .lkBottomBar {
                if let problem {
                    LKNotice(.warning, problem)
                } else if let line, line.configured {
                    LKNotice(line.available ? .info : .warning, line.available ? "Ready to call." : line.reason)
                }
                if line == nil {
                    if problem != nil { LKPrimaryButton("Try Again") { Task { await load() } } }
                } else {
                    LKPrimaryButton(busy ? "Checking…" : "Save") { save() }
                        .disabled(!canSave)
                }
            }
            .navigationTitle("Private Calls")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .task { await load() }
            .confirmationDialog("Remove this calling line?", isPresented: $confirmingRemove, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { remove() }
            } message: {
                Text("The key is erased from your Hermes instance. \(agentName) can’t make private calls until you add one again.")
            }
        }
    }

    @ViewBuilder
    private var fields: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            field("API key") {
                SecureField(line?.has_key == true ? "Saved. Leave empty to keep it" : "Paste your key", text: $key)
                    .privacySensitive()
            }
            field("Voice agent ID") { TextField("From your calling account", text: $voiceAgentId) }
            field("Phone number ID") { TextField("From your calling account", text: $numberId) }
            Text(Self.agentNeeds).font(LK.Typography.footnote).foregroundStyle(.secondary)
        }
        .lkSoftCard()
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Toggle(Self.unseenQuestion, isOn: $ownAccount)
                .font(LK.Typography.body)
            Text(Self.unseen).font(LK.Typography.footnote).foregroundStyle(.secondary)
        }
        .lkSoftCard()
        if line?.configured == true {
            Button("Remove Calling Line…", role: .destructive) { confirmingRemove = true }
                .font(LK.Typography.subheadline.weight(.semibold))
                .foregroundStyle(LK.Palette.danger)
                .frame(maxWidth: .infinity, minHeight: 44)
                .disabled(busy)
        }
    }

    private func field<Field: View>(_ title: String, @ViewBuilder _ input: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(LK.Typography.subheadline.weight(.semibold))
            input()
                .focused($typing)
                #if os(iOS)
                .keyboardType(.asciiCapable)
                .vaultTyping()  // nothing capitalised, corrected or learned
                #endif
                .padding(.horizontal, 12)
                .frame(minHeight: 48)
                .background(LK.Surface.inset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityLabel(title)
        }
    }

    private func show(_ new: PrivateCallLine) {
        line = new
        voiceAgentId = new.agent_id
        numberId = new.phone_number_id
        ownAccount = new.own_account
        key = ""
    }

    private func load() async {
        problem = nil
        do { show(try await model.line(for: profileId)) }
        catch { problem = PrivateCallModel.words(error) }
    }

    private func save() {
        typing = false  // the answer shows where the keyboard was
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                show(try await model.save(for: profileId, key: key.trimmed, agentId: voiceAgentId.trimmed,
                                          numberId: numberId.trimmed, ownAccount: ownAccount))
            } catch {
                problem = PrivateCallModel.words(error)
            }
        }
    }

    private func remove() {
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                try await model.removeLine(for: profileId)
                show(try await model.line(for: profileId))
            } catch {
                problem = PrivateCallModel.words(error)
            }
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
