import SwiftUI

/// New Skill (docs/skills.md): describe it and Hermes' model drafts it, or write it yourself, for the agents
/// you choose. Or Edit: the name stays, and every agent's own copy changes.
struct SkillEditorView: View {
    @ObservedObject var gateway: GatewayClient
    /// nil: a new skill.
    let existing: SkillDetail?
    /// Edit: the agents whose copy changes.
    var owners: [String] = []
    /// Saved: what to say on the page it came from.
    let saved: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var idea = ""
    @State private var writing = false
    @State private var drafting = false
    @State private var saving = false
    @State private var problem: String?

    @State private var name = ""
    @State private var words = ""
    @State private var text = ""
    @State private var category: String?
    /// The file it started from; nil for a blank one, or one without a header (then `text` is all of it).
    @State private var document: SkillDocument?
    @State private var chosen: Set<String> = []
    /// Agents that have the new skill already, after a save that only half worked.
    @State private var done: Set<String> = []
    @FocusState private var focus: Field?
    private enum Field { case idea, name, words, text }

    private static let ideas = ["Every Friday, sum up my week from my calendar and email",
                                "Plan a weekend trip: places, weather and what it costs",
                                "Turn my rough notes into a clear email"]

    init(gateway: GatewayClient, existing: SkillDetail?, owners: [String] = [], saved: @escaping (String) -> Void = { _ in }) {
        self.gateway = gateway
        self.existing = existing
        self.owners = owners
        self.saved = saved
    }

    private var isNew: Bool { existing == nil }
    /// An existing file without a header is edited whole.
    private var headless: Bool { existing != nil && document == nil }
    private var slug: String { LKSkillText.slug(name) }
    private var cleanWords: String { words.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    private var everyone: [String] { gateway.profiles.map(\.profile_id) }
    private var targets: [String] { isNew ? everyone.filter { chosen.contains($0) && !done.contains($0) } : owners }
    private func who(_ ids: [String]) -> String { LKSkillText.who(ids.map(gateway.agentName), of: everyone.count) }

    /// Hermes refuses more, unless the file says it over several lines and that stays as it is.
    private var tooLong: Bool {
        guard cleanWords.count > SkillDocument.descriptionLimit else { return false }
        return !(document?.isBlock("description") == true && document?.value("description") == cleanWords)
    }
    private var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !saving && !targets.isEmpty
            && (headless || (!slug.isEmpty && !cleanWords.isEmpty && !tooLong))
    }

    var body: some View {
        NavigationStack {
            Group { if isNew && !writing { describe } else { editor } }
                .navigationTitle(isNew ? "New Skill" : "Edit Skill")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                }
                .onAppear(perform: start)
        }
        .interactiveDismissDisabled(saving || drafting || writing || !isNew || !idea.isEmpty)
    }

    private func start() {
        if chosen.isEmpty { chosen = Set(everyone) }
        guard let existing, text.isEmpty else { return }
        name = existing.skill.name
        open(existing.content)
    }

    /// Fills the fields from a SKILL.md.
    private func open(_ content: String) {
        document = SkillDocument(content)
        guard let document else { return text = content }
        if isNew { name = LKSkillText.title(document.value("name") ?? "") }
        words = document.value("description") ?? ""
        text = document.body.trimmingCharacters(in: .newlines)
    }

    // MARK: - Describing it

    private var describe: some View {
        LKPage {
            LKSectionTitle("What Should It Do?")
            TextField("In your own words", text: $idea, axis: .vertical)
                .lineLimit(4...12)
                .focused($focus, equals: .idea)
                .disabled(drafting)
                .lkSoftCard(padding: 16)
            LKSectionNote("Hermes' model writes a first version. You can change everything before it's saved.")
            if idea.isEmpty {
                LKSectionTitle("For Example")
                LKRowsCard {
                    ForEach(Self.ideas, id: \.self) { example in
                        Button { idea = example } label: {
                            HStack(spacing: LK.Spacing.md) {
                                Text(example).font(LK.Typography.subheadline).foregroundStyle(.primary).multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                                Image(systemName: "arrow.up.left").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.vertical, 10)
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .lkBottomBar {
            if let problem { LKNotice(.warning, problem) }
            LKPrimaryButton(drafting ? "Writing a Draft…" : "Draft It", systemImage: "sparkles") { draft() }
                .disabled(idea.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || drafting)
                .skillBarButton()
            LKSecondaryButton("Write It Myself") {
                problem = nil
                document = nil
                category = nil
                if text.isEmpty { text = "## When to use\n\n\n## Steps\n\n1. " }
                writing = true
                focus = .name
            }
            .disabled(drafting)
            .skillBarButton()
        }
    }

    private func draft() {
        focus = nil
        drafting = true
        problem = nil
        Task {
            defer { drafting = false }
            do {
                let got = try await gateway.draftSkill(idea)
                category = got.category
                open(got.content)
                writing = true
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    // MARK: - Writing it

    private var editor: some View {
        LKPage {
            if !headless { about }
            LKSectionTitle("Instructions")
            TextField("What the agent should do, step by step", text: $text, axis: .vertical)
                .lineLimit(10...)
                .font(LK.Typography.callout)
                .autocorrectionDisabled()
                .focused($focus, equals: .text)
                .lkSoftCard(padding: 16)
            if isNew {
                LKSectionNote("Written for the agent. Start a line with ## for a heading, - for a list.")
                if everyone.count > 1 {
                    LKSectionTitle("Who Gets It?")
                    LKAgentPicker(gateway: gateway, chosen: $chosen)
                }
                LKPillButton("Describe It Instead", systemImage: "arrow.uturn.backward") {
                    problem = nil
                    writing = false
                }
            } else {
                LKSectionNote("\(owners.count > 1 ? "Changes it for \(who(owners)). " : "")The version before this is kept on the Hermes instance.")
            }
        }
        .disabled(saving)
        .lkBottomBar {
            if let problem { LKNotice(.warning, problem) }
            LKPrimaryButton(button) { save() }.disabled(!canSave).skillBarButton()
        }
    }

    private var button: String {
        if saving { return "Saving…" }
        if !isNew || everyone.count == 1 { return "Save" }
        if targets.isEmpty { return "Choose an Agent" }
        return targets.count == everyone.count ? "Save for Everyone" : targets.count == 1 ? "Save for 1 Agent" : "Save for \(targets.count) Agents"
    }

    private var about: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            if isNew {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Name", text: $name, axis: .vertical).font(LK.Typography.title).focused($focus, equals: .name)
                    if !slug.isEmpty, slug != name {
                        Text("Agents know it as \(slug)").font(LK.Typography.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(LKSkillText.title(name)).font(LK.Typography.title).accessibilityAddTraits(.isHeader)
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                TextField("What it's for", text: $words, axis: .vertical).focused($focus, equals: .words)
                Text(tooLong ? "\(cleanWords.count) characters: Hermes takes up to \(SkillDocument.descriptionLimit)"
                     : "Agents read this to know when to use it. \(cleanWords.count) of \(SkillDocument.descriptionLimit)")
                    .font(LK.Typography.caption)
                    .foregroundStyle(tooLong ? AnyShapeStyle(LK.Palette.warning) : AnyShapeStyle(.secondary))
            }
        }
        .lkSoftCard(padding: 16)
    }

    // MARK: - Saving

    /// The file to save: what wasn't changed stays exactly as it was.
    static func content(from document: SkillDocument?, original: String?, name: String, words: String, text: String) -> String {
        guard var next = document else {
            return original == nil ? SkillDocument(name: name, description: words, body: text).content : text
        }
        if next.value("name") != name { next.set("name", name, quoted: false) }
        if next.value("description")?.split(whereSeparator: \.isWhitespace).joined(separator: " ") != words { next.set("description", words) }
        if next.body.trimmingCharacters(in: .newlines) != text { next.body = text }
        if next == document, let original { return original }
        return next.content
    }

    private func save() {
        focus = nil
        saving = true
        problem = nil
        let asked = targets
        let file = Self.content(from: document, original: existing?.content, name: isNew ? slug : name, words: cleanWords, text: text)
        Task {
            var problems: [String] = []
            for id in asked {
                do {
                    try await gateway.saveSkill(content: file, name: existing?.skill.name, category: category, create: isNew, for: id)
                    if isNew { done.insert(id) }  // trying again only does the rest
                } catch {
                    problems.append(everyone.count == 1 ? error.localizedDescription : "\(gateway.agentName(id)): \(error.localizedDescription)")
                }
            }
            saving = false
            guard problems.isEmpty else { return problem = problems.joined(separator: "\n") }
            saved(isNew ? "\(LKSkillText.title(slug)) is ready for \(who(everyone.filter { done.contains($0) }))" : "Saved. It counts from the next message.")
            dismiss()
        }
    }
}
