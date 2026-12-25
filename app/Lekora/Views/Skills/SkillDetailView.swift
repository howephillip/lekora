import SwiftUI

/// One skill (docs/skills.md): what it's for and where it came from, every agent with a switch (or Add),
/// removing it, and its instructions to read, or edit where that's allowed.
struct SkillDetailView: View {
    @ObservedObject var gateway: GatewayClient
    let name: String
    /// Something changed, with words for the page it came from when this one closes.
    var changed: (String?) -> Void

    @State private var shared: SharedSkill?
    @State private var detail: SkillDetail?
    @State private var failure: String?
    /// The instructions didn't load, though the rest did.
    @State private var unread: String?
    @State private var gone = false
    /// The skill as it was when you opened its editor: a reload behind it changes nothing there.
    @State private var editing: Editing?
    @State private var busy: Set<String> = []
    /// The agents to remove it from, once you've said so.
    @State private var removing: [String] = []
    @State private var toast: LKToast?
    @State private var changes = 0
    @Environment(\.dismiss) private var dismiss

    init(gateway: GatewayClient, name: String, known: SharedSkill? = nil, changed: @escaping (String?) -> Void = { _ in }) {
        self.gateway = gateway
        self.name = name
        self.changed = changed
        _shared = State(initialValue: known)
    }

    private struct Editing: Identifiable {
        let detail: SkillDetail
        let owners: [String]
        let id = UUID()
    }

    private var title: String { LKSkillText.title(name) }
    private var agents: [SharedSkill.Agent] {
        gateway.profiles.compactMap { profile in shared?.agents.first { $0.profile_id == profile.profile_id } }
    }
    private var missing: [String] { gateway.profiles.map(\.profile_id).filter { id in !agents.contains { $0.profile_id == id } } }
    private var removable: [String] { agents.filter(Self.canRemove).map(\.profile_id) }
    private static func canRemove(_ agent: SharedSkill.Agent) -> Bool { agent.essential != true && agent.source != "lekora" }

    /// Agents whose own copy an edit changes (not catalog copies, which Hermes keeps up to date).
    private var editable: [String] {
        (shared?.agents ?? []).filter { $0.source != "hub" && $0.source != "lekora" }.map(\.profile_id)
    }
    private var canEdit: Bool { detail.map { $0.skill.source != "hub" && $0.skill.source != "lekora" } ?? false }

    var body: some View {
        LKPage {
            if gone {
                LKEmpty("No Longer Here", "No agent has this skill any more.", symbol: "sparkles", button: "Back") { dismiss() }
            } else if let shared {
                header(shared)
                access
                instructions
            } else if let failure {
                LKEmpty.failed("Couldn't Load It", failure) {
                    self.failure = nil
                    Task { await load() }
                }
            } else {
                LKLoading()
            }
        }
        .refreshable { await load() }
        .navigationTitle("Skill")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { if !gone, hasActions { ToolbarItem(placement: .primaryAction) { menu } } }
        .sensoryFeedback(.success, trigger: changes)
        .confirmationDialog("Remove \(title) from \(who(removing))?",
                            isPresented: Binding(get: { !removing.isEmpty }, set: { if !$0 { removing = [] } }),
                            titleVisibility: .visible, presenting: removing.isEmpty ? nil : removing) { ids in
            Button("Remove", role: .destructive) { remove(from: ids) }
        } message: { ids in
            Text(LKSkillText.removing(agents.filter { ids.contains($0.profile_id) }.map { (gateway.agentName($0.profile_id), $0.source) }))
        }
        .sheet(item: $editing) { open in
            SkillEditorView(gateway: gateway, existing: open.detail, owners: open.owners) { happened in
                toast = LKToast(text: happened)
                Task { await load(); changed(nil) }
            }
        }
        // Again when the connection is back: what's shown may be old by then.
        .task(id: gateway.isOnline) { if gateway.isOnline || shared == nil { await load(quietly: true) } }
        .lkToast($toast)
    }

    private func who(_ ids: [String]) -> String {
        LKSkillText.who(ids.map(gateway.agentName), of: gateway.profiles.count)
    }

    // MARK: - What it is

    private func header(_ skill: SharedSkill) -> some View {
        let kind = skill.kind
        let document = detail.flatMap { SkillDocument($0.content) }
        let words = skill.words.isEmpty ? document?.value("description") ?? "" : skill.words
        return VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            SkillHeader(symbol: kind.symbol, tint: kind.tint, title: skill.title, words: words) {
                LKTag(kind.title, tint: kind.tint)
                if let category = skill.category, !category.isEmpty { LKTag(LKSkillText.title(category)) }
                if let off = SkillList.offWords(skill, name: gateway.agentName) { LKTag(off, symbol: "moon.fill", tint: KanbanBoard.sand) }
            }
            LKSectionNote(kind.words + (skill.title == name ? "" : " Agents know it as \(name)."))
        }
    }

    // MARK: - Agents

    @ViewBuilder
    private var access: some View {
        let essential = agents.contains { $0.essential == true }
        LKSectionTitle(gateway.profiles.count == 1 ? "On or Off" : "Agents")
        LKRowsCard {
            ForEach(gateway.profiles) { profile in
                row(profile.profile_id, agents.first { $0.profile_id == profile.profile_id })
            }
        }
        LKSectionNote(essential ? "Hermes needs this skill, so it always stays on."
                      : "Off means that agent doesn't use it in any app. Changes count from its next message.")
    }

    private func row(_ id: String, _ agent: SharedSkill.Agent?) -> some View {
        LKAgentAccessRow(gateway: gateway, id: id, words: words(agent), faded: agent?.enabled != true, busy: busy.contains(id)) {
            if let agent {
                Toggle(gateway.agentName(id), isOn: Binding(get: { agent.enabled }, set: { set([id], $0) }))
                    .labelsHidden()
                    .tint(LK.Palette.accent)
                    .disabled(agent.essential == true)
                if Self.canRemove(agent) {
                    Menu {
                        Button("Remove from \(gateway.agentName(id))…", systemImage: "trash", role: .destructive) { removing = [id] }
                    } label: {
                        Image(systemName: "ellipsis").foregroundStyle(.secondary)
                            .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its place
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("More for \(gateway.agentName(id))")
                    .padding(.trailing, -10)
                }
            } else {
                LKPillButton("Add", systemImage: "plus") { add(to: [id]) }
                    .disabled(agents.isEmpty)
                    .accessibilityLabel("Add to \(gateway.agentName(id))")
            }
        }
    }

    /// "On", and where this copy came from when it isn't like the rest.
    private func words(_ agent: SharedSkill.Agent?) -> String {
        guard let agent else { return "Doesn't have it" }
        let state = agent.essential == true ? "Always on" : agent.enabled ? "On" : "Off"
        let kind = SkillKind(source: agent.source)
        guard let shared, kind != shared.kind else { return state }
        return "\(state) · " + (kind == .made ? "Its own copy" : kind.title)
    }

    // MARK: - Instructions

    @ViewBuilder
    private var instructions: some View {
        LKHeadRow {
            LKSectionTitle("Instructions").fixedSize()
        } button: {
            if canEdit { LKPillButton("Edit", systemImage: "pencil") { edit() }.padding(.top, LK.Spacing.md) }
        }
        if let detail {
            let body = SkillDocument(detail.content)?.body ?? detail.content
            if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("It has no instructions yet.").foregroundStyle(.secondary).lkSoftCard(padding: 16)
            } else {
                SkillInstructions(body).id(detail.content).lkSoftCard(padding: 16)
            }
        } else if let unread {
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                Text(unread).font(LK.Typography.callout).foregroundStyle(.secondary)
                LKPillButton("Try Again", systemImage: "arrow.clockwise") {
                    self.unread = nil
                    Task { await load() }
                }
            }
            .lkSoftCard(padding: 16)
        } else {
            LKLoading("Reading it…").padding(.vertical, -40).lkSoftCard()
        }
    }

    // MARK: - More

    private var canSwitchAll: Bool { agents.count > 1 && !agents.contains { $0.essential == true } }
    private var hasActions: Bool { canEdit || missing.count > 1 || canSwitchAll || removable.count > 1 }

    private var menu: some View {
        Menu {
            if canEdit { Button("Edit", systemImage: "pencil") { edit() } }
            if missing.count > 1, !agents.isEmpty { Button("Add to Everyone", systemImage: "person.2.badge.plus") { add(to: missing) } }
            if canSwitchAll {
                if agents.contains(where: { !$0.enabled }) {
                    Button("Turn On for Everyone", systemImage: "sun.max") { set(agents.filter { !$0.enabled }.map(\.profile_id), true) }
                }
                if agents.contains(where: \.enabled) {
                    Button("Turn Off for Everyone", systemImage: "moon") { set(agents.filter(\.enabled).map(\.profile_id), false) }
                }
            }
            if removable.count > 1 {
                Button("Remove from Everyone…", systemImage: "trash", role: .destructive) { removing = removable }
            }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .disabled(!busy.isEmpty)
    }

    // MARK: - Doing it

    private func edit() { editing = detail.map { Editing(detail: $0, owners: editable) } }

    /// `quietly`: nobody asked, so a failure isn't worth a message while there's something to show.
    private func load(quietly: Bool = false) async {
        do {
            guard let found = try await gateway.allSkills().first(where: { $0.name == name }), !found.agents.isEmpty else {
                gone = true
                return
            }
            shared = found
            gone = false
            failure = nil
        } catch is CancellationError {
            return
        } catch {
            if shared == nil { failure = error.localizedDescription } else if !quietly { say("Couldn't refresh: \(error.localizedDescription)") }
            return
        }
        // A copy you can edit, when there is one: that's what Edit changes.
        guard let owner = editable.first ?? shared?.agents.first?.profile_id else { return }
        do {
            detail = try await gateway.skill(name, for: owner)
            unread = nil
        } catch is CancellationError {
        } catch {
            if detail == nil { unread = error.localizedDescription }
        }
    }

    private func say(_ words: String) { toast = LKToast(text: words) }

    /// Does it for one agent after another, and says what didn't work.
    private func run(_ ids: [String], done words: String? = nil, _ work: @escaping (String) async throws -> Void) {
        busy.formUnion(ids)
        Task {
            var problems: [String] = []
            for id in ids {
                do { try await work(id) } catch { problems.append("\(gateway.agentName(id)): \(error.localizedDescription)") }
            }
            await load()
            busy.subtract(ids)
            if problems.isEmpty { changes += 1 }
            let outcome = problems.isEmpty ? words : problems.joined(separator: "\n")
            changed(gone ? outcome : nil)
            if gone { dismiss() } else if let outcome { say(outcome) }
        }
    }

    private func set(_ ids: [String], _ on: Bool) {
        run(ids, done: ids.count > 1 ? "\(on ? "On" : "Off") for \(who(ids))" : nil) { id in
            try await gateway.setSkill(name, enabled: on, for: id)
        }
    }

    private func add(to ids: [String]) {
        // From a catalog copy when there is one: Hermes then keeps the new ones up to date too.
        guard let owner = agents.first(where: { $0.source == "hub" })?.profile_id ?? agents.first?.profile_id else { return }
        run(ids, done: "Added to \(who(ids))") { id in
            let result = try await gateway.copySkill(name, from: owner, to: [id])
            if let failed = result.failed.first { throw SkillsFailure(reason: failed.reason) }
        }
    }

    private func remove(from ids: [String]) {
        run(ids, done: "\(title) is removed from \(who(ids))") { id in
            try await gateway.removeSkill(name, for: id)
        }
    }
}
