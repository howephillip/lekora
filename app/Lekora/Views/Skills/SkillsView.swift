import SwiftUI

/// Skills (docs/skills.md): one page for every agent's Hermes skills (owner, 2026-11-22). Hermes keeps
/// skills per agent; this shows each skill once with the agents that have it. Search first; what you made
/// or added comes before the ones that come with Hermes.
struct SkillsView: View {
    @ObservedObject var gateway: GatewayClient

    @State private var skills: [SharedSkill]?
    @State private var failure: String?
    @State private var query = ""
    @State private var filter = SkillList.Filter.all
    @State private var agent: String?
    /// Long groups that are shown whole.
    @State private var open: Set<String> = []
    @State private var choosingAdd = false
    @State private var finding: Finding?
    @State private var creating = false
    @State private var toast: LKToast?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The catalog, opened with these words.
    private struct Finding: Identifiable {
        let id = UUID()
        let words: String
    }

    private var connected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }
    private var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        content
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Skills")
            .navigationSubtitle(gateway.savedHost?.instanceName ?? "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task(id: connected) { if connected { await load() } }
            .sensoryFeedback(.selection, trigger: filter)
            .sheet(item: $finding, onDismiss: { Task { await load() } }) { finding in
                SkillCatalogView(gateway: gateway, owned: skills ?? [], words: finding.words) { toast = LKToast(text: $0) }
            }
            .sheet(isPresented: $creating, onDismiss: { Task { await load() } }) {
                SkillEditorView(gateway: gateway, existing: nil) { toast = LKToast(text: $0) }
            }
            .lkToast($toast, above: 100)
    }

    @ViewBuilder
    private var content: some View {
        if let skills {
            ZStack(alignment: .bottomTrailing) {
                VStack(spacing: 0) {
                    LKSearchField("Search skills or agents", text: $query)
                        .padding(.horizontal, LK.Spacing.lg)
                        .padding(.bottom, LK.Spacing.sm)
                    LKPage(bottom: 96) {
                        if skills.isEmpty {
                            LKEmpty("No Skills Yet", "Skills teach your agents how to do something well. Add one from Hermes' catalog, or describe your own.",
                                    symbol: "sparkles", button: "Find in Catalog") { finding = Finding(words: "") }
                        } else if words.isEmpty {
                            narrowing(skills)
                            list(skills)
                        } else {
                            results(skills)
                        }
                    }
                    .refreshable { await load() }
                    .animation(LK.Motion.respecting(reduceMotion, LK.Motion.snap), value: open)
                }
                LKComposeButton("Add Skill", symbol: "plus") {
                    LKKeyboard.dismiss()
                    choosingAdd = true
                }
                .disabled(!connected)
                // On the button, so the choices open from it.
                .confirmationDialog("Add a Skill", isPresented: $choosingAdd, titleVisibility: .visible) {
                    Button("Find in Catalog") { finding = Finding(words: "") }
                    Button("New Skill") { creating = true }
                } message: {
                    Text("Add one others made, or describe a new one.")
                }
                .padding(LK.Spacing.xl)
            }
        } else {
            LKPage {
                if !connected {
                    LKEmpty.notConnected("The list of skills is", gateway.savedHost?.instanceName)
                } else if let failure {
                    LKEmpty.failed("Couldn't Load the Skills", failure) {
                        self.failure = nil
                        Task { await load() }
                    }
                } else {
                    LKLoading()
                }
            }
        }
    }

    // MARK: - Narrowing it down

    @ViewBuilder
    private func narrowing(_ skills: [SharedSkill]) -> some View {
        let chips = SkillList.chips(skills, agent: agent, chosen: filter)
        if !chips.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: LK.Spacing.sm) {
                    ForEach(chips) { chip in
                        LKChip(title: chip.filter.title, count: chip.count, selected: filter == chip.filter) {
                            withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) { filter = filter == chip.filter ? .all : chip.filter }
                        }
                    }
                }
                .padding(.horizontal, LK.Spacing.lg)
            }
            .padding(.horizontal, -LK.Spacing.lg)
        }
        if gateway.profiles.count > 1 {
            LKAgentFilter(gateway: gateway, counts: SkillList.counts(skills), unit: "skills", picked: $agent)
        }
    }

    // MARK: - The skills

    @ViewBuilder
    private func list(_ skills: [SharedSkill]) -> some View {
        let shown = skills.filter { SkillList.matches($0, filter, agent: agent) }
        let groups = SkillList.groups(shown)
        if shown.isEmpty {
            if filter == .off {
                LKEmpty("Nothing Is Off", "Every skill here is on.")
            } else {
                LKEmpty("Nothing Here", "No skills like that\(agent.map { " for \(gateway.agentName($0))" } ?? "").", symbol: "sparkles")
            }
        }
        ForEach(groups) { group in
            if group.id == groups.first(where: { $0.kind == group.kind })?.id {
                LKSectionTitle(group.kind.title, count: shown.filter { $0.kind == group.kind }.count)
            }
            if let category = group.category {
                let off = group.skills.filter { !SkillList.off($0, agent: agent).isEmpty }.count
                LKDayHeader(off > 0 && filter != .off ? "\(category) · \(off) off" : category)
            }
            card(group)
        }
    }

    private func card(_ group: SkillList.Group) -> some View {
        let whole = filter == .off || open.contains(group.id)
        let count = SkillList.shown(group.skills.count, limit: group.category == nil ? 8 : 4, open: whole)
        return LKRowsCard {
            ForEach(group.skills.prefix(count)) { link($0) }
            if count < group.skills.count {
                Button { open.insert(group.id) } label: {
                    HStack {
                        Text("Show All \(group.skills.count)")
                        Spacer()
                        Image(systemName: "chevron.down").font(LK.Typography.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .font(LK.Typography.subheadline.weight(.medium))
                    .foregroundStyle(LK.Palette.accent)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show all \(group.skills.count) in \(group.category ?? group.kind.title)")
            }
        }
    }

    @ViewBuilder
    private func results(_ skills: [SharedSkill]) -> some View {
        let found = SkillList.search(skills, words, agentName: gateway.agentName)
        if found.isEmpty {
            LKEmpty("No Skills with “\(words)”", "There may be one in Hermes' catalog.", symbol: "magnifyingglass",
                    button: connected ? "Look in the Catalog" : nil) {
                LKKeyboard.dismiss()
                finding = Finding(words: words)
            }
        } else {
            LKDayHeader(found.count == 1 ? "1 skill" : "\(found.count) skills")
            LKRowsCard { ForEach(found) { link($0, searching: true) } }
        }
    }

    private func link(_ skill: SharedSkill, searching: Bool = false) -> some View {
        NavigationLink {
            SkillDetailView(gateway: gateway, name: skill.name, known: skill) { happened in
                if let happened { toast = LKToast(text: happened) }
                Task { await load() }
            }
        } label: {
            SkillRow(gateway: gateway, skill: skill, agent: searching ? nil : agent, query: searching ? words : "")
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture().onEnded { LKKeyboard.dismiss() })
    }

    private func load() async {
        do {
            skills = try await gateway.allSkills()
            failure = nil
            if let agent, !gateway.profiles.contains(where: { $0.profile_id == agent }) { self.agent = nil }
        } catch is CancellationError {
        } catch {
            if skills == nil { failure = error.localizedDescription } else { toast = LKToast(text: "Couldn't refresh: \(error.localizedDescription)") }
        }
    }
}

/// One skill in the list: its name, what it's for, who has it, and clearly when it's off.
private struct SkillRow: View {
    @ObservedObject var gateway: GatewayClient
    let skill: SharedSkill
    /// Only this agent counts (chosen at the top).
    var agent: String?
    var query = ""
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let off = SkillList.offWords(skill, agent: agent, name: gateway.agentName)
        HStack(spacing: LK.Spacing.sm) {
            VStack(alignment: .leading, spacing: 4) {
                LKHeadRow {
                    Text(LKChatText.highlighted(skill.title, query: query))
                        .font(LK.Typography.body.weight(.semibold))
                        .foregroundStyle(off == "Off" ? .secondary : .primary)
                        .multilineTextAlignment(.leading)
                } button: {
                    if let off { LKTag(off, symbol: "moon.fill", tint: KanbanBoard.sand) }
                }
                if !skill.words.isEmpty {
                    Text(LKChatText.highlighted(skill.words, query: query))
                        .font(LK.Typography.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        .multilineTextAlignment(.leading)
                }
                if gateway.profiles.count > 1 {
                    LKAgentsLine(gateway: gateway, agents: skill.agents.map { ($0.profile_id, $0.enabled) })
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
