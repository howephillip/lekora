import SwiftUI

// The model picker's sheet (docs/model-picker.md): every model Hermes can switch to, with
// prices and abilities; OpenRouter's whole tool-capable catalog to browse; and per model,
// the companies hosting it and which of them OpenRouter may use.

/// Where the picker gets details beyond Hermes' own list.
public struct LKModelSource {
    public var catalog: (_ provider: String, _ models: [String]) async throws -> [CatalogModel]
    public var hosts: (_ model: String) async throws -> HostsResult
    public var setRouting: (_ model: String, _ mode: String, _ hosts: [String], _ noTraining: Bool) async throws -> RoutingChoice

    public init(catalog: @escaping (String, [String]) async throws -> [CatalogModel],
                hosts: @escaping (String) async throws -> HostsResult,
                setRouting: @escaping (String, String, [String], Bool) async throws -> RoutingChoice) {
        self.catalog = catalog
        self.hosts = hosts
        self.setRouting = setRouting
    }
}

// MARK: - Formatting

public enum LKModelText {
    /// "$15" "$3.00" "$0.50" "$0.05" "$0.038" "$0.006" "Free"
    public static func price(_ value: Double?) -> String? {
        guard let value else { return nil }
        if value == 0 { return "Free" }
        if value >= 10 { return String(format: "$%.0f", value) }
        // Two decimals, a third only when it matters ($0.038, not $0.050).
        var text = String(format: "%.3f", value)
        if text.hasSuffix("0") { text.removeLast() }
        return "$" + text
    }

    /// "$0.08 in · $0.50 out per 1M tokens" (or "Free", or nil when unknown)
    public static func prices(input: Double?, output: Double?) -> String? {
        if input == 0, output == 0 { return "Free" }
        guard let i = price(input), let o = price(output) else { return nil }
        return "\(i) in · \(o) out"
    }

    /// Every word of the search appears somewhere in the given texts ("deepseek v4.1 flash").
    public static func matches(_ search: String, in texts: [String?]) -> Bool {
        let words = search.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let haystack = texts.compactMap { $0?.lowercased() }.joined(separator: " ")
        return words.allSatisfy { haystack.contains($0) }
    }

    /// 1048576 -> "1M", 131072 -> "131K"
    public static func context(_ tokens: Int?) -> String? {
        guard let tokens, tokens > 0 else { return nil }
        if tokens >= 1_000_000 { return String(format: tokens % 1_000_000 < 50_000 ? "%.0fM" : "%.1fM", Double(tokens) / 1_000_000) }
        return "\(tokens / 1000)K"
    }

    /// Tokens as words, for people: 1048576 -> "about 750,000 words" (three quarters of a word each).
    static func words(_ tokens: Int?) -> String? {
        guard let tokens, tokens > 0 else { return nil }
        let words = Double(tokens) * 0.75
        let step: Double = words >= 100_000 ? 50_000 : words >= 10_000 ? 5_000 : 500
        return "about \(Int(max((words / step).rounded(.down), 1) * step).formatted(.number.locale(Locale(identifier: "en_US")))) words"
    }

    /// Under a list of models.
    static let legend = "Prices are for a million tokens, about 750,000 words: in is what a model reads, out is what it writes. Context is how much of a chat it keeps in mind."

    /// Under one model's price and context.
    static func explained(_ model: CatalogModel) -> String {
        var parts: [String] = []
        if model.free != true, model.input != nil || model.output != nil {
            parts.append("Prices are for a million tokens, about 750,000 words: in is what it reads, out is what it writes.")
        }
        if let words = words(model.context) { parts.append("It keeps \(words) of a chat in mind.") }
        return parts.isEmpty ? "Its price and context aren't known." : parts.joined(separator: " ")
    }

    /// "1M context", "Reasoning", "Reads Images", and Hermes' own label when it says more than the price does.
    static func tags(_ model: CatalogModel, label: String? = nil) -> [String] {
        var tags: [String] = []
        if let label, !label.isEmpty, !(label.lowercased() == "free" && model.free == true) { tags.append(label) }
        if let context = context(model.context) { tags.append("\(context) context") }
        if model.reasoning == true { tags.append("Reasoning") }
        if model.vision == true { tags.append("Reads Images") }
        return tags
    }

    /// "99.7% uptime · 131K context"
    static func hostFacts(_ host: ModelHost) -> String {
        [host.uptime.map { String(format: "%.1f%% uptime", $0) }, context(host.context).map { "\($0) context" }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// What to do with the hosts, for each way of choosing.
    static func hostHint(_ mode: String) -> String {
        switch mode {
        case "one": return "Tap the host to use. Cheapest first."
        case "prefer": return "Tap hosts in the order to try them. Cheapest first."
        case "only": return "Tap the hosts to allow. Cheapest first."
        default: return "Cheapest first."
        }
    }
}

// MARK: - Finding and sorting (pure, tested in ModelBrowserTests; runs off the main thread)

/// What a model must be, to show only those.
enum LKModelFilter: String, CaseIterable, Identifiable, Sendable {
    case free = "Free", reasoning = "Reasoning", vision = "Reads Images"
    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .free: return "gift"
        case .reasoning: return "brain"
        case .vision: return "eye"
        }
    }

    func keeps(_ model: CatalogModel) -> Bool {
        switch self {
        case .free: return model.free == true
        case .reasoning: return model.reasoning == true
        case .vision: return model.vision == true
        }
    }
}

enum LKModelSort: String, CaseIterable, Identifiable, Sendable {
    case maker = "By Maker", cheapest = "Cheapest", newest = "Newest", context = "Largest Context"
    var id: String { rawValue }
}

/// What's typed and chosen above a list of models.
struct LKModelQuery: Equatable, Sendable {
    var search = ""
    var filters: Set<LKModelFilter> = []

    var isSearching: Bool { !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var isActive: Bool { isSearching || !filters.isEmpty }

    func keeps(_ model: CatalogModel, provider: String? = nil) -> Bool {
        filters.allSatisfy { $0.keeps(model) } && LKModelText.matches(search, in: [model.id, model.name, model.maker_name, provider])
    }
}

/// One model in a list.
struct LKModelEntry: Identifiable, Hashable, Sendable {
    let model: CatalogModel
    let provider: String
    /// Hermes' own word for it ("Free").
    var label: String?
    /// Another one here has the same name: the id tells them apart.
    var showsId = false
    var id: String { provider + "\n" + model.id }
}

/// A provider's models, or a maker's.
struct LKModelSection: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    var entries: [LKModelEntry]
    /// "Hermes lists 40 of its 120 models."
    var note: String?

    /// How many show before "Show All".
    static let few = 5

    /// All of them when they were searched for, asked for, or nearly all showing anyway.
    func shown(all: Bool) -> [LKModelEntry] {
        all || entries.count <= Self.few + 1 ? entries : Array(entries.prefix(Self.few))
    }
}

enum LKModelList {
    static func filter(_ models: [CatalogModel], _ query: LKModelQuery) -> [CatalogModel] {
        models.filter { query.keeps($0) }
    }

    static func sorted(_ models: [CatalogModel], by sort: LKModelSort) -> [CatalogModel] {
        func cost(_ model: CatalogModel) -> Double { (model.input ?? .infinity) + (model.output ?? .infinity) }
        switch sort {
        case .cheapest: return models.sorted { cost($0) < cost($1) }
        case .context: return models.sorted { ($0.context ?? 0) > ($1.context ?? 0) }
        // A maker's newest first too: the first few are the ones to choose from.
        case .maker, .newest: return models.sorted { ($0.created ?? 0) > ($1.created ?? 0) }
        }
    }

    /// Makers with the most models first.
    static func byMaker(_ models: [CatalogModel]) -> [(name: String, models: [CatalogModel])] {
        let groups = Dictionary(grouping: models) { $0.maker_name ?? $0.maker ?? "Other" }
        return groups.map { ($0.key, $0.value) }
            .sorted { $0.models.count != $1.models.count ? $0.models.count > $1.models.count : $0.name < $1.name }
    }

    /// OpenRouter's whole catalog, as asked: by maker, or one list.
    static func catalog(_ models: [CatalogModel], _ query: LKModelQuery, by sort: LKModelSort) -> [LKModelSection] {
        let found = sorted(filter(models, query), by: sort)
        guard !found.isEmpty else { return [] }
        guard sort == .maker else {
            return [LKModelSection(id: sort.rawValue, title: sort.rawValue, entries: entries(found, provider: "openrouter"))]
        }
        return byMaker(found).map { LKModelSection(id: $0.name, title: $0.name, entries: entries($0.models, provider: "openrouter")) }
    }

    /// Hermes' list: the current provider first, without the model in use (it's at the top of the page).
    /// Searching or filtering looks in OpenRouter's whole catalog too, and shows the one in use where it is.
    static func picker(_ providers: [PromptCard.ModelProvider], details: [String: [String: CatalogModel]], catalog: [CatalogModel],
                       currentModel: String?, currentProvider: String?, _ query: LKModelQuery) -> [LKModelSection] {
        var sections: [LKModelSection] = []
        for provider in providers.filter(\.isCurrent) + providers.filter({ !$0.isCurrent }) {
            let models = provider.models
                .filter { query.isActive || !(provider.slug == currentProvider && $0 == currentModel) }
                .map { details[provider.slug]?[$0] ?? CatalogModel(id: $0) }
                .filter { query.keeps($0, provider: provider.name) }
            guard !models.isEmpty || (provider.slug == "openrouter" && !query.isActive) else { continue }
            let more = !query.isActive && provider.slug != "openrouter" && provider.totalModels > provider.models.count
            sections.append(LKModelSection(id: provider.slug, title: provider.name,
                                           entries: entries(models, provider: provider.slug, labels: provider.modelLabels),
                                           note: more ? "Hermes lists \(provider.models.count) of \(provider.name)'s \(provider.totalModels) models." : nil))
        }
        if query.isActive, let picks = providers.first(where: { $0.slug == "openrouter" }) {
            let listed = Set(picks.models)
            let rest = sorted(catalog.filter { !listed.contains($0.id) && query.keeps($0) }, by: .newest)
            if !rest.isEmpty {
                sections.append(LKModelSection(id: "openrouter more", title: "More on OpenRouter", entries: entries(rest, provider: "openrouter")))
            }
        }
        return sections
    }

    private static func entries(_ models: [CatalogModel], provider: String, labels: [String: String]? = nil) -> [LKModelEntry] {
        let names = Dictionary(grouping: models) { $0.name ?? $0.id }
        return models.map { model in
            LKModelEntry(model: model, provider: provider, label: labels?[model.id],
                         showsId: model.name != nil && (names[model.name ?? ""]?.count ?? 0) > 1)
        }
    }

    /// Fast, low-cost models for calls: "flash", "mini", "haiku", "fast" in the name, cheapest first.
    static func quickPicks(_ models: [CatalogModel]) -> [CatalogModel] {
        let words = ["flash", "haiku", "mini", "fast", "lite", "instant"]
        return models.filter { m in words.contains { (m.id + " " + (m.name ?? "")).lowercased().contains($0) } }
            .sorted { ($0.output ?? 99) < ($1.output ?? 99) }
            .prefix(8).map { $0 }
    }
}

// MARK: - The sheet

struct LKModelPickerSheet: View {
    let card: PromptCard
    let actions: LKPromptActions
    var agentName = "this agent"
    @Environment(\.dismiss) private var dismiss
    @State private var query = LKModelQuery()
    @State private var details: [String: [String: CatalogModel]] = [:]   // provider -> model id -> details
    /// OpenRouter's whole catalog (nil: still on its way, or `catalogProblem`).
    @State private var openRouter: [CatalogModel]?
    @State private var catalogProblem: String?
    @State private var sections: [LKModelSection]?
    @State private var expanded: Set<String> = []
    @State private var switching: String?
    @State private var warning: (model: String, provider: String, message: String)?
    @State private var problem: String?
    @State private var toast: LKToast?
    @State private var path: [LKModelRoute] = []
    @State private var pendingScope: String?
    /// The model tapped: asks "This Session Only / Always Use / Advanced… / Cancel".
    @State private var confirming: LKModelChoice?

    private var providers: [PromptCard.ModelProvider] { card.providers ?? [] }

    /// The list is made again when one of these changes.
    private struct Asked: Equatable { let query: LKModelQuery; let details: Int; let catalog: Int }
    private var asked: Asked { Asked(query: query, details: details.count, catalog: openRouter?.count ?? 0) }

    var body: some View {
        // The questions, the loading and the messages are on the stack, not on its first page: they
        // work from OpenRouter's list and a model's own page too.
        NavigationStack(path: $path) {
            list
                .navigationTitle("Choose a Model")
                .navigationSubtitle(agentName)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .navigationDestination(for: LKModelRoute.self) { route in
                    switch route {
                    case .browse:
                        LKOpenRouterBrowser(models: openRouter, problem: catalogProblem,
                                            current: card.currentProvider == "openrouter" ? card.currentModel : nil,
                                            switching: switching, retry: { Task { await loadDetails(of: "openrouter") } },
                                            choose: { ask($0, "openrouter") })
                    case .detail(let model):
                        LKModelDetail(model: model, isCurrent: card.currentProvider == "openrouter" && model.id == card.currentModel, actions: actions,
                                      agentName: agentName,
                                      pick: { scope in pick(model.id, "openrouter", confirmed: false, scope: scope) },
                                      switching: switching)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
        }
        .lkToast($toast)
        .task { await loadDetails() }
        .alert("Switch anyway?", isPresented: Binding(get: { warning != nil }, set: { if !$0 { warning = nil } }),
               presenting: warning) { warning in
            Button("Switch Anyway") { pick(warning.model, warning.provider, confirmed: true, scope: pendingScope) }
            Button("Cancel", role: .cancel) {}
        } message: { warning in
            Text(warning.message)
        }
        .alert("Couldn't Switch", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
        // Tapping a model: use it as it is, or open its advanced settings (hosts, routing).
        // A centred alert (a dialog would float as a popover without a Cancel button).
        .alert(confirming.map { "Use \($0.model.name ?? $0.model.id)?" } ?? "",
               isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
               presenting: confirming) { choice in
            Button("This Session Only") { pick(choice.model.id, choice.provider, confirmed: false, scope: "session") }
            Button("Always Use for \(agentName)") { pick(choice.model.id, choice.provider, confirmed: false, scope: "global") }
            if choice.provider == "openrouter", actions.models != nil {
                Button("Advanced…") { path.append(.detail(choice.model)) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { choice in
            Text(choice.provider == "openrouter"
                 ? "This session only, or saved as \(agentName)'s model from now on (other agents keep theirs). Advanced lets you choose which companies host it, and whether they may train on your data."
                 : "This session only, or saved as \(agentName)'s model from now on (other agents keep theirs).")
        }
    }

    // MARK: The page

    private var list: some View {
        VStack(spacing: 0) {
            LKSearchField("Search models", text: $query.search)
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.bottom, LK.Spacing.xs)
            LKModelFilterBar(filters: $query.filters, models: details.values.flatMap(\.values) + (openRouter ?? []))
            LKPage(spacing: LK.Spacing.sm) {
                if !query.isActive { inUse }
                if let sections {
                    if sections.isEmpty && query.isActive {
                        LKModelsNotFound(query: query)
                    }
                    ForEach(sections) { section in
                        LKSectionTitle(section.title, count: section.entries.isEmpty ? nil : section.entries.count)
                        if section.id == "openrouter", actions.models != nil, !query.isActive {
                            browseCard
                            if !section.entries.isEmpty { LKDayHeader("Hermes' Picks") }
                        }
                        LKModelSectionRows(section: section, all: query.isSearching || sections.count == 1, expanded: $expanded) { entry in
                            LKModelRow(entry, isCurrent: entry.provider == card.currentProvider && entry.model.id == card.currentModel,
                                       busy: switching == entry.model.id) { ask(entry.model, entry.provider) }
                        }
                    }
                    if !sections.isEmpty, !details.isEmpty { LKSectionNote(LKModelText.legend).padding(.top, LK.Spacing.sm) }
                }
            }
        }
        .background(LK.Canvas.page.ignoresSafeArea())
        .task(id: asked) {
            let (providers, details, catalog, query) = (providers, details, openRouter ?? [], query)
            let (model, provider) = (card.currentModel, card.currentProvider)
            let made = await Task.detached(priority: .userInitiated) {
                LKModelList.picker(providers, details: details, catalog: catalog, currentModel: model, currentProvider: provider, query)
            }.value
            if !Task.isCancelled { sections = made }
        }
    }

    @ViewBuilder
    private var inUse: some View {
        if let id = card.currentModel, !id.isEmpty {
            let slug = card.currentProvider ?? ""
            let model = details[slug]?[id] ?? CatalogModel(id: id)
            LKModelInUseCard(model: model, from: providers.first { $0.slug == slug }?.name ?? card.currentProvider,
                             busy: switching == id, pick: { ask(model, slug) },
                             advanced: slug == "openrouter" && actions.models != nil ? { open(.detail(model)) } : nil)
        }
    }

    private var browseCard: some View {
        LKModelBrowseCard(count: openRouter?.count) { open(.browse) }
    }

    private func open(_ route: LKModelRoute) {
        LKKeyboard.dismiss()
        path.append(route)
    }

    private func ask(_ model: CatalogModel, _ provider: String) {
        guard switching == nil else { return }
        LKKeyboard.dismiss()
        confirming = LKModelChoice(model: model, provider: provider)
    }

    // MARK: Asking and switching

    /// Prices and abilities for every listed model, and OpenRouter's full catalog; each shows as it comes.
    private func loadDetails() async {
        guard actions.models != nil else { return }
        let loads = providers.map { provider in Task { await loadDetails(of: provider.slug) } }
        var missing = false
        for load in loads where await !load.value { missing = true }
        if missing { toast = LKToast(text: "Some prices didn't load. You can still choose a model.") }
    }

    @discardableResult
    private func loadDetails(of slug: String) async -> Bool {
        guard let source = actions.models, let provider = providers.first(where: { $0.slug == slug }) else { return false }
        if slug == "openrouter" { catalogProblem = nil }
        do {
            let models = try await source.catalog(slug, provider.models)
            if slug == "openrouter" {
                guard !models.isEmpty else {
                    catalogProblem = "OpenRouter didn't answer. Try again in a moment."
                    return false
                }
                openRouter = models
            }
            details[slug] = Dictionary(models.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            return true
        } catch {
            if slug == "openrouter" { catalogProblem = error.localizedDescription }
            return false
        }
    }

    private func pick(_ model: String, _ provider: String, confirmed: Bool, scope: String? = nil) {
        guard switching == nil else { return }
        switching = model
        Task {
            do {
                let (status, message) = try await actions.pickModel(model, provider, confirmed, scope)
                switching = nil
                switch status {
                case "needs_confirmation":
                    pendingScope = scope
                    warning = (model, provider, message ?? "Hermes flagged this model.")
                case "failed":
                    problem = "Hermes couldn't switch to this model. Close this list and open it again."
                case "expired", "closed":
                    problem = "This list is out of date. Close it and open it again."
                default:
                    dismiss()
                }
            } catch {
                switching = nil
                problem = error.localizedDescription
            }
        }
    }
}

// MARK: - The Model button's sheet

/// The Model button: asks Hermes for its model list (a moment), then shows the picker.
/// Nothing appears in the chat. Put away without choosing, the host is told, so nothing is
/// left waiting (docs/model-picker.md).
struct LKModelButtonSheet: View {
    var agentName = "this agent"
    /// Asks Hermes for the list (its /model, without a chat line).
    let open: () async throws -> PromptCard
    let actions: (PromptCard) -> LKPromptActions
    /// The list was put away without choosing.
    let cancel: (PromptCard) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var card: PromptCard?
    @State private var failure: String?
    @State private var attempt = 0
    /// A model was chosen: the host already closed the list.
    @State private var chose = false

    var body: some View {
        // One view that stays from opening to closing, so "put away" is only said when it is.
        ZStack {
            if let card {
                LKModelPickerSheet(card: card, actions: tracked(actions(card)), agentName: agentName)
            } else {
                loading
            }
        }
        .task(id: attempt) { await load() }
        .onDisappear {
            if let card, !chose {
                Task { await cancel(card) }
            }
        }
    }

    private var loading: some View {
        NavigationStack {
            LKPage {
                if let failure {
                    LKEmpty.failed("Couldn't Open the Model List", failure) {
                        self.failure = nil
                        attempt += 1
                    }
                } else {
                    LKLoading("Getting \(agentName)'s models…")
                }
            }
            .navigationTitle("Choose a Model")
            .navigationSubtitle(agentName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func load() async {
        guard card == nil else { return }
        do {
            let opened = try await open()
            if Task.isCancelled {
                await cancel(opened)  // put away while it was loading
                return
            }
            card = opened
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    /// Notes when a model was chosen, so putting the sheet away then doesn't cancel anything.
    private func tracked(_ base: LKPromptActions) -> LKPromptActions {
        var tracked = base
        let pick = base.pickModel
        tracked.pickModel = { model, provider, confirmed, scope in
            let result = try await pick(model, provider, confirmed, scope)
            if result.0 != "needs_confirmation" { chose = true }
            return result
        }
        return tracked
    }
}

enum LKModelRoute: Hashable {
    case browse
    case detail(CatalogModel)
}

struct LKModelChoice: Equatable {
    let model: CatalogModel
    let provider: String
}

// MARK: - One model

/// A model as a card: its name, what it costs, what it can do, and Use (or In Use).
struct LKModelRow: View {
    let model: CatalogModel
    var label: String?
    var showsId = false
    var showsMaker = false
    let isCurrent: Bool
    let busy: Bool
    let pick: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ entry: LKModelEntry, showsMaker: Bool = false, isCurrent: Bool, busy: Bool, pick: @escaping () -> Void) {
        self.model = entry.model
        self.label = entry.label
        self.showsId = entry.showsId
        self.showsMaker = showsMaker
        self.isCurrent = isCurrent
        self.busy = busy
        self.pick = pick
    }

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: LK.Spacing.xs))
            : AnyLayout(HStackLayout(alignment: .center, spacing: LK.Spacing.md))
        Button(action: pick) {
            layout {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.name ?? model.id)
                        .font(LK.Typography.headline)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    if showsId {
                        Text(model.id).font(LK.Typography.caption.monospaced()).foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                    LKModelFacts(model: model, label: label, maker: showsMaker ? model.maker_name : nil)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if busy {
                    ProgressView().frame(minWidth: 44, minHeight: 44)
                } else if isCurrent {
                    LKTag("In Use", symbol: "checkmark", tint: LK.Palette.success)
                } else {
                    LKPillLabel("Use")
                }
            }
            .lkSoftCard()
        }
        .buttonStyle(.lkPressable)
        .disabled(busy)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
    }
}

/// "$3.00 in · $15 out", and small tags: "200K context", "Reasoning", "Reads Images".
struct LKModelFacts: View {
    let model: CatalogModel
    var label: String?
    var maker: String?

    var body: some View {
        // "$15 out" stays together when the line wraps.
        let price = model.free == true ? "Free" : LKModelText.prices(input: model.input, output: model.output)?
            .replacingOccurrences(of: " in", with: "\u{a0}in").replacingOccurrences(of: " out", with: "\u{a0}out")
        let line = [maker, price].compactMap { $0 }.joined(separator: " · ")
        let tags = LKModelText.tags(model, label: label)
        if !line.isEmpty {
            Text(line).font(LK.Typography.subheadline).monospacedDigit().foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
        }
        if !tags.isEmpty {
            LKFlow(spacing: 6, lineSpacing: 4) {
                ForEach(tags, id: \.self) { LKTag($0) }
            }
        }
    }
}

/// The model in use, first and big; tap to choose how long it stays.
struct LKModelInUseCard: View {
    var title = "In Use Now"
    let model: CatalogModel
    let from: String?
    var busy = false
    var pick: (() -> Void)?
    /// Its hosts and privacy (OpenRouter).
    var advanced: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            if let pick {
                Button(action: pick) { words }
                    .buttonStyle(.lkPressable)
                    .disabled(busy)
                    .accessibilityHint("Choose whether it stays for this session or always")
            } else {
                words.accessibilityElement(children: .combine)
            }
            if let advanced {
                LKPillButton("Hosts and Privacy", systemImage: "slider.horizontal.3", action: advanced)
            }
        }
        .lkSoftCard(padding: 16, tint: LK.Palette.accent)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(LK.Palette.accent).accessibilityHidden(true)
                Text(title).foregroundStyle(.secondary)
                if busy { ProgressView().controlSize(.small) }
            }
            .font(LK.Typography.subheadline.weight(.semibold))
            Text(model.name ?? model.id).font(LK.Typography.title).foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
            LKModelFacts(model: model, maker: from)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// "All 412 OpenRouter Models ›"
struct LKModelBrowseCard: View {
    let count: Int?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: LK.Spacing.md) {
                Image(systemName: "square.grid.2x2.fill").foregroundStyle(LK.Palette.accent).accessibilityHidden(true)
                Text(count.map { "All \($0) OpenRouter Models" } ?? "All OpenRouter Models")
                    .font(LK.Typography.headline).foregroundStyle(.primary).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .frame(minHeight: 28)
            .lkSoftCard()
        }
        .buttonStyle(.lkPressable)
    }
}

/// A section's models, the first few, with the rest a tap away.
struct LKModelSectionRows<Row: View>: View {
    let section: LKModelSection
    /// Everything (searching, or it's the only section).
    let all: Bool
    @Binding var expanded: Set<String>
    @ViewBuilder let row: (LKModelEntry) -> Row

    var body: some View {
        let open = expanded.contains(section.id)
        let shown = section.shown(all: all || open)
        ForEach(shown) { row($0) }
        if shown.count < section.entries.count {
            LKPillButton("Show All \(section.entries.count)", systemImage: "chevron.down") { expanded.insert(section.id) }
                .accessibilityLabel("Show all \(section.entries.count) from \(section.title)")
        } else if open, !all {
            LKPillButton("Show Fewer", systemImage: "chevron.up") { expanded.remove(section.id) }
                .accessibilityLabel("Show fewer from \(section.title)")
        }
        if let note = section.note { LKSectionNote(note) }
    }
}

/// "Free", "Reasoning", "Reads Images": tap to show only those. Only the ones some model has.
struct LKModelFilterBar<Leading: View>: View {
    @Binding var filters: Set<LKModelFilter>
    let models: [CatalogModel]
    @ViewBuilder let leading: Leading

    init(filters: Binding<Set<LKModelFilter>>, models: [CatalogModel], @ViewBuilder leading: () -> Leading = { EmptyView() }) {
        self._filters = filters
        self.models = models
        self.leading = leading()
    }

    var body: some View {
        let offered = LKModelFilter.allCases.filter { filter in filters.contains(filter) || models.contains(where: filter.keeps) }
        if !offered.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    leading
                    ForEach(offered) { filter in
                        LKChip(symbol: filter.symbol, title: filter.rawValue, selected: filters.contains(filter)) {
                            filters.formSymmetricDifference([filter])
                        }
                        .accessibilityHint(filters.contains(filter) ? "Shows every model" : "Shows only these")
                    }
                }
                .padding(.horizontal, LK.Spacing.lg)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .sensoryFeedback(.selection, trigger: filters)
        }
    }
}

struct LKModelsNotFound: View {
    let query: LKModelQuery

    var body: some View {
        LKEmpty(query.isSearching ? "No models with “\(query.search.trimmingCharacters(in: .whitespacesAndNewlines))”" : "No Models Like That",
                query.filters.isEmpty ? "Try part of the name, or who makes it." : "Try it without one of the filters above.",
                symbol: "magnifyingglass")
    }
}

// MARK: - OpenRouter's whole catalog

struct LKOpenRouterBrowser: View {
    /// nil: still on its way, or `problem`.
    let models: [CatalogModel]?
    var problem: String?
    let current: String?
    let switching: String?
    var retry: () -> Void = {}
    let choose: (CatalogModel) -> Void
    @State private var query = LKModelQuery()
    @State private var sort: LKModelSort = .maker
    @State private var sections: [LKModelSection]?
    @State private var expanded: Set<String> = []

    private struct Asked: Equatable { let query: LKModelQuery; let sort: LKModelSort; let models: Int }

    var body: some View {
        VStack(spacing: 0) {
            if let models {
                LKSearchField("Search \(models.count) models", text: $query.search)
                    .padding(.horizontal, LK.Spacing.lg)
                    .padding(.bottom, LK.Spacing.xs)
                LKModelFilterBar(filters: $query.filters, models: models) { sortMenu }
            }
            LKPage(spacing: LK.Spacing.sm) {
                if models == nil, let problem {
                    LKEmpty.failed("OpenRouter's List Didn't Load", problem, retry: retry)
                } else if let sections, models != nil {
                    if sections.isEmpty { LKModelsNotFound(query: query) }
                    ForEach(sections) { section in
                        LKSectionTitle(section.title, count: section.entries.count)
                        LKModelSectionRows(section: section, all: query.isSearching || sort != .maker, expanded: $expanded) { entry in
                            LKModelRow(entry, showsMaker: sort != .maker, isCurrent: entry.model.id == current,
                                       busy: switching == entry.model.id) {
                                LKKeyboard.dismiss()
                                choose(entry.model)
                            }
                        }
                    }
                    if !sections.isEmpty { LKSectionNote(LKModelText.legend).padding(.top, LK.Spacing.sm) }
                } else {
                    LKLoading("Loading OpenRouter's models…")
                }
            }
            .id(sort)  // another order starts at its top
        }
        .background(LK.Canvas.page.ignoresSafeArea())
        .navigationTitle("OpenRouter")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: Asked(query: query, sort: sort, models: models?.count ?? 0)) {
            guard let models else { return }
            let (query, sort) = (query, sort)
            // Off the main thread, so typing stays smooth with hundreds of models.
            let made = await Task.detached(priority: .userInitiated) { LKModelList.catalog(models, query, by: sort) }.value
            if !Task.isCancelled { sections = made }
        }
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort", selection: $sort) {
                ForEach(LKModelSort.allCases) { Text($0.rawValue).tag($0) }
            }
        } label: {
            LKPillLabel(sort.rawValue, systemImage: "arrow.up.arrow.down")
        }
        .accessibilityLabel("Sort: \(sort.rawValue)")
    }
}

// MARK: - A model's hosts and routing ("Advanced")

struct LKModelDetail: View {
    let model: CatalogModel
    let isCurrent: Bool
    let actions: LKPromptActions
    var agentName = "this agent"
    let pick: (_ scope: String) -> Void
    let switching: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// nil: on their way, or `failure`.
    @State private var hosts: [ModelHost]?
    @State private var mode = "balanced"
    @State private var chosen: [String] = []
    @State private var noTraining = false
    @State private var saved = RoutingChoice(mode: "balanced")
    @State private var failure: String?
    @State private var problem: String?
    @State private var saving = false
    @State private var confirming = false
    @State private var toast: LKToast?

    static let modes: [(value: String, title: String, detail: String)] = [
        ("balanced", "Balanced", "OpenRouter's default: price and speed together."),
        ("cheapest", "Cheapest", "Always the lowest price."),
        ("fastest", "Fastest", "The host with the highest speed right now."),
        ("one", "One Host", "Only the host you pick below."),
        ("prefer", "Prefer These", "Try the hosts you pick, in your order, then others."),
        ("only", "Only These", "Only the hosts you pick; fails if none are available."),
    ]

    private var picksHosts: Bool { mode == "one" || mode == "only" || mode == "prefer" }
    private var savedNoTraining: Bool { saved.no_training ?? false }
    private var changed: Bool {
        hosts != nil && (mode != saved.mode || (picksHosts && chosen != saved.hosts) || noTraining != savedNoTraining)
    }

    var body: some View {
        LKPage {
            LKModelHeader(model: model, isCurrent: isCurrent, busy: switching == model.id, agentName: agentName, use: pick)
            if let hosts {
                routing
                hostList(hosts)
            } else if let failure {
                LKEmpty.failed("Couldn't Load the Hosts", failure) {
                    self.failure = nil
                    Task { await load() }
                }
            } else {
                LKLoading("Asking OpenRouter who runs it…")
            }
        }
        // Pinned at the bottom, so it's at hand after picking hosts further down.
        .lkBottomBar {
            if changed {
                LKPrimaryButton(saving ? "Saving…" : "Save Routing") { confirming = true }
                    .disabled(saving || (picksHosts && chosen.isEmpty))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.snap), value: changed)
        // Unsaved choices aren't lost to an accidental swipe down.
        .interactiveDismissDisabled(changed)
        .onChange(of: mode) { _, newMode in
            if newMode == saved.mode {
                chosen = saved.hosts
            } else if newMode == "one" {
                chosen = Array(chosen.prefix(1))
            } else {
                chosen = []
            }
        }
        .sensoryFeedback(.selection, trigger: mode)
        .sensoryFeedback(.selection, trigger: chosen)
        .navigationTitle(model.maker_name ?? "Model")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { if hosts == nil { await load() } }
        .lkToast($toast)
        .alert("Save routing for this model?", isPresented: $confirming) {
            Button("Save") { save() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This changes your Hermes settings for \(model.name ?? model.id) (this agent only). A backup is kept, so it can be undone.")
        }
        .alert("Couldn't Save", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    // MARK: Which hosts OpenRouter uses

    @ViewBuilder
    private var routing: some View {
        LKSectionTitle("Who Runs It")
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Text("OpenRouter sends your messages to one of the companies below, its hosts. How should it choose?")
                .font(LK.Typography.subheadline).foregroundStyle(.secondary)
            LKFlow(spacing: 6, lineSpacing: 0) {
                ForEach(Self.modes, id: \.value) { choice in
                    LKChip(title: choice.title, fill: LK.Canvas.page, selected: mode == choice.value) { mode = choice.value }
                }
                if saved.mode == "custom" {
                    LKChip(title: "Custom", fill: LK.Canvas.page, selected: mode == "custom") { mode = "custom" }
                }
            }
            Text(Self.modes.first { $0.value == mode }?.detail ?? "Set by hand in Hermes' config.")
                .font(LK.Typography.body.weight(.medium))
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)  // "OpenRouter" stays whole
                .fixedSize(horizontal: false, vertical: true)
        }
        .lkSoftCard(padding: 16)
        LKRowsCard {
            LKToggleRow("No Training on My Data", "hand.raised",
                        words: "OpenRouter skips hosts that store or train on your prompts. Its public data doesn't say which ones, so all of them still show below.",
                        isOn: $noTraining)
        }
        LKSectionNote("Saved for this agent in your Hermes settings and used from its next message. A backup of the settings is kept first.")
    }

    // MARK: The hosts

    @ViewBuilder
    private func hostList(_ hosts: [ModelHost]) -> some View {
        LKSectionTitle("Hosts", count: hosts.isEmpty ? nil : hosts.count)
        if hosts.isEmpty {
            Text("OpenRouter lists no hosts for this model.").font(LK.Typography.subheadline).foregroundStyle(.secondary)
                .lkSoftCard(padding: 16)
        } else {
            LKSectionNote(LKModelText.hostHint(mode))
            LKRowsCard {
                ForEach(hosts) { hostRow($0) }
            }
            if hosts.contains(where: { $0.quantization != nil }) {
                LKSectionNote("Tags like FP8 or INT4 say how compactly a host runs the model. Higher numbers stay closer to the original.")
            }
        }
    }

    private func hostRow(_ host: ModelHost) -> some View {
        let position = chosen.firstIndex(of: host.tag)
        return HStack(spacing: LK.Spacing.xs) {
            if picksHosts {
                Button { choose(host) } label: { hostWords(host, position: position) }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(position == nil ? [] : .isSelected)
            } else {
                hostWords(host, position: nil).accessibilityElement(children: .combine)
            }
            if host.privacy_url != nil || host.terms_url != nil {
                Menu { links(host) } label: {
                    Image(systemName: "ellipsis").foregroundStyle(.secondary)
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // leaves the words room
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("\(host.name)'s privacy policy and terms")
            }
        }
        .contentShape(Rectangle())
        .contextMenu { links(host) }
    }

    private func hostWords(_ host: ModelHost, position: Int?) -> some View {
        HStack(spacing: LK.Spacing.md) {
            if picksHosts { mark(position) }
            VStack(alignment: .leading, spacing: 3) {
                LKFlow(spacing: 6, lineSpacing: 4) {
                    Text([Self.flag(host.country), host.name].compactMap { $0 }.joined(separator: " "))
                        .font(LK.Typography.headline).foregroundStyle(.primary)
                    // Same company, different setups ("wafer/us", "inference-net/fp8"): tell them apart.
                    ForEach(Self.variant(of: host), id: \.self) { LKTag($0) }
                    if let discount = host.discount, discount > 0 { LKTag("\(Int((discount * 100).rounded()))% Off", tint: LK.Palette.success) }
                }
                if let prices = LKModelText.prices(input: host.input, output: host.output) {
                    Text(prices).font(LK.Typography.subheadline).monospacedDigit().foregroundStyle(.primary)
                }
                let facts = LKModelText.hostFacts(host)
                if !facts.isEmpty { Text(facts).font(LK.Typography.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // names stay whole
        .padding(.vertical, 10)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }

    /// Its place in your order, or whether it's picked.
    @ViewBuilder
    private func mark(_ position: Int?) -> some View {
        if mode == "prefer", let position {
            Text("\(position + 1)")
                .font(LK.Typography.captionStrong)
                .foregroundStyle(LK.Palette.onAccent)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
                .frame(width: 24, height: 24)
                .background(LK.Palette.accent, in: Circle())
        } else {
            Image(systemName: position == nil ? "circle" : "checkmark.circle.fill").font(.title3)
                .foregroundStyle(position == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(LK.Palette.accent))
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .frame(minWidth: 24)
        }
    }

    @ViewBuilder
    private func links(_ host: ModelHost) -> some View {
        if let url = host.privacy_url.flatMap(URL.init(string:)) { Link("Privacy Policy", destination: url) }
        if let url = host.terms_url.flatMap(URL.init(string:)) { Link("Terms of Service", destination: url) }
    }

    private func choose(_ host: ModelHost) {
        if mode == "one" {
            chosen = [host.tag]
        } else if let position = chosen.firstIndex(of: host.tag) {
            chosen.remove(at: position)
        } else {
            chosen.append(host.tag)
        }
    }

    /// "wafer/us" + mxfp4 -> ["US", "MXFP4"]; "deepinfra/fp8/flex" -> ["FP8", "FLEX"].
    static func variant(of host: ModelHost) -> [String] {
        // The country is already shown as a flag.
        var parts = host.tag.split(separator: "/").dropFirst().map { $0.uppercased() }
            .filter { $0 != host.country?.uppercased() }
        if let quant = host.quantization?.uppercased(), !parts.contains(quant) { parts.append(quant) }
        return parts
    }

    /// "US" -> 🇺🇸
    static func flag(_ country: String?) -> String? {
        guard let code = country?.uppercased(), code.count == 2,
              code.unicodeScalars.allSatisfy({ ("A"..."Z").contains($0) }) else { return nil }
        return String(String.UnicodeScalarView(code.unicodeScalars.compactMap { UnicodeScalar(127_397 + $0.value) }))
    }

    private func load() async {
        guard let source = actions.models else { return }
        do {
            let result = try await source.hosts(model.id)
            saved = result.routing
            mode = result.routing.mode
            chosen = result.routing.hosts
            noTraining = result.routing.no_training ?? false
            hosts = result.hosts
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func save() {
        guard let source = actions.models else { return }
        saving = true
        Task {
            do {
                let result = try await source.setRouting(model.id, mode, picksHosts ? chosen : [], noTraining)
                saved = result
                chosen = result.hosts
                noTraining = result.no_training ?? false
                toast = LKToast(text: result.backup == nil ? "Already set" : "Saved. Used from the next message.")
            } catch {
                problem = error.localizedDescription
            }
            saving = false
        }
    }
}

/// The model at the top of its page: its name, price and context big, what it can do, and Use This Model.
struct LKModelHeader: View {
    let model: CatalogModel
    let isCurrent: Bool
    let busy: Bool
    var agentName = "this agent"
    let use: (_ scope: String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            VStack(alignment: .leading, spacing: 4) {
                if isCurrent { LKTag("In Use", symbol: "checkmark", tint: LK.Palette.success) }
                Text(model.name ?? model.id)
                    .font(LK.Typography.largeTitle)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text([model.maker_name, model.id].compactMap { $0 }.joined(separator: " · "))
                    .font(LK.Typography.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 4)

            LKStatGrid(columns: 3) {
                LKStatTile("arrow.down.left", tint: KanbanBoard.ocean,
                           value: model.free == true ? "Free" : LKModelText.price(model.input) ?? "—", title: "Price In")
                LKStatTile("arrow.up.right", tint: KanbanBoard.sand,
                           value: model.free == true ? "Free" : LKModelText.price(model.output) ?? "—", title: "Price Out")
                LKStatTile("text.alignleft", tint: KanbanBoard.plum,
                           value: LKModelText.context(model.context) ?? "—", title: "Context")
            }
            LKSectionNote(LKModelText.explained(model))

            LKFlow(spacing: 6, lineSpacing: 6) {
                LKTag("Uses Tools", symbol: "wrench.and.screwdriver", tint: LK.Palette.accent)
                if model.reasoning == true { LKTag("Reasoning", symbol: "brain", tint: LK.Palette.accent) }
                if model.vision == true { LKTag("Reads Images", symbol: "eye", tint: LK.Palette.accent) }
            }
            .padding(.horizontal, 4)

            if !isCurrent {  // the tag already says so for the model in use
                Menu {
                    Button("This Session Only", systemImage: "bubble.left") { use("session") }
                    Button("Always Use for \(agentName)", systemImage: "star") { use("global") }
                } label: {
                    // Drawn here: a menu doesn't take the filled button styles.
                    HStack(spacing: LK.Spacing.sm) {
                        if busy { ProgressView().tint(LK.Palette.onAccent) }
                        Text("Use This Model")
                        Image(systemName: "chevron.down").font(.caption.weight(.bold))
                    }
                    .font(LK.Typography.headline)
                    .foregroundStyle(LK.Palette.onAccent)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(LK.Palette.accent.opacity(busy ? 0.6 : 1), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.lkPressable)
                .disabled(busy)
            }
        }
        .padding(.top, LK.Spacing.sm)
        .accessibilityElement(children: .contain)
    }
}

#Preview("Model header") {
    LKPage {
        LKModelHeader(model: CatalogModel(id: "deepseek/deepseek-v4.1-flash-1017", name: "DeepSeek V4.1 Flash 1017",
                                          maker: "deepseek", maker_name: "DeepSeek", context: 1_048_576, input: 0.006,
                                          output: 0.5, free: false, reasoning: true, vision: true),
                      isCurrent: false, busy: false, use: { _ in })
    }
    .preferredColorScheme(.dark)
}
