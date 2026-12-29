import SwiftUI

/// One key (docs/keys.md): Replace, where to get one, what each agent has, and Remove, which asks first: for
/// every agent that has it, unless you untick some.
struct KeyDetailView: View {
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var model: KeysModel
    var said: (String) -> Void = { _ in }

    @State private var item: HermesKey
    @State private var removing = false
    @State private var choosingRemoval = false
    @State private var deleting = false
    @State private var giving = false
    @State private var sharing = false
    @State private var problem: String?
    @State private var toast: LKToast?
    @Environment(\.dismiss) private var dismiss

    init(gateway: GatewayClient, model: KeysModel, key: HermesKey, said: @escaping (String) -> Void = { _ in }) {
        self.gateway = gateway
        self.model = model
        self.said = said
        _item = State(initialValue: key)
    }

    var body: some View {
        LKPage {
            if model.isUnlocked { page }
        }
        .navigationTitle("Key")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(isPresented: Binding(get: { model.isUnlocked && model.draft?.key?.name == item.name }, set: { _ in })) {
            KeyEditorView(gateway: gateway, model: model) { toast = LKToast(text: $0) }
        }
        // Read again: another phone, or the change just made.
        .onChange(of: model.keys) { _, keys in
            guard let keys else { return }
            if let now = keys.first(where: { $0.name == item.name }) {
                item = now
            } else if item.isOwn {
                dismiss()  // no agent has it any more
            } else {
                item.agents = []
            }
        }
        .onChange(of: model.isUnlocked) { _, unlocked in if !unlocked { dismiss() } }
        .lkToast($toast)
    }

    @ViewBuilder
    private var page: some View {
        let targets = model.agents
        let isSet = !KeysList.holders(item, among: targets).isEmpty
        let writable = KeysList.writable(item, among: targets)
        let removable = KeysList.removable(item, among: targets)
        McpTitle(tile: McpTile(name: item.label, symbol: "key.fill", size: 60), title: KeysText.shown(item.label),
                 words: item.label == item.name ? "" : VaultText.wrappingAnywhere(item.name)) {}
        if let problem { LKNotice(.warning, problem) }
        report
        // Chat app tokens are meant to differ: one bot each.
        if item.one_agent != true, KeysList.differs(item, among: targets) { LKNotice(.info, KeysText.differ) }

        LKPillButton(isSet ? "Replace Key" : "Add Key", systemImage: isSet ? "arrow.triangle.2.circlepath" : "plus", filled: true) {
            replace()
        }
        .disabled(writable.isEmpty || deleting || sharing || !gateway.isOnline)
        if item.one_agent == true { LKSectionNote(KeysText.onePerBot) }
        give

        if let link = link {
            LKRowsCard {
                Link(destination: link) {
                    HStack(spacing: LK.Spacing.md) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Where to Get One").foregroundStyle(Color.primary)
                            Text(link.host() ?? link.absoluteString).font(LK.Typography.caption).foregroundStyle(Color.secondary)
                        }
                        .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.forward").font(.caption.weight(.semibold)).foregroundStyle(Color.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, 8)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
            }
        }

        LKSectionTitle(targets.count == 1 ? "Agent" : "Agents")
        LKRowsCard {
            ForEach(targets, id: \.self) { id in
                let entry = KeysList.entry(item, id)
                LKAgentAccessRow(gateway: gateway, id: id, words: KeysText.state(entry), faded: entry?.isSet != true) {}
                    .accessibilityElement(children: .combine)
            }
        }
        notes(targets)

        if !removable.isEmpty {
            LKPillButton(deleting ? "Removing…" : "Remove", systemImage: "trash", tint: LK.Palette.danger) {
                // With more than one that has it, which of them, all ticked.
                if removable.count > 1 { choosingRemoval = true } else { removing = true }
            }
                .disabled(deleting || sharing || !gateway.isOnline)
                .padding(.top, LK.Spacing.md)
                // An alert: a question opening from the button is too small to read at very large text.
                .alert(KeysText.removeTitle(KeysText.shown(item.label),
                                            from: item.one_agent == true ? removable.map(gateway.agentName) : []),
                       isPresented: $removing) {
                    Button("Remove", role: .destructive) { remove(removable) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(removingWords(targets, removable, from: removable))
                }
                .sheet(isPresented: Binding(get: { model.isUnlocked && choosingRemoval }, set: { choosingRemoval = $0 })) {
                    KeyRemoveSheet(gateway: gateway, label: KeysText.shown(item.label), removable: removable,
                                   words: { removingWords(targets, removable, from: $0) }, remove: remove)
                }
        }
    }

    /// Some agents have it and others don't: one tap gives it to the rest, after asking.
    @ViewBuilder
    private var give: some View {
        let missing = KeysList.shareable(item, among: model.agents.filter { !model.unreadable.contains($0) })
        if !missing.isEmpty {
            LKPillButton(sharing ? "Giving…" : KeysText.giveToAll, systemImage: "person.2.fill") { giving = true }
                .disabled(sharing || deleting || !gateway.isOnline)
                .alert(KeysText.giveTitle(KeysText.shown(item.label), to: missing.map(gateway.agentName)),
                       isPresented: $giving) {
                    Button("Give") { share(with: missing) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(KeysText.giving(missing.map(gateway.agentName)))
                }
        }
    }

    private var link: URL? {
        guard let url = item.url.flatMap(URL.init(string:)), url.scheme == "https" || url.scheme == "http" else { return nil }
        return url
    }

    /// What's still true after the last change.
    @ViewBuilder
    private var report: some View {
        if let report = model.reports[item.name] {
            if !report.restart.isEmpty {
                LKNotice(.warning, KeysText.restart([report.label], report.restart.map(gateway.agentName)))
            }
            ForEach(report.failed, id: \.profile_id) { failure in
                LKNotice(.warning, KeysText.failed(report.label, gateway.agentName(failure.profile_id), failure.reason))
            }
            ForEach(report.notes, id: \.self) { LKNotice(.info, $0) }
        }
    }

    /// Why something can't be done here.
    @ViewBuilder
    private func notes(_ targets: [String]) -> some View {
        let entries = targets.compactMap { KeysList.entry(item, $0) }
        if entries.contains(where: { $0.isSet && $0.from == "outside" }) { LKSectionNote(KeysText.outsideNote) }
        if entries.contains(where: KeysList.isLocked) { LKSectionNote(KeysText.lockedNote) }
        if entries.contains(where: { $0.signed_in == true }) { LKSectionNote(KeysText.signedInNote) }
    }

    /// `agents`: those it's being removed from, of the `removable` ones.
    private func removingWords(_ targets: [String], _ removable: [String], from agents: [String]) -> String {
        let stays = KeysList.holders(item, among: targets).filter { !removable.contains($0) }
        return KeysText.removing(
            signedIn: agents.filter { KeysList.entry(item, $0)?.signed_in == true }.map(gateway.agentName),
            stays: stays.map(gateway.agentName),
            everyone: item.one_agent != true && stays.isEmpty && agents.count == removable.count && targets.count > 1)
    }

    // MARK: - Doing it

    private func replace() {
        problem = nil
        model.draft = KeyDraft(key: item, agents: KeysList.ticked(item, agents: model.agents))
    }

    private func share(with agents: [String]) {
        sharing = true
        problem = nil
        Task {
            defer { sharing = false }
            do {
                let change = try await model.share(item.name, with: agents)
                guard !(change.changed ?? []).isEmpty else { return }  // why is said on the page
                toast = LKToast(text: change.restart?.isEmpty == false ? "Saved. Restart Hermes to finish."
                                : change.failed?.isEmpty == false ? "Saved, but not for every agent." : "Saved")
            } catch is KeysModel.Locked {
            } catch {
                problem = OneAdd.replyLost(error) ? KeysText.lostSharing : KeysText.problem(error)
                await model.load()
            }
        }
    }

    private func remove(_ agents: [String]) {
        deleting = true
        problem = nil
        Task {
            defer { deleting = false }
            do {
                let change = try await model.remove(item.name, from: agents)
                guard !(change.removed ?? []).isEmpty else { return }  // why is said on the page
                let words = change.restart?.isEmpty == false ? "Removed. Restart Hermes to finish." : "Removed"
                // A key of your own with no agent left closes this page: said on the list.
                if change.key.isOwn, !change.key.agents.contains(where: \.isSet) {
                    said(words)
                } else {
                    toast = LKToast(text: words)
                }
            } catch is KeysModel.Locked {
            } catch {
                problem = OneAdd.replyLost(error) ? KeysText.lostRemoving : KeysText.problem(error)
                await model.load()
            }
        }
    }
}

/// Remove, when more than one agent has the key: every one ticked, untick those that keep it. Its Remove is the yes.
private struct KeyRemoveSheet: View {
    @ObservedObject var gateway: GatewayClient
    let label: String
    let removable: [String]
    /// What removing it from these means.
    let words: ([String]) -> String
    let remove: ([String]) -> Void

    @State private var chosen: Set<String>
    @Environment(\.dismiss) private var dismiss

    init(gateway: GatewayClient, label: String, removable: [String], words: @escaping ([String]) -> String,
         remove: @escaping ([String]) -> Void) {
        self.gateway = gateway
        self.label = label
        self.removable = removable
        self.words = words
        self.remove = remove
        _chosen = State(initialValue: Set(removable))
    }

    var body: some View {
        let picked = removable.filter(chosen.contains)
        NavigationStack {
            LKPage {
                Text("Remove \(label)?").font(LK.Typography.headline).accessibilityAddTraits(.isHeader)
                LKAgentPicker(gateway: gateway, chosen: $chosen, among: removable)
                LKSectionNote(picked.isEmpty ? "Choose at least one agent." : words(picked))
            }
            .lkBottomBar {
                LKPillButton("Remove", systemImage: "trash", tint: LK.Palette.danger) {
                    remove(picked)
                    dismiss()
                }
                .disabled(picked.isEmpty || !gateway.isOnline)
            }
            .navigationTitle("Remove Key")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}
