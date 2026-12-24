import SwiftUI

/// Hermes' skills catalog (docs/skills.md): search, see who made it, then its safety check and who gets it.
struct SkillCatalogView: View {
    @ObservedObject var gateway: GatewayClient
    /// The skills agents have now.
    let owned: [SharedSkill]
    /// Added: what to say on the page it came from.
    let added: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var query: String
    /// The words the results are for (nil: not searched yet).
    @State private var searched: String?
    @State private var results: [CatalogSkill] = []
    @State private var searching = false
    @State private var failure: String?
    @State private var search = 0

    private static let ideas = ["Email", "Calendar", "PDF", "Research", "Writing", "Images", "Notes", "Travel"]

    init(gateway: GatewayClient, owned: [SharedSkill] = [], words: String = "", added: @escaping (String) -> Void = { _ in }) {
        self.gateway = gateway
        self.owned = owned
        self.added = added
        _query = State(initialValue: words)
    }

    private var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                LKSearchField("Search the catalog", text: $query)
                    .onSubmit { find() }
                    .padding(.horizontal, LK.Spacing.lg)
                    .padding(.vertical, LK.Spacing.sm)
                LKPage { content }
            }
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Skills Catalog")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .onAppear { if searched == nil, !words.isEmpty { find() } }
        }
    }

    @ViewBuilder
    private var content: some View {
        if searching {
            LKLoading("Searching the catalog…")
        } else if let failure {
            LKEmpty.failed("Couldn't Search", failure) { find() }
        } else {
            // The keyboard's Search key does the same.
            if !words.isEmpty, words != searched {
                LKPillButton("Search for “\(words)”", systemImage: "magnifyingglass", filled: true) { find() }
            }
            if let searched, !words.isEmpty {
                if results.isEmpty {
                    LKEmpty("Nothing for “\(searched)”", "Try another word, or describe your own skill with New Skill.", symbol: "magnifyingglass")
                } else {
                    LKDayHeader(results.count == 1 ? "1 skill for “\(searched)”" : "\(results.count) skills for “\(searched)”")
                    LKRowsCard { ForEach(results) { row($0) } }
                }
            } else {
                start
            }
        }
    }

    @ViewBuilder
    private var start: some View {
        LKSectionTitle("Ideas")
        LKFlow(spacing: 8, lineSpacing: 2) {
            ForEach(Self.ideas, id: \.self) { idea in
                LKChip(title: idea, selected: false) {
                    query = idea
                    find()
                }
            }
        }
        LKSectionTitle("Who Makes Them")
        LKRowsCard {
            ForEach(["builtin", "trusted", "community"], id: \.self) { level in
                VStack(alignment: .leading, spacing: 4) {
                    SkillTrustTag(level: level)
                    Text(LKSkillText.trustWords(level)).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                }
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }
        LKSectionNote("Hermes checks every skill for anything unsafe before you add it.")
    }

    private func row(_ item: CatalogSkill) -> some View {
        let have = owned.contains { $0.name == item.name }
        return NavigationLink {
            SkillInstallView(gateway: gateway, item: item, have: owned.first { $0.name == item.name }?.agents.map(\.profile_id) ?? []) { words in
                added(words)
                dismiss()
            }
        } label: {
            HStack(spacing: LK.Spacing.sm) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(LKSkillText.title(item.name)).font(LK.Typography.body.weight(.semibold)).multilineTextAlignment(.leading)
                    if !LKSkillText.description(item.description).isEmpty {
                        Text(item.description).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 3).multilineTextAlignment(.leading)
                    }
                    LKFlow(spacing: 6, lineSpacing: 5) {
                        SkillTrustTag(level: item.trust_level)
                        if have { LKTag("You have it", symbol: "checkmark", tint: LK.Palette.success) }
                        if !item.source.isEmpty, item.source != "official" {
                            Text(item.source).font(LK.Typography.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .padding(.vertical, 11)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture().onEnded { LKKeyboard.dismiss() })
    }

    private func find() {
        guard !words.isEmpty else { return }
        LKKeyboard.dismiss()
        let asked = words
        search += 1
        let this = search
        searching = true
        failure = nil
        Task {
            do {
                let found = LKSkillText.byTrust(try await gateway.searchSkills(asked))
                guard this == search else { return }
                results = found
                searched = asked
            } catch {
                guard this == search else { return }
                failure = error.localizedDescription
            }
            searching = false
        }
    }
}

/// Official, Trusted or Community, as Hermes rates who made it.
struct SkillTrustTag: View {
    let level: String

    var body: some View {
        LKTag(LKSkillText.trust(level), symbol: LKSkillText.trustSymbol(level), tint: LKSkillText.trustTint(level))
    }
}

/// A catalog skill before adding it: who made it, Hermes' safety check, and which agents get it.
struct SkillInstallView: View {
    @ObservedObject var gateway: GatewayClient
    let item: CatalogSkill
    let installed: (String) -> Void

    @State private var scan: SkillScan?
    @State private var failure: String?
    @State private var problem: String?
    @State private var confirming = false
    /// "Adding it for Ted…"
    @State private var installing: String?
    @State private var chosen: Set<String> = []
    /// Agents that have one by this name: Hermes doesn't add it twice.
    @State private var have: Set<String>
    @State private var allFindings = false

    init(gateway: GatewayClient, item: CatalogSkill, have: [String] = [], installed: @escaping (String) -> Void) {
        self.gateway = gateway
        self.item = item
        self.installed = installed
        _have = State(initialValue: Set(have))
    }

    private var title: String { LKSkillText.title(item.name) }
    private var everyone: [String] { gateway.profiles.map(\.profile_id) }
    private var targets: [String] { everyone.filter { chosen.contains($0) && !have.contains($0) } }
    private func who(_ ids: [String]) -> String { LKSkillText.who(ids.map(gateway.agentName), of: everyone.count) }

    var body: some View {
        LKPage {
            SkillHeader(symbol: SkillKind.catalog.symbol, tint: SkillKind.catalog.tint, title: title,
                        words: LKSkillText.description(item.description)) {
                SkillTrustTag(level: item.trust_level)
            }
            LKSectionNote(LKSkillText.trustWords(item.trust_level) + (item.source.isEmpty || item.source == "official" ? "" : " Source: \(item.source)."))
            LKSectionTitle("Safety Check")
            check
            if everyone.count > 1, scan?.policy != "block" {
                LKSectionTitle("Who Gets It?")
                LKAgentPicker(gateway: gateway, chosen: $chosen)
                    .disabled(installing != nil)
            }
            let already = everyone.filter(have.contains)
            if !already.isEmpty, scan?.policy != "block" {
                LKSectionNote("\(everyone.count == 1 ? "Your agent" : who(already).capitalizedFirst) already \(already.count == 1 ? "has" : "have") a skill with this name, so nothing changes there.")
            }
        }
        .navigationTitle("Add Skill")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .lkBottomBar {
            if let problem { LKNotice(.warning, problem) }
            LKPrimaryButton(button) { confirming = true }
                .disabled(scan == nil || scan?.policy == "block" || installing != nil || targets.isEmpty)
                .skillBarButton()
        }
        .confirmationDialog("Add \(title)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Add") { install() }
        } message: {
            Text("\(LKSkillText.trust(item.trust_level)) skill, for \(who(targets)). They can use it from their next message.")
        }
        .navigationBarBackButtonHidden(installing != nil)
        .interactiveDismissDisabled(installing != nil)
        .onAppear { if chosen.isEmpty { chosen = Set(everyone).subtracting(have) } }
        .task { if scan == nil { await look() } }
    }

    private var button: String {
        if let installing { return installing }
        if everyone.allSatisfy(have.contains) { return "Already Added" }
        if scan?.policy == "block" { return "Can't Be Added" }
        if scan == nil { return failure == nil ? "Checking It First…" : "Not Checked" }
        if targets.isEmpty { return "Choose an Agent" }
        if everyone.count == 1 { return "Add Skill" }
        return targets.count == everyone.count ? "Add for Everyone" : targets.count == 1 ? "Add for 1 Agent" : "Add for \(targets.count) Agents"
    }

    // MARK: - The safety check

    @ViewBuilder
    private var check: some View {
        if let scan {
            let tint = scan.policy == "block" ? LK.Palette.danger : LKSkillText.verdictTint(scan.verdict)
            VStack(alignment: .leading, spacing: LK.Spacing.md) {
                HStack(alignment: .top, spacing: LK.Spacing.md) {
                    Image(systemName: scan.policy == "block" ? "xmark.shield.fill" : LKSkillText.verdictSymbol(scan.verdict))
                        .font(.largeTitle).foregroundStyle(tint).accessibilityHidden(true)
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(LKSkillText.verdictTitle(scan)).font(LK.Typography.title)
                        Text(LKSkillText.verdictWords(scan)).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
                if scan.policy != "allow", let reason = scan.policy_reason, !reason.isEmpty {
                    Text("Hermes says: \(reason)").font(LK.Typography.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                }
                findings(LKSkillText.bySeverity(scan.findings))
            }
            .lkSoftCard(padding: 16, tint: tint)
        } else if let failure {
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                Label("Couldn't Check It", systemImage: "exclamationmark.triangle.fill")
                    .font(LK.Typography.headline).foregroundStyle(LK.Palette.warning)
                Text(failure).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                LKPillButton("Try Again", systemImage: "arrow.clockwise") {
                    self.failure = nil
                    Task { await look() }
                }
            }
            .lkSoftCard(padding: 16)
        } else {
            HStack(spacing: LK.Spacing.md) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    Text("Hermes is reading through it…").font(LK.Typography.headline)
                    Text("This can take a minute.").font(LK.Typography.subheadline).foregroundStyle(.secondary)
                }
            }
            .lkSoftCard(padding: 16)
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private func findings(_ all: [SkillScan.Finding]) -> some View {
        let count = SkillList.shown(all.count, limit: 3, open: allFindings)
        ForEach(Array(all.prefix(count).enumerated()), id: \.offset) { _, finding in
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                let plain = LKSkillText.finding(finding.category)
                LKHeadRow {
                    Text(plain ?? finding.description).font(LK.Typography.subheadline.weight(.semibold))
                } button: {
                    LKTag(LKSkillText.severity(finding.severity), tint: LKSkillText.severityTint(finding.severity))
                }
                if plain != nil { Text(finding.description).font(LK.Typography.footnote).foregroundStyle(.secondary) }
                if let file = finding.file, !file.isEmpty {
                    Text(finding.line.map { "\(file), line \($0)" } ?? file).font(LK.Typography.caption).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        }
        if count < all.count {
            Button { allFindings = true } label: {
                Text("Show All \(all.count)").font(LK.Typography.subheadline.weight(.semibold)).foregroundStyle(LK.Palette.accent)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -8)
        }
    }

    private func look() async {
        do {
            scan = try await gateway.scanSkill(item.identifier)
        } catch is CancellationError {
        } catch {
            failure = error.localizedDescription
        }
    }

    // MARK: - Adding it

    private func install() {
        problem = nil
        let asked = targets
        installing = "Adding…"
        Task {
            var problems: [String] = []
            for id in asked {
                if asked.count > 1 { installing = "Adding for \(gateway.agentName(id))…" }
                do {
                    try await gateway.installSkill(item.identifier, for: id)
                    have.insert(id)  // trying again only does the rest
                } catch {
                    problems.append("\(gateway.agentName(id)): \(error.localizedDescription)")
                }
            }
            installing = nil
            if problems.isEmpty { installed("\(title) is ready for \(who(asked))") } else { problem = problems.joined(separator: "\n") }
        }
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
