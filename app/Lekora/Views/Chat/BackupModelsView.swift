import SwiftUI

// Backup models (docs/backup-models.md): the models an agent tries, in order, when its main model fails.
// A row in Chat Settings, and the list it opens. Nothing changes in Hermes until ✓.

/// What's said about backups (no views here, so it can be tested).
enum BackupModelsWords {
    /// "anthropic/claude-sonnet-5.5" -> "claude-sonnet-5.5", as the Model row says it.
    static func name(_ model: String) -> String { LKCallModelSheet.short(model) }

    static func provider(_ slug: String) -> String {
        LKAnalyticsText.provider(slug.hasPrefix("custom:") ? String(slug.dropFirst("custom:".count)) : slug)
    }

    static func count(_ count: Int?) -> String {
        switch count {
        case nil: return "Unknown"
        case 0: return "None"
        case 1: return "1 model"
        case let count?: return "\(count) models"
        }
    }

    /// Under the row's name.
    static func line(_ backups: [BackupModelsData.Backup]?) -> String? {
        guard let backups else { return nil }
        guard !backups.isEmpty else { return "If the model fails, the reply does too" }
        return "If the model fails: " + backups.map { name($0.model) }.joined(separator: ", then ")
    }

    /// A plugin from before backup models answers as for any message it doesn't know.
    static func pluginLacksThem(_ error: Error) -> Bool { (error as? HostError)?.code == "INVALID_MESSAGE" }
}

/// The list as it's being edited.
struct BackupDraft: Equatable {
    struct Row: Identifiable, Equatable {
        let id = UUID()
        /// Saved already: kept with whatever else its entry holds.
        let ref: String?
        let provider: String
        let model: String

        var entry: BackupEntry { ref.map { BackupEntry(ref: $0) } ?? BackupEntry(provider: provider, model: model) }
    }

    /// The most Hermes takes (protocol.md §32).
    static let most = 10

    private(set) var saved: BackupModelsData
    private(set) var rows: [Row]
    /// "Same for all agents".
    var all: Bool

    init(_ saved: BackupModelsData) {
        self.saved = saved
        rows = saved.backups.map { Row(ref: $0.ref, provider: $0.provider, model: $0.model) }
        // Off for an empty list, even when every agent's is empty: a first backup isn't copied to all unasked.
        all = saved.same_for_all && !saved.backups.isEmpty
    }

    var offersAll: Bool { saved.agents > 1 }
    var sendsAll: Bool { offersAll && all }
    var entries: [BackupEntry] { rows.map(\.entry) }
    var canAdd: Bool { rows.count < Self.most }

    /// There's something to write: the list, or copying it to agents that don't have it.
    var changed: Bool {
        entries != saved.backups.map { BackupEntry(ref: $0.ref) } || (sendsAll && !saved.same_for_all)
    }

    /// Why a model can't be added; nil: it can.
    func taken(_ model: String, _ provider: String) -> String? {
        if saved.main?.model == model, saved.main?.provider == provider { return "Main" }
        return rows.contains { $0.model == model && $0.provider == provider } ? "Added" : nil
    }

    mutating func add(_ model: String, _ provider: String) {
        guard canAdd, taken(model, provider) == nil else { return }
        rows.append(Row(ref: nil, provider: provider, model: model))
    }

    mutating func remove(_ id: Row.ID) { rows.removeAll { $0.id == id } }

    mutating func move(from: IndexSet, to: Int) { rows.move(fromOffsets: from, toOffset: to) }

    /// One place up (-1) or down (1), for VoiceOver.
    mutating func move(_ id: Row.ID, by step: Int) {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows.indices.contains(index + step) else { return }
        rows.swapAt(index, index + step)
    }

    /// What Hermes answered to a save. Where this agent's list was written, that's what's here now (its new
    /// refs); where it wasn't, what was chosen stays, to try again. The switch stays as it was set.
    mutating func wrote(_ reply: BackupModelsData, for profileId: String) {
        let wanted = self
        self = BackupDraft(reply)
        all = wanted.all
        if reply.failed?.contains(profileId) == true { rows = wanted.rows }
    }
}

// MARK: - The row in Chat Settings

/// "Backups — 2 models ›", and under it which.
struct BackupsRow: View {
    let backups: BackupModelsData?
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let top = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: LK.Spacing.sm))
        Button(action: open) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
                    top {
                        Text("Backups").frame(maxWidth: .infinity, alignment: .leading)
                        Text(BackupModelsWords.count(backups?.backups.count)).foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                if let line = BackupModelsWords.line(backups?.backups) {
                    Text(line).font(LK.Typography.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // words stay whole
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - The list

struct BackupModelsView: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    let agentName: String
    /// What Chat Settings knows already.
    var known: BackupModelsData?
    let changed: (BackupModelsData) -> Void
    @Environment(\.dismiss) private var dismiss
    /// nil: not said yet.
    @State private var draft: BackupDraft?
    @State private var loadProblem: String?
    @State private var saving = false
    @State private var adding = false
    @State private var problem: (title: String, words: String)?

    private var isConnected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }

    var body: some View {
        content
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Backup Models")
            .navigationSubtitle(agentName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView().accessibilityLabel("Saving")
                    } else {
                        Button("Save", systemImage: "checkmark") { save() }
                            .disabled(draft == nil || !isConnected)
                    }
                }
            }
            .task(id: isConnected) { await load() }
            .sheet(isPresented: $adding) {
                if let draft {
                    ModelButtonSheet(gateway: gateway, profileId: profileId, agentName: agentName,
                                     pickOnly: LKModelPickOnly(title: "Add Backup", taken: draft.taken) { model, provider in
                                         self.draft?.add(model, provider)
                                     })
                }
            }
            .alert(problem?.title ?? "", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(problem?.words ?? "")
            }
    }

    @ViewBuilder
    private var content: some View {
        if let draft {
            list(draft)
        } else {
            LKPage {
                if !isConnected {
                    LKEmpty.notConnected("Backup models are kept", gateway.savedHost?.instanceName)
                } else if let loadProblem {
                    LKEmpty.failed("Couldn't Load the Backups", loadProblem) { Task { await load() } }
                } else {
                    LKLoading()
                }
            }
        }
    }

    // A List, for drag to reorder and swipe to remove.
    private func list(_ draft: BackupDraft) -> some View {
        List {
            LKSectionNote(draft.rows.isEmpty ? "With no backups, the reply fails if the main model does."
                          : "When the main model fails, the agent tries these in order.")
                .backupRow()
            mainCard(draft.saved.main)
                .backupRow()
            ForEach(draft.rows) { row in
                card(row, number: (draft.rows.firstIndex { $0.id == row.id } ?? 0) + 1)
                    .backupRow()
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button("Remove", systemImage: "trash", role: .destructive) { self.draft?.remove(row.id) }
                            .tint(LK.Palette.danger)
                    }
            }
            .onMove { self.draft?.move(from: $0, to: $1) }
            addButton(draft)
                .backupRow()
            if !draft.rows.isEmpty {
                LKSectionNote(draft.canAdd ? "Hold and drag to reorder. Swipe to remove."
                              : "That's the most there can be. Swipe one away to add another.")
                    .backupRow()
            }
            if draft.offersAll { everyAgent(draft) }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 1)
        .contentMargins(.bottom, LK.Spacing.xl, for: .scrollContent)
        .disabled(saving)
    }

    private func mainCard(_ main: BackupModelsData.Main?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("MAIN").font(LK.Typography.caption).foregroundStyle(.secondary)
            Text(main.map { BackupModelsWords.name($0.model) } ?? "Not set").font(LK.Typography.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .overlay {
            RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Main model, \(main.map { BackupModelsWords.name($0.model) } ?? "not set")")
    }

    private func card(_ row: BackupDraft.Row, number: Int) -> some View {
        HStack(spacing: LK.Spacing.md) {
            Text("\(number)").font(LK.Typography.subheadline.weight(.bold)).monospacedDigit()
                .foregroundStyle(LK.Palette.accent)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
                .frame(width: 30, height: 30)
                .background(LK.Palette.accent.opacity(0.16), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(BackupModelsWords.name(row.model)).font(LK.Typography.headline)
                Text(BackupModelsWords.provider(row.provider)).font(LK.Typography.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).accessibilityHidden(true)
        }
        .lkSoftCard()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Backup \(number), \(BackupModelsWords.name(row.model)), \(BackupModelsWords.provider(row.provider))")
        .accessibilityAction(named: "Move Up") { draft?.move(row.id, by: -1) }
        .accessibilityAction(named: "Move Down") { draft?.move(row.id, by: 1) }
        .accessibilityAction(named: "Remove") { draft?.remove(row.id) }
    }

    private func addButton(_ draft: BackupDraft) -> some View {
        Button { adding = true } label: {
            Label("Add Backup", systemImage: "plus")
                .font(LK.Typography.headline)
                .foregroundStyle(draft.canAdd ? LK.Palette.accent : Color.secondary)
                .frame(maxWidth: .infinity, minHeight: 28)
                .lkSoftCard()
        }
        .buttonStyle(.lkPressable)
        .disabled(!draft.canAdd || !isConnected)
    }

    @ViewBuilder
    private func everyAgent(_ draft: BackupDraft) -> some View {
        Toggle(isOn: Binding(get: { draft.all }, set: { self.draft?.all = $0 })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Same for all agents")
                Text("Copy this list to every agent").font(LK.Typography.caption).foregroundStyle(LK.Palette.quietText)
            }
        }
        .tint(LK.Palette.accent)
        .lkSoftCard()
        .padding(.top, LK.Spacing.sm)
        .backupRow()
        if draft.all {
            LKSectionNote("Saving replaces every agent's backups with this list.")
                .backupRow()
        }
    }

    private func load() async {
        if draft == nil, let known { draft = BackupDraft(known) }
        guard isConnected, !saving else { return }
        loadProblem = nil
        do {
            let answer = try await gateway.backupModels(for: profileId)
            guard !saving else { return }
            // What's being changed here isn't taken away.
            if draft?.changed != true, draft?.saved != answer { draft = BackupDraft(answer) }
            changed(answer)
        } catch {
            if !Task.isCancelled { loadProblem = LKModelText.problem(error) }
        }
    }

    private func save() {
        guard let current = draft, !saving else { return }
        guard current.changed else { return dismiss() }
        saving = true
        Task {
            defer { saving = false }
            do {
                let reply = try await gateway.setBackupModels(current.entries, all: current.sendsAll, for: profileId)
                changed(reply)
                guard let failed = reply.failed, !failed.isEmpty else { return dismiss() }
                draft?.wrote(reply, for: profileId)
                problem = ("Not Saved for Every Agent",
                           "Couldn't save it for \(failed.map { gateway.agentName($0) }.formatted(.list(type: .and))). Tap ✓ to try again.")
            } catch let error as HostError where error.code == "CHANGED" {
                problem = ("The Backups Changed", "They were changed on your Hermes instance meanwhile. Here they are now: make your change again.")
                draft = nil
                do {
                    let answer = try await gateway.backupModels(for: profileId)
                    draft = BackupDraft(answer)
                    changed(answer)
                } catch {
                    loadProblem = LKModelText.problem(error)
                }
            } catch {
                problem = ("Couldn't Save the Backups", LKModelText.problem(error))
            }
        }
    }
}

private extension View {
    /// A row of the list that looks like a card on the page.
    func backupRow() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, LK.Spacing.lg)
            .padding(.vertical, LK.Spacing.md / 2)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}
