import SwiftUI

/// Saves one skill file for several agents, without losing anyone's newer version or saving twice.
@MainActor
final class SkillSaver: ObservableObject {
    /// Agents whose copy is a different version from the one you opened (or last saw), with what it says now.
    typealias Newer = [(id: String, content: String)]

    /// The version each agent's copy is expected to be: the one you opened, or a newer one you've seen since.
    private var seen: [String: String] = [:]
    /// What was last sent for each agent: found there, it's your own save, not someone's newer version.
    private var sent: [String: String] = [:]

    /// Copies that aren't the version you started from. Looked at before anything is saved.
    func newer(than opened: String, saving file: String, name: String, for ids: [String], on gateway: GatewayClient) async throws -> Newer {
        var out: Newer = []
        for id in ids {
            let now = try await gateway.skill(name, for: id).content
            if now == sent[id] { seen[id] = now }
            if now != file, now != seen[id] ?? opened { out.append((id, now)) }
        }
        return out
    }

    /// You've seen these, and chose yours: they may be replaced.
    func replace(_ newer: Newer) { for one in newer { seen[one.id] = one.content } }

    func save(_ file: String, over opened: String, name: String, for id: String, on gateway: GatewayClient) async throws {
        sent[id] = file
        try await gateway.saveSkill(content: file, name: name, category: nil, create: false, for: id, base: seen[id] ?? opened)
    }

    /// A new one; when it's there already with these very words, an earlier try worked though its reply was lost.
    func create(_ file: String, name: String, category: String?, for id: String, on gateway: GatewayClient) async throws {
        do {
            try await gateway.saveSkill(content: file, name: nil, category: category, create: true, for: id)
        } catch let error as HostError where error.code == "SKILL_EXISTS" {
            guard let there = try? await gateway.skill(name, for: id).content, there == file else { throw error }
        }
    }
}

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
    @StateObject private var saver = SkillSaver()
    /// New: the connection dropped for these, so they may have it. What was sent stays as it is until that's settled.
    @State private var unsure: Set<String> = []
    /// Edit: agents with a newer version than the one you opened: which to keep?
    @State private var clash: Clash?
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

    private struct Clash: Identifiable {
        let newer: SkillSaver.Newer
        let mine: String
        let id = UUID()
    }

    private static let blank = "## When to use\n\n\n## Steps\n\n1. "
    private var isNew: Bool { existing == nil }
    /// The file as it stands.
    private var file: String {
        Self.content(from: document, original: existing?.content, name: isNew ? slug : name, words: cleanWords, text: text)
    }
    /// Something was typed, drafted or changed that Cancel would lose.
    private var changed: Bool {
        if let existing { return !text.isEmpty && file != existing.content }
        return !idea.isEmpty || !name.isEmpty || !words.isEmpty || !(text.isEmpty || text == Self.blank)
    }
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
                    ToolbarItem(placement: .cancellationAction) { FormCancelButton(changed: changed) { dismiss() }.disabled(saving) }
                }
                .onAppear(perform: start)
                .sheet(item: $clash) { clash in
                    EditClashSheet(what: "This skill", copies: true, clashes: Self.clashes(clash.newer, mine: clash.mine, name: gateway.agentName)) { kept in
                        settle(clash, newerStays: kept)
                    }
                }
        }
        .interactiveDismissDisabled(saving || drafting || changed)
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
            LKSecondaryButton("Write It Myself") {
                problem = nil
                document = nil
                category = nil
                if text.isEmpty { text = Self.blank }
                writing = true
                focus = .name
            }
            .disabled(drafting)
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
        .disabled(saving || !unsure.isEmpty)
        .lkBottomBar {
            if let problem { LKNotice(.warning, problem) }
            LKPrimaryButton(button) { save() }.disabled(!canSave)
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

    /// One question for each different newer version, naming whose it is.
    static func clashes(_ newer: SkillSaver.Newer, mine: String, name: (String) -> String) -> [EditClash] {
        var versions: [(ids: [String], content: String)] = []
        for one in newer {
            if let at = versions.firstIndex(where: { $0.content == one.content }) { versions[at].ids.append(one.id) } else { versions.append(([one.id], one.content)) }
        }
        return versions.map { version in
            EditClash(id: version.ids.joined(separator: "\n"), title: "For \(version.ids.map(name).formatted(.list(type: .and)))",
                      mine: mine, newer: version.content)
        }
    }

    private func save() {
        focus = nil
        saving = true
        problem = nil
        let file = self.file
        Task {
            if let existing { await change(existing, to: file, for: owners) } else { await create(file) }
        }
    }

    private func create(_ file: String) async {
        var problems: [String] = []
        unsure = []
        for id in targets {
            do {
                try await saver.create(file, name: slug, category: category, for: id, on: gateway)
                done.insert(id)  // trying again only does the rest
            } catch {
                if OneAdd.replyLost(error) { unsure.insert(id) }
                problems.append(everyone.count == 1 ? error.localizedDescription : "\(gateway.agentName(id)): \(error.localizedDescription)")
            }
        }
        saving = false
        guard problems.isEmpty else {
            if !unsure.isEmpty { problems.append("It may have been saved all the same. Tap \(button) again: Lekora checks first, so you don't get it twice.") }
            return problem = problems.joined(separator: "\n")
        }
        saved("\(LKSkillText.title(slug)) is ready for \(who(everyone.filter { done.contains($0) }))")
        dismiss()
    }

    /// Every copy is looked at first: one that isn't the version you opened is asked about, never overwritten unseen.
    private func change(_ existing: SkillDetail, to file: String, for ids: [String], again: Bool = false) async {
        do {
            let newer = try await saver.newer(than: existing.content, saving: file, name: existing.skill.name, for: ids, on: gateway)
            guard newer.isEmpty else {
                saving = false
                return clash = Clash(newer: newer, mine: file)
            }
        } catch {
            saving = false
            return problem = Self.unsaved(error)
        }
        var problems: [String] = []
        for id in ids {
            do {
                try await saver.save(file, over: existing.content, name: existing.skill.name, for: id, on: gateway)
            } catch let error as HostError where error.code == "SKILL_CHANGED" && !again {
                return await change(existing, to: file, for: ids, again: true)  // changed just now: look again, and ask
            } catch {
                problems.append(everyone.count == 1 ? Self.unsaved(error) : "\(gateway.agentName(id)): \(Self.unsaved(error))")
            }
        }
        saving = false
        guard problems.isEmpty else { return problem = problems.joined(separator: "\n") }
        saved("Saved. It counts from the next message.")
        dismiss()
    }

    /// Yours for the ones you chose it for; the others keep their newer version.
    private func settle(_ clash: Clash, newerStays: Set<String>) {
        guard let existing else { return }
        let kept = Set(newerStays.flatMap { $0.split(separator: "\n").map(String.init) })
        saver.replace(clash.newer.filter { !kept.contains($0.id) })
        let rest = owners.filter { !kept.contains($0) }
        guard !rest.isEmpty else {
            saved("Kept what was there")
            return dismiss()
        }
        saving = true
        problem = nil
        Task { await change(existing, to: clash.mine, for: rest) }
    }

    private static func unsaved(_ error: Error) -> String {
        OneAdd.replyLost(error) ? "The connection dropped, so it may not be saved yet. Your changes are still here: tap Save again."
            : error.localizedDescription
    }
}
