import SwiftUI

// Group chats (docs/group-chats.md): making and changing a group, and @mentions while writing.

/// New Group, or a group's settings: its name, who's in it, what it cost, each member's side, Status Updates
/// and Delete. The one button at the bottom says what's still missing.
struct GroupEditorView: View {
    @ObservedObject var gateway: GatewayClient
    /// nil: a new group.
    let group: GroupData?
    /// A new group was made (to open it).
    var created: (GroupData) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var name: String
    @State private var picked: Set<String>
    /// The group this page's changes are changes to: the newest one the instance sent.
    @State private var base: GroupData?
    /// The faces to pick from are open (always for a new group).
    @State private var picking = false
    /// What's on its way ("Creating…"): everything else waits.
    @State private var busy: String?
    @State private var problem: (title: String, words: String)?
    @State private var confirmingDelete = false
    @State private var addingAgent = false
    @State private var details: GroupDetails?
    @State private var detailsProblem: String?
    @State private var toast: LKToast?

    init(gateway: GatewayClient, group: GroupData?, created: @escaping (GroupData) -> Void = { _ in }) {
        self.gateway = gateway
        self.group = group
        self.created = created
        _base = State(initialValue: group)
        _name = State(initialValue: group?.name ?? "")
        _picked = State(initialValue: Set(group?.members ?? []))
    }

    private var isConnected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }

    private var instanceName: String { gateway.savedHost?.instanceName ?? "your Hermes instance" }

    /// The picked agents that still exist, in the instance's order.
    private var members: [String] { gateway.profiles.map(\.profile_id).filter { picked.contains($0) } }

    private let deleting = "Deleting…"

    private var changed: Bool { GroupWords.changed(base, name: name, members: picked) }

    private var button: GroupWords.MainButton {
        .init(isNew: group == nil, name: name, picked: members.count, connected: isConnected)
    }

    var body: some View {
        NavigationStack {
            LKPage(spacing: LK.Spacing.md) {
                if group == nil, gateway.profiles.count < 2 {
                    LKEmpty("A Group Needs Two Agents", "Add another agent, then bring them together here.",
                            symbol: "person.2", button: "Add an Agent") { addingAgent = true }
                } else {
                    nameCard
                    if GroupWords.isFull(name) { LKSectionNote("That's as long as a group's name can be.") }
                    if !isConnected {
                        LKNotice(.info, "Not connected to \(instanceName). You can change the group once Lekora can reach it.")
                    }
                    if let group { settings(group) } else { faces }
                }
            }
            .animation(LK.Motion.respecting(reduceMotion, LK.Motion.snap), value: picking)
            .refreshable { await loadDetails() }
            .navigationTitle(group == nil ? "New Group" : "Group")
            .navigationSubtitle(gateway.savedHost?.instanceName ?? "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if group == nil || changed {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }.disabled(busy != nil)
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }.disabled(busy != nil)
                    }
                }
            }
            .lkToast($toast)
            .modifier(MainBar(shows: group == nil ? gateway.profiles.count > 1 : changed) {
                LKPrimaryButton(busy ?? button.title) { save() }
                    .disabled(!button.ready || busy != nil)
            })
            .sheet(isPresented: $addingAgent) {
                AddAgentView(gateway: gateway, instanceName: instanceName) { made in
                    picked.formUnion([made.profile_id] + gateway.profiles.prefix(1).map(\.profile_id))
                }
            }
            .alert(problem?.title ?? "", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(problem?.words ?? "")
            }
            .task(id: isConnected) { await loadDetails() }
            // Changed on another phone while this is open: follow it, with what's being changed here on top.
            .onChange(of: group) { _, new in
                guard let new, let old = base else { return }
                (name, picked) = GroupWords.follow(old, new, name: name, members: picked)
                base = new
                Task { await loadDetails() }
            }
            .onChange(of: name) { _, text in
                let short = GroupWords.limited(text)
                if short != text { name = short }
            }
        }
        .tint(LK.Palette.accent)
        .interactiveDismissDisabled(busy != nil || changed)
    }

    /// The bottom button, only while there's something to do with it.
    private struct MainBar<Bar: View>: ViewModifier {
        let shows: Bool
        @ViewBuilder let bar: Bar

        func body(content: Content) -> some View {
            if shows { content.lkBottomBar { bar } } else { content }
        }
    }

    // MARK: - Its name

    private var nameCard: some View {
        HStack(spacing: 14) {
            Group {
                if members.isEmpty {
                    Image(systemName: "person.3.fill").font(.title2).foregroundStyle(LK.Palette.accent)
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
                        .frame(width: 60, height: 60)
                        .background(LK.Palette.accent.opacity(0.14), in: Circle())
                        .accessibilityHidden(true)
                } else {
                    LKGroupAvatar(members: members, palettes: gateway.avatarPalettes, size: 60)
                }
            }
            TextField("Group Name", text: $name)
                .font(LK.Typography.title)
                .submitLabel(.done)
                #if os(iOS)
                .textInputAutocapitalization(.words)
                #endif
                .frame(minHeight: 44)
                .disabled(busy != nil)
                .accessibilityLabel("Group name")
            if group != nil {
                Image(systemName: "pencil").foregroundStyle(LK.Palette.accent).accessibilityHidden(true)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // the whole prompt fits
        .lkSoftCard()
    }

    // MARK: - Who's in it

    /// Every agent on the instance as a big face; tap to add it, again to take it out.
    @ViewBuilder
    private var faces: some View {
        if group == nil { LKSectionTitle("Who's in It?", count: members.isEmpty ? nil : members.count) }
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: GroupWords.columns(typeSize)), spacing: 10) {
            ForEach(gateway.profiles) { profile in
                let id = profile.profile_id
                GroupFace(id: id, name: profile.name, palette: gateway.avatarPalettes[id], picked: picked.contains(id)) {
                    if picked.remove(id) == nil { picked.insert(id) }
                }
            }
        }
        .disabled(busy != nil)
        .sensoryFeedback(.selection, trigger: picked)
        LKSectionNote("In the group, @name talks to one agent. Without an @mention, everyone answers.")
    }

    // MARK: - A group's settings

    @ViewBuilder
    private func settings(_ group: GroupData) -> some View {
        // An agent that was deleted can leave a group with too few: it's read-only until someone joins.
        let short = gateway.profiles.filter { group.members.contains($0.profile_id) }.count < 2
        if short {
            LKNotice(.warning, "This group has fewer than two agents left. Add someone below to keep talking.")
        }
        if details != nil || (isConnected && detailsProblem == nil) { costCard }
        LKHeadRow {
            LKSectionTitle("Members", count: members.count)
        } button: {
            if !short {
                LKPillButton(picking ? "Show Details" : "Add or Remove",
                             systemImage: picking ? "list.bullet" : "person.badge.plus") { picking.toggle() }
                    .disabled(busy != nil)
                    .fixedSize()  // its words whole, or under the title
                    .padding(.top, LK.Spacing.md)
            }
        }
        if picking || short {
            faces
        } else {
            LKRowsCard {
                ForEach(members, id: \.self) { id in memberRow(id) }
            }
            if let detailsProblem, details == nil {
                LKHeadRow {
                    Text(detailsProblem).font(LK.Typography.footnote).foregroundStyle(.secondary)
                } button: {
                    LKPillButton("Try Again") { Task { await loadDetails() } }
                }
                .padding(.horizontal, LK.Spacing.xs)
            }
        }
        LKSectionTitle("Notices")
        LKRowsCard {
            // How many of Hermes' own notices the group shows (docs/status-updates.md).
            let current = gateway.statusUpdates(for: group.key)
            LKMenuRow("Status Updates", "bell", value: ChatSettingsWords.statusUpdates(current)) {
                Picker("Status Updates", selection: Binding(get: { current }, set: { changeStatusUpdates($0, for: group) })) {
                    ForEach(ChatSettingsWords.statusUpdatesChoices) { Text($0.title).tag($0.value) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        }
        .disabled(!isConnected)
        LKSectionNote(ChatSettingsWords.statusUpdatesNote(gateway.statusUpdates(for: group.key)))
        LKSecondaryButton(busy == deleting ? deleting : "Delete Group", systemImage: "trash", role: .destructive) { confirmingDelete = true }
            .disabled(!isConnected || busy != nil)
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            // On the button, so the question points at it.
            .confirmationDialog("Delete \(group.name)?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete Group", role: .destructive) { delete(group) }
            } message: {
                Text("Its messages are deleted on every phone. The agents stay.")
            }
            .padding(.top, LK.Spacing.lg)
        LKSectionNote("Deletes the group and its messages, on every phone. The agents themselves stay.")
    }

    // MARK: - Details (owner, 2026-11-20): each agent's side of the group, from Hermes

    private var costCard: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Cost So Far").font(LK.Typography.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            Text(GroupWords.total(details))
                .font(.system(.title, design: .rounded).weight(.bold))
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(LKUsageText.tokens(in: details?.totals.input_tokens, out: details?.totals.output_tokens).map { "Tokens: \($0)" }
                 ?? "Everyone's cost, added up")
                .font(LK.Typography.subheadline).foregroundStyle(.secondary)
            if details?.members.contains(where: { GroupWords.costUnknown($0.usage) }) == true {
                Text("“—” means Hermes doesn't know what that model costs.")
                    .font(LK.Typography.footnote).foregroundStyle(.secondary).padding(.top, 2)
            }
        }
        .lkSoftCard(padding: 16)
        .accessibilityElement(children: .combine)
    }

    private func memberRow(_ id: String) -> some View {
        let side = details?.members.first { $0.profile_id == id }
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: LK.Spacing.sm))
            : AnyLayout(HStackLayout(alignment: side == nil ? .center : .top, spacing: LK.Spacing.md))
        return layout {
            LKAgentAvatar(id: id, palette: gateway.avatarPalettes[id], size: 44)
            VStack(alignment: .leading, spacing: 3) {
                LKHeadRow {
                    Text(gateway.agentName(id)).font(LK.Typography.headline)
                } button: {
                    if let cost = LKUsageText.cost(side?.usage?.cost_usd) {
                        Text(cost).font(LK.Typography.headline.monospacedDigit())
                    } else if GroupWords.costUnknown(side?.usage) {
                        Text("—").font(LK.Typography.headline).foregroundStyle(.secondary).accessibilityLabel("Cost not known")
                    }
                }
                if let title = side?.title, !title.isEmpty {
                    Text("“\(title)”").font(LK.Typography.subheadline).foregroundStyle(.secondary).lineLimit(3)
                }
                ForEach(GroupWords.side(side, asked: details != nil, failed: detailsProblem != nil || !isConnected), id: \.self) { line in
                    Text(line).font(LK.Typography.footnote).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    private func loadDetails() async {
        guard let group, isConnected else { return }
        do {
            details = try await gateway.groupDetails(group.group_id)
            detailsProblem = nil
        } catch {
            guard !Task.isCancelled else { return }
            detailsProblem = "Couldn't get the details: \(error.localizedDescription)"
            if details != nil { toast = LKToast(text: "Couldn't refresh the details") }
        }
    }

    // MARK: - Changing it

    private func changeStatusUpdates(_ value: String, for group: GroupData) {
        Task {
            if let problem = await gateway.saveStatusUpdates(value, for: group.key) { toast = LKToast(text: problem) }
        }
    }

    private func save() {
        LKKeyboard.dismiss()
        busy = group == nil ? "Creating…" : "Saving…"
        let trimmed = GroupWords.clean(name)
        let ordered = members
        Task {
            defer { busy = nil }
            do {
                if let group {
                    // Only what was changed here, so a change made on another phone stays.
                    let edits = GroupWords.edits(from: base ?? group, now: gateway.group(for: group.key) ?? group, name: name,
                                                 members: picked, agents: gateway.profiles.map(\.profile_id))
                    if edits.name != nil || edits.members != nil {
                        try await gateway.updateGroup(group.group_id, name: edits.name, members: edits.members)
                    }
                    dismiss()
                } else {
                    let made = try await gateway.createGroup(name: trimmed, members: ordered)
                    dismiss()
                    created(made)
                }
            } catch {
                problem = (group == nil ? "Couldn't Create the Group" : "Couldn't Save the Group", error.localizedDescription)
            }
        }
    }

    private func delete(_ group: GroupData) {
        busy = deleting
        Task {
            defer { busy = nil }
            do {
                try await gateway.deleteGroup(group.group_id)
                dismiss()
            } catch {
                problem = ("Couldn't Delete the Group", error.localizedDescription)
            }
        }
    }
}

/// An agent to pick for a group: its face big, its name, a tick when it's in. A wide row at the largest text sizes.
private struct GroupFace: View {
    let id: String
    let name: String
    let palette: Int?
    let picked: Bool
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous)
        Button(action: action) {
            Group {
                if typeSize.isAccessibilitySize {
                    HStack(spacing: LK.Spacing.md) {
                        LKAgentAvatar(id: id, palette: palette, size: 56)
                        Text(name).font(LK.Typography.headline).multilineTextAlignment(.leading)
                            .dynamicTypeSize(...DynamicTypeSize.accessibility3)  // words stay whole
                            .frame(maxWidth: .infinity, alignment: .leading)
                        tick
                    }
                    .padding(14)
                } else {
                    VStack(spacing: 6) {
                        LKAgentAvatar(id: id, palette: palette, size: 66)
                        Text(name).font(LK.Typography.subheadline.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 14)
                    .padding(.bottom, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .topTrailing) { tick.padding(8) }
                }
            }
            .foregroundStyle(.primary)
            .background {
                shape.fill(LK.Canvas.card)
                if picked { shape.fill(LK.Palette.accent.opacity(0.14)) }
            }
            .overlay { shape.strokeBorder(LK.Palette.accent, lineWidth: picked ? 2 : 0) }
            .contentShape(shape)
        }
        .buttonStyle(.lkPressable)
        .accessibilityLabel(name)
        .accessibilityAddTraits(picked ? .isSelected : [])
        .accessibilityHint(picked ? "Takes it out of the group" : "Adds it to the group")
    }

    private var tick: some View {
        Image(systemName: picked ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .foregroundStyle(picked ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(.tertiary))
            .contentTransition(.symbolEffect(.replace))
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // doesn't cover the face
    }
}

/// A group's page in words.
enum GroupWords {
    /// The one button at the bottom: what it does, or what's still missing.
    struct MainButton: Equatable {
        let title: String
        let ready: Bool

        init(isNew: Bool, name: String, picked: Int, connected: Bool) {
            let named = !GroupWords.clean(name).isEmpty
            ready = connected && named && picked >= 2
            title = !connected ? "Not Connected"
                : picked == 0 ? (named ? "Pick Two Agents" : "Name It and Pick Two Agents")
                : picked == 1 ? "Pick One More Agent"
                : !named ? "Give It a Name"
                : isNew ? "Create Group" : "Save"
        }
    }

    static func clean(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Something here isn't saved yet.
    static func changed(_ group: GroupData?, name: String, members: Set<String>) -> Bool {
        guard let group else { return !clean(name).isEmpty || !members.isEmpty }
        return clean(name) != group.name || members != Set(group.members)
    }

    /// The longest name the instance keeps, counted as it counts (`MAX_NAME` in groups.py).
    static let maxName = 60

    static func limited(_ name: String) -> String {
        var name = name
        while name.unicodeScalars.count > maxName { name.removeLast() }
        return name
    }

    static func isFull(_ name: String) -> Bool { name.unicodeScalars.count >= maxName }

    /// The group changed elsewhere (`old` to `new`): this page's own changes, on top of the new one.
    static func follow(_ old: GroupData, _ new: GroupData, name: String, members: Set<String>) -> (String, Set<String>) {
        let was = Set(old.members)
        return (clean(name) == old.name ? new.name : name,
                Set(new.members).subtracting(was.subtracting(members)).union(members.subtracting(was)))
    }

    /// What to send: the name only if it was changed here, and for members what was added and taken out here,
    /// applied to who's in the group now. nil: leave it alone.
    static func edits(from base: GroupData, now: GroupData, name: String, members: Set<String>,
                      agents: [String]) -> (name: String?, members: [String]?) {
        let was = Set(base.members)
        let out = was.subtracting(members), added = members.subtracting(was)
        let result = (now.members.filter { !out.contains($0) } + agents.filter { added.contains($0) && !now.members.contains($0) })
            .filter(agents.contains)  // one that no longer exists can't be sent
        return (clean(name) == base.name ? nil : clean(name),
                (out.isEmpty && added.isEmpty) || Set(result) == Set(now.members) ? nil : result)
    }

    /// It used the model, but Hermes doesn't know the price ("$0" is a model that's really free).
    static func costUnknown(_ usage: ChatSettingsData.Usage?) -> Bool {
        guard let usage, usage.cost_usd == nil else { return false }
        return (usage.input_tokens ?? 0) + (usage.output_tokens ?? 0) > 0
    }

    /// Everyone's cost added up: "$0.12", "At least $0.12" when someone's isn't known, "—" when no one's is.
    static func total(_ details: GroupDetails?) -> String {
        guard let details, let cost = details.totals.cost_usd, let words = LKUsageText.cost(cost) else { return "—" }
        guard details.members.contains(where: { costUnknown($0.usage) }) else { return words }
        // Rounded down: "at least" has to be true.
        return cost == 0 ? "—" : cost < 0.01 ? "More than $0" : String(format: "At least $%.2f", (cost * 100 + 1e-6).rounded(.down) / 100)
    }

    /// Faces in a row: fewer as the text grows, so names stay whole.
    static func columns(_ size: DynamicTypeSize) -> Int { size.isAccessibilitySize ? 1 : size >= .xxLarge ? 2 : 3 }

    /// A member's side of the group: its model, then how full its memory is and its tokens.
    static func side(_ member: GroupDetails.Member?, asked: Bool, failed: Bool) -> [String] {
        guard let member else { return asked ? ["Nothing yet"] : failed ? [] : ["Asking Hermes…"] }
        let model = member.model?.components(separatedBy: "/").last.flatMap { $0.isEmpty ? nil : $0 }
        let lines = [model, LKUsageText.context(member.usage),
                     LKUsageText.tokens(in: member.usage?.input_tokens, out: member.usage?.output_tokens).map { "Tokens: \($0)" }]
            .compactMap { $0 }
        return lines.isEmpty ? ["Nothing yet"] : lines
    }
}

/// While writing "@co…" in a group: the members it could be, to tap.
enum LKMentionMatcher {
    /// The "@word" being written at the end of the text, without the "@" (nil when none).
    static func partial(in text: String) -> String? {
        guard let at = text.lastIndex(of: "@") else { return nil }
        if at > text.startIndex, !text[text.index(before: at)].isWhitespace { return nil }  // an e-mail address
        let word = text[text.index(after: at)...]
        guard !word.contains(where: \.isWhitespace) else { return nil }
        return String(word)
    }

    /// "all" (Everyone), then members whose id or name starts with what's written.
    static func suggestions(for text: String, members: [ProfileData]) -> [(handle: String, name: String)] {
        guard let partial = partial(in: text)?.lowercased() else { return [] }
        // "Everyone" first: it's the one that would otherwise sit off the edge.
        var out: [(handle: String, name: String)] = "all".hasPrefix(partial) ? [(handle: "all", name: "Everyone")] : []
        out += members
            .filter { $0.profile_id.lowercased().hasPrefix(partial) || $0.name.lowercased().hasPrefix(partial) }
            .map { (handle: $0.profile_id, name: $0.name) }
        return out
    }

    /// The agents a message @mentions (by id, or name without spaces), in the order written.
    static func mentioned(in text: String, among profiles: [ProfileData]) -> [String] {
        var handles: [String: String] = [:]
        for profile in profiles {
            handles[profile.profile_id.lowercased()] = profile.profile_id
            handles[profile.name.filter { !$0.isWhitespace }.lowercased()] = profile.profile_id
        }
        var found: [String] = []
        let words = text.split(whereSeparator: { $0.isWhitespace })
        for word in words where word.hasPrefix("@") {
            let handle = word.dropFirst().lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            if let id = handles[handle], !found.contains(id) { found.append(id) }
        }
        return found
    }

    /// The text with the "@word" being written completed to "@handle ".
    static func complete(_ text: String, with handle: String) -> String {
        guard let at = text.lastIndex(of: "@") else { return text }
        return String(text[..<at]) + "@" + handle + " "
    }
}

struct LKMentionSuggestions: View {
    let suggestions: [(handle: String, name: String)]
    let pick: (String) -> Void
    var palettes: [String: Int] = [:]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: LK.Spacing.sm) {
                ForEach(suggestions, id: \.handle) { item in
                    Button { pick(item.handle) } label: {
                        HStack(spacing: LK.Spacing.xs) {
                            if item.handle == "all" {
                                Image(systemName: "person.3.fill").font(LK.Typography.caption)
                            } else {
                                LKAgentAvatar(id: item.handle, palette: palettes[item.handle], size: 22)
                            }
                            Text(item.name).font(LK.Typography.subheadline)
                        }
                        .padding(.horizontal, LK.Spacing.md)
                        .padding(.vertical, LK.Spacing.xs)
                    }
                    .buttonStyle(.glass)
                    .accessibilityLabel("Mention \(item.name)")
                }
            }
            .padding(.horizontal, LK.Spacing.lg)
        }
    }
}

/// Usage in words: "$0.15", "12k in · 2k out", "3% of 200k context".
enum LKUsageText {
    static func cost(_ usd: Double?) -> String? {
        guard let usd else { return nil }
        return usd < 0.01 ? (usd == 0 ? "$0" : "<$0.01") : String(format: "$%.2f", usd)
    }

    static func tokens(in input: Int?, out output: Int?) -> String? {
        guard input != nil || output != nil else { return nil }
        return "\(short(input ?? 0)) in · \(short(output ?? 0)) out"
    }

    static func context(_ usage: ChatSettingsData.Usage?) -> String? {
        guard let used = usage?.context_tokens, let total = usage?.context_length, total > 0 else { return nil }
        return "\(Int((Double(used) / Double(total) * 100).rounded()))% of \(short(total)) context"
    }

    static func short(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1_000_000)
            : n >= 1000 ? "\(Int((Double(n) / 1000).rounded()))k" : "\(n)"
    }
}
