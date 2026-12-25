import SwiftUI

/// Which agents this phone shows, plus adding and deleting agents (docs/agent-lifecycle.md). The last setup
/// step after pairing (skipped when the instance has only one agent), and Manage Agents later.
public struct ChooseProfilesView: View {
    public enum Mode {
        /// End of setup: no way back, Continue goes to the chat.
        case setup
        /// Manage Agents, shown as a sheet: every switch counts straight away.
        case edit
    }

    @ObservedObject public var gateway: GatewayClient
    public let mode: Mode
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var addingAgent = false
    /// The agent whose delete question is up.
    @State private var pendingDelete: String?
    @State private var deleting: ProfileData?
    @State private var failure: AgentChoice.Failure?
    @State private var explainingDefault: ProfileData?
    @State private var toast: LKToast?
    @State private var switched = 0
    /// Continue is saving your name, or why it couldn't.
    @State private var savingName = false
    @State private var nameProblem: String?

    public init(gateway: GatewayClient, mode: Mode) {
        self.gateway = gateway
        self.mode = mode
    }

    /// Setup's choice and name until Continue, kept by the gateway so a dropped connection doesn't lose them.
    /// Starts with everything on. (Manage Agents shows what the phone has now.)
    private var draft: GatewayClient.SetupDraft {
        if let kept = gateway.setupDraft { return kept }
        let current = gateway.enabledProfiles.map(\.profile_id)
        return .init(name: gateway.userName ?? "", selected: Set(current.isEmpty ? gateway.profiles.map(\.profile_id) : current))
    }

    private func changeDraft(_ change: (inout GatewayClient.SetupDraft) -> Void) {
        guard mode == .setup else { return }
        var now = draft
        change(&now)
        gateway.setupDraft = now
    }

    private var instanceName: String { gateway.savedHost?.instanceName ?? "Hermes" }

    private var isConnected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }

    /// The agents that are on; only ones that still exist count.
    private var chosen: Set<String> {
        mode == .setup ? draft.selected.intersection(gateway.profiles.map(\.profile_id)) : Set(gateway.enabledProfiles.map(\.profile_id))
    }

    public var body: some View {
        NavigationStack {
            Group {
                switch mode {
                case .setup: setupPage
                case .edit: managePage
                }
            }
            .lkToast($toast, above: 84)
            .sensoryFeedback(.selection, trigger: switched)
            .sheet(isPresented: $addingAgent) {
                AddAgentView(gateway: gateway, instanceName: instanceName) { created in
                    changeDraft { $0.selected.insert(created.profile_id) }
                    toast = LKToast(text: "\(created.name) is ready")
                }
            }
            .alert(failure?.title ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(failure?.words ?? "")
            }
            .alert("Couldn't Save Your Name", isPresented: Binding(get: { nameProblem != nil }, set: { if !$0 { nameProblem = nil } })) {
                Button("Try Again") { finishSetup() }
                Button("Continue Without It", role: .cancel) { gateway.chooseProfiles(Array(chosen)) }
            } message: {
                Text("\(nameProblem ?? "") You can also set it later with Your Name in the side menu.")
            }
            .alert("\(explainingDefault?.name ?? "It") Can't Be Deleted",
                   isPresented: Binding(get: { explainingDefault != nil }, set: { if !$0 { explainingDefault = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(AgentChoice.whyDefaultStays)
            }
            .overlay {
                if let deleting { LKBlockingProgress(gateway.checkingAgents ? AgentChoice.checking : "Backing up and deleting \(deleting.name)…") }
            }
            .interactiveDismissDisabled(deleting != nil)
        }
        .tint(LK.Palette.accent)
        .onAppear { if gateway.setupDraft == nil { changeDraft { _ in } } }
        // The connection blinked during setup: straight back, with everything as it was.
        .task(id: gateway.state == .disconnected) {
            // In its own Task: connecting changes the state, which would cancel this one and the attempt with it.
            if mode == .setup, gateway.state == .disconnected { Task { await gateway.resumeSavedSession() } }
        }
    }

    // MARK: - The two pages

    private var setupPage: some View {
        LKPage {
            hero
            if !isConnected {
                LKNotice(.info, "Not connected to \(instanceName). Lekora is trying again; what you choose here is kept.")
            }
            // Asked once here; an instance that already knows you fills it in.
            if gateway.userName != nil { nameCard }
            agentsHeading
            agentCards
            LKSecondaryButton("Add an Agent", systemImage: "plus") { addingAgent = true }
                .disabled(!isConnected)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .padding(.top, LK.Spacing.xs)
            deleteNote
            LKSectionNote("You can change all this later with Manage Agents in the side menu.")
        }
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: gateway.profiles.map(\.profile_id))
        .lkBottomBar {
            LKPrimaryButton(savingName ? "Saving…" : chosen.isEmpty ? "Turn On at Least One" : "Continue") { finishSetup() }
                .disabled(chosen.isEmpty || savingName || deleting != nil)
        }
    }

    private var managePage: some View {
        LKPage {
            if !isConnected {
                LKNotice(.info, "Not connected to \(instanceName). You can still choose who shows here. Adding and deleting wait until Lekora can reach it.")
            }
            agentsHeading
            agentCards
            deleteNote
        }
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: gateway.profiles.map(\.profile_id))
        .navigationTitle("Manage Agents")
        .navigationSubtitle(gateway.savedHost?.instanceName ?? "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }.disabled(deleting != nil)
            }
        }
        .lkBottomBar {
            LKPrimaryButton("Add an Agent", systemImage: "plus") { addingAgent = true }
                .disabled(!isConnected || deleting != nil)
        }
    }

    private var hero: some View {
        VStack(spacing: LK.Spacing.sm) {
            LKGroupAvatar(members: gateway.profiles.map(\.profile_id), palettes: gateway.avatarPalettes, size: 96)
            Text("Choose Your Agents")
                .font(LK.Typography.largeTitle)
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)  // words stay whole
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text("Pick which agents on \(instanceName) you want to chat with on this iPhone. You can change it any time.")
                .font(LK.Typography.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, LK.Spacing.lg)
        .padding(.bottom, LK.Spacing.sm)
    }

    private var nameCard: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Text("What should your agents call you?").font(LK.Typography.headline)
            TextField("Your name", text: Binding(get: { draft.name }, set: { name in changeDraft { $0.name = name } }))
                .font(LK.Typography.title)
                #if os(iOS)
                .textContentType(.givenName)
                #endif
                .submitLabel(.done)
                .frame(minHeight: 44)
                .padding(.horizontal, 12)
                .background(LK.Canvas.page, in: RoundedRectangle(cornerRadius: LK.Radius.small, style: .continuous))
                .accessibilityLabel("Your name")
            Text("Optional. Your agents see this name instead of “Lekora”. You can change it later with Your Name in the side menu.")
                .font(LK.Typography.footnote).foregroundStyle(.secondary)
        }
        .lkSoftCard(padding: 16)
    }

    // MARK: - The agents

    private var agentsHeading: some View {
        LKHeadRow {
            LKSectionTitle(AgentChoice.heading(on: chosen.count, of: gateway.profiles.count))
        } button: {
            if gateway.profiles.count > 2, chosen.count < gateway.profiles.count {
                LKPillButton("Show All") { apply(Set(gateway.profiles.map(\.profile_id))) }
                    .fixedSize()
                    .padding(.top, LK.Spacing.md)
            }
        }
    }

    private var agentCards: some View {
        ForEach(gateway.profiles) { profile in
            let id = profile.profile_id
            AgentSwitchCard(profile: profile, palette: gateway.avatarPalettes[id],
                            isOn: Binding(get: { chosen.contains(id) }, set: { turn(id, $0) })) {
                if !AgentChoice.canDelete(id) {
                    explainingDefault = profile
                } else if isConnected {
                    pendingDelete = id
                } else {
                    toast = LKToast(text: "Not connected to \(instanceName). Deleting waits until Lekora can reach it.")
                }
            }
            .disabled(deleting != nil)
            // On the card itself, so the question points at the agent it's about.
            .confirmationDialog("Delete \(profile.name)?",
                                isPresented: Binding(get: { pendingDelete == id }, set: { if !$0, pendingDelete == id { pendingDelete = nil } }),
                                titleVisibility: .visible) {
                Button("Delete \(profile.name)", role: .destructive) { delete(profile) }
            } message: {
                Text(AgentChoice.deleteWarning(profile.name, on: instanceName))
            }
        }
    }

    private var deleteNote: some View {
        LKSectionNote(AgentChoice.note(count: gateway.profiles.count))
    }

    // MARK: - Changing things

    private func turn(_ id: String, _ on: Bool) {
        var now = chosen
        if on { now.insert(id) } else { now.remove(id) }
        apply(now)
    }

    /// Setup waits for Continue; Manage Agents counts straight away, and one agent always stays.
    private func apply(_ now: Set<String>) {
        guard mode == .edit else { changeDraft { $0.selected = now }; switched += 1; return }
        guard !now.isEmpty else {
            toast = LKToast(text: "At least one agent stays on this iPhone")
            return
        }
        gateway.chooseProfiles(Array(now))
        switched += 1
    }

    /// Continue: your name first (if it changed), then on to the chats. Stays here if the name wasn't saved.
    private func finishSetup() {
        LKKeyboard.dismiss()
        let name = draft.name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let current = gateway.userName, name != current else { return gateway.chooseProfiles(Array(chosen)) }
        savingName = true
        Task {
            defer { savingName = false }
            do {
                try await gateway.setUserName(name)
                gateway.chooseProfiles(Array(chosen))
            } catch {
                nameProblem = error.localizedDescription
            }
        }
    }

    private func delete(_ profile: ProfileData) {
        deleting = profile
        Task {
            defer { deleting = nil }
            do {
                let deleted = try await gateway.deleteProfile(profile.profile_id, quietly: true)
                var turnedOn = deleted.turnedOn
                if mode == .setup, chosen.isEmpty, let next = GatewayClient.standIn(among: gateway.profiles.map(\.profile_id)) {
                    changeDraft { $0.selected = [next] }
                    turnedOn = gateway.profiles.first { $0.profile_id == next }
                }
                toast = LKToast(text: AgentChoice.deleted(profile.name, on: instanceName, turnedOn: turnedOn?.name))
            } catch {
                failure = AgentChoice.Failure("Couldn't Delete the Agent", error)
            }
        }
    }
}

/// One agent: its face, its name, what it's for, a switch for this iPhone, and "…" (or press and hold) for Delete.
private struct AgentSwitchCard: View {
    let profile: ProfileData
    let palette: Int?
    @Binding var isOn: Bool
    let delete: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                    HStack(spacing: LK.Spacing.sm) {
                        face
                        Spacer(minLength: 0)
                        controls
                    }
                    words
                }
            } else {
                HStack(spacing: LK.Spacing.md) {
                    face
                    words.frame(maxWidth: .infinity, alignment: .leading)
                    controls
                }
            }
        }
        .lkSoftCard(padding: 14)
        // The whole card is the switch, so it's easy to hit.
        .onTapGesture { isOn.toggle() }
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
        .contextMenu { actions }
    }

    private var face: some View {
        LKAgentAvatar(id: profile.profile_id, palette: palette, size: 48).opacity(isOn ? 1 : 0.4)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(profile.name).font(LK.Typography.headline).foregroundStyle(isOn ? .primary : .secondary)
            if let description = profile.description, !description.isEmpty {
                Text(description).font(LK.Typography.footnote).foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
            }
        }
        .accessibilityHidden(true)  // the switch says it
    }

    private var controls: some View {
        HStack(spacing: 0) {
            Toggle(isOn: $isOn) { EmptyView() }
                .labelsHidden()
                .tint(LK.Palette.accent)
                .accessibilityLabel([profile.name, profile.description ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
                .accessibilityHint("Shows it on this iPhone")
            Menu { actions } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .tint(.primary)
            .accessibilityLabel("More for \(profile.name)")
            .padding(.trailing, -10)
        }
    }

    @ViewBuilder
    private var actions: some View {
        Button(isOn ? "Hide on This iPhone" : "Show on This iPhone", systemImage: isOn ? "eye.slash" : "eye") { isOn.toggle() }
        Button("Delete Agent…", systemImage: "trash", role: .destructive, action: delete)
    }
}

/// Manage Agents in words, and what may go.
enum AgentChoice {
    /// Hermes refuses to delete its default agent. Otherwise all agents are equal.
    static func canDelete(_ id: String) -> Bool { id != "default" }

    static let whyDefaultStays = "Hermes always keeps its default agent: new agents start as a copy of it. You can turn it off here, so it doesn't show on this iPhone."

    static func deleteWarning(_ name: String, on instance: String) -> String {
        "This deletes the \(name) agent on \(instance), including its settings, memory and chats. A backup is saved on the Hermes instance first."
    }

    /// While the agent list settles what became of a create or delete whose answer was lost.
    static let checking = "Lost the connection; checking…"

    /// What went wrong, in an alert (at large text a note on the page would be off screen).
    struct Failure: Equatable {
        let title: String
        let words: String

        init(_ title: String, _ error: Error) {
            self.title = (error as? HostError)?.code == GatewayClient.agentUnsure ? "Can't Tell Yet" : title
            words = error.localizedDescription
        }
    }

    /// Nothing is ever deleted without its backup, so there is one.
    static func deleted(_ name: String, on instance: String, turnedOn: String?) -> String {
        "\(name) is deleted. A backup is on \(instance)." + (turnedOn.map { " " + GatewayClient.standInWords($0) } ?? "")
    }

    static func heading(on: Int, of all: Int) -> String {
        all > 1 && on == all ? "All \(all) on This iPhone" : all > 1 ? "\(on) of \(all) on This iPhone" : "On This iPhone"
    }

    static func note(count: Int) -> String {
        count > 1 ? "To delete an agent, tap … or press and hold it. The default agent can't be deleted: Hermes needs it."
            : "The default agent can't be deleted: Hermes needs it."
    }

    /// Add an Agent's button: what it does, or what's still missing.
    static func addButton(name: String, taken: [String]) -> (title: String, ready: Bool) {
        let id = ProfileNaming.id(for: name)
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return ("Give It a Name", false) }
        if id.isEmpty { return ("Use A–Z or Numbers", false) }
        if taken.contains(id) { return ("That Name Is Taken", false) }
        return ("Create Agent", true)
    }
}

/// "Add an Agent": name (required) and what it's for (optional). The instance copies the default agent's
/// settings, so the new agent works straight away.
struct AddAgentView: View {
    @ObservedObject var gateway: GatewayClient
    let instanceName: String
    let onCreated: (ProfileData) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var name = ""
    @State private var purpose = ""
    @State private var creating = false
    @State private var failure: AgentChoice.Failure?

    private var profileId: String { ProfileNaming.id(for: name) }
    private var ids: [String] { gateway.profiles.map(\.profile_id) }
    private var isConnected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }

    var body: some View {
        let button = AgentChoice.addButton(name: name, taken: ids)
        NavigationStack {
            LKPage(spacing: LK.Spacing.lg) {
                VStack(spacing: LK.Spacing.md) {
                    face
                    TextField("Name", text: $name)
                        .font(LK.Typography.title)
                        .multilineTextAlignment(.center)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.words)
                        #endif
                        .submitLabel(.done)
                        .frame(minHeight: 48)
                        .padding(.horizontal, 12)
                        .background(LK.Canvas.page, in: RoundedRectangle(cornerRadius: LK.Radius.small, style: .continuous))
                        .accessibilityLabel("Agent's name")
                    Text(profileId.isEmpty ? "For example: Research Assistant"
                         : ids.contains(profileId) ? "\(instanceName) already has an agent called “\(profileId)”"
                         : "Saved on \(instanceName) as “\(profileId)”")
                        .font(LK.Typography.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .lkSoftCard(padding: 16)

                VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                    Text("What's It For?").font(LK.Typography.headline)
                    TextField(typeSize.isAccessibilitySize ? "Optional" : "Finds and sums up sources (optional)", text: $purpose, axis: .vertical)
                        .lineLimit(2...5)
                        .accessibilityLabel("What it's for, optional")
                }
                .lkSoftCard(padding: 16)

                if !isConnected {
                    LKNotice(.info, "Not connected to \(instanceName). You can add an agent once Lekora can reach it.")
                }
                LKSectionNote("It starts with the same model, keys, personality and skills as your default agent, so it works straight away. You can change them later.")
            }
            .navigationTitle("Add an Agent")
            .navigationSubtitle(instanceName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .lkBottomBar {
                LKPrimaryButton(button.title) { create() }
                    .disabled(!button.ready || creating || !isConnected)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(creating)
                }
            }
            .overlay {
                if creating {
                    LKBlockingProgress(gateway.checkingAgents ? AgentChoice.checking : "Creating \(name.trimmingCharacters(in: .whitespaces))…")
                }
            }
            .alert(failure?.title ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(failure?.words ?? "")
            }
            .interactiveDismissDisabled(creating)
        }
        .tint(LK.Palette.accent)
    }

    /// The face it will have, once it has a name of its own.
    @ViewBuilder
    private var face: some View {
        if profileId.isEmpty || ids.contains(profileId) {
            Image(systemName: "plus").font(.largeTitle.weight(.semibold)).foregroundStyle(LK.Palette.accent)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
                .frame(width: 88, height: 88)
                .background(LK.Palette.accent.opacity(0.14), in: Circle())
                .accessibilityHidden(true)
        } else {
            LKAgentAvatar(id: profileId, palette: LKAgentLook.assignPalettes(ids + [profileId], avoiding: gateway.palettesTakenElsewhere())[profileId],
                          size: 88)
        }
    }

    private func create() {
        LKKeyboard.dismiss()
        creating = true
        failure = nil
        Task {
            defer { creating = false }
            do {
                let created = try await gateway.createProfile(name: name, description: purpose)
                onCreated(created)
                dismiss()
            } catch {
                failure = AgentChoice.Failure("Couldn't Create the Agent", error)
            }
        }
    }
}
