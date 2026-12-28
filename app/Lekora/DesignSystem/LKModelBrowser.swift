import SwiftUI

// The model picker's sheet (docs/model-picker.md): every model Hermes can switch to, with
// prices and abilities; the whole tool-capable catalog of OpenRouter and of AIML API to
// browse; and per model, the companies running it and which of them may be used.

/// A provider whose whole list can be browsed, with each model's companies to choose from.
public enum LKCatalogProvider: String, Hashable, Sendable {
    case openRouter = "openrouter", aiml = "aimlapi"
    var name: String { self == .aiml ? "AIML API" : "OpenRouter" }
    /// What `models.hosts` and `models.routing.set` say (nothing for OpenRouter, as before AIML API).
    var sent: String? { self == .openRouter ? nil : rawValue }
}

/// Where the picker gets details beyond Hermes' own list.
public struct LKModelSource {
    public var catalog: (_ provider: String, _ models: [String]) async throws -> CatalogResult
    public var hosts: (_ model: String, _ provider: LKCatalogProvider) async throws -> HostsResult
    public var setRouting: (_ model: String, _ provider: LKCatalogProvider, _ mode: String, _ hosts: [String],
                            _ noTraining: Bool, _ sort: String?) async throws -> RoutingChoice

    public init(catalog: @escaping (String, [String]) async throws -> CatalogResult,
                hosts: @escaping (String, LKCatalogProvider) async throws -> HostsResult,
                setRouting: @escaping (String, LKCatalogProvider, String, [String], Bool, String?) async throws -> RoutingChoice) {
        self.catalog = catalog
        self.hosts = hosts
        self.setRouting = setRouting
    }
}

// MARK: - Formatting

public enum LKModelText {
    /// Why something didn't load or save, in plain words: never "NSURLErrorDomain error -1001", nor "the host"
    /// where hosts are the companies running a model.
    static func problem(_ error: Error) -> String {
        guard error is LocalizedError else {
            return "Something went wrong between this iPhone and your Hermes instance. Try again in a moment."
        }
        return LKMcpText.problem(error)
    }

    /// "$15" "$12.50" "$3.00" "$0.50" "$0.05" "$0.038" "$0.006" "Free"
    public static func price(_ value: Double?) -> String? {
        guard let value else { return nil }
        if value == 0 { return "Free" }
        if value >= 10 {  // cents only when there are some
            let text = String(format: "$%.2f", value)
            return text.hasSuffix(".00") ? String(text.dropLast(3)) : text
        }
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

    /// Tokens as words, for people: 262144 -> "about 195,000 words" (three quarters of a word each).
    static func words(_ tokens: Int?) -> String? {
        guard let tokens, tokens > 0 else { return nil }
        // Millions as they're shown: "1M" is 750,000 words here too.
        let shown = tokens >= 1_000_000 ? (Double(tokens) / 100_000).rounded() * 100_000 : Double(tokens)
        let words = shown * 0.75
        let step: Double = words >= 10_000 ? 5_000 : 500
        return "about \(Int(max((words / step).rounded(), 1) * step).formatted(.number.locale(Locale(identifier: "en_US")))) words"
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
        if let words = words(model.max_output) { parts.append("It can write up to \(words) in one reply.") }
        return parts.isEmpty ? "Its price and context aren't known." : parts.joined(separator: " ")
    }

    /// What AIML API says a model can do, or comes with, in plain words. On the model's page only:
    /// on cards they crowd out the rest.
    static func extras(_ model: CatalogModel) -> [(text: String, symbol: String)] {
        var extras: [(text: String, symbol: String)] = []
        if model.files == true { extras.append(("Reads Files", "doc")) }
        if model.web_search == true { extras.append(("Searches the Web", "globe")) }
        if model.audio == true { extras.append(("Hears Audio", "waveform")) }
        if model.zdr == true { extras.append(("AIML: Doesn't Keep Your Data", "lock.shield")) }
        return extras
    }

    /// "55% Off"
    static func off(_ discount: Double?) -> String? {
        guard let discount, discount > 0 else { return nil }
        return "\(Int((discount * 100).rounded()))% Off"
    }

    /// "1M context", "Reasoning", "Reads Images", and Hermes' own label when it says more than the price does.
    static func tags(_ model: CatalogModel, label: String? = nil) -> [String] {
        var tags: [String] = []
        if let label, !label.isEmpty, !(label.lowercased() == "free" && model.free == true) { tags.append(label) }
        if let context = context(model.context) { tags.append("\(context) context") }
        if model.reasoning == true { tags.append("Reasoning") }
        if model.vision == true { tags.append("Reads Images") }
        if let off = off(model.discount) { tags.append(off) }
        return tags
    }

    /// "99.7% uptime · 131K context"
    static func hostFacts(_ host: ModelHost) -> String {
        [host.uptime.map { String(format: "%.1f%% uptime", $0) }, context(host.context).map { "\($0) context" }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// "Its price is $3.00 in · $15 out, for a million tokens (about 750,000 words)."
    static func priceToAskAbout(_ model: CatalogModel) -> String {
        if model.free == true { return "It's free." }
        guard let prices = prices(input: model.input, output: model.output) else { return "Its price isn't known." }
        return prices == "Free" ? "It's free." : "Its price is \(prices), for a million tokens (about 750,000 words)."
    }

    /// What to do with the hosts, for each way of choosing.
    static func hostHint(_ mode: String, _ provider: LKCatalogProvider = .openRouter) -> String {
        if provider == .aiml {
            return mode == "one" ? "Tap the company to use. AIML's usual one first, then the cheapest."
                : "AIML's usual one first, then the cheapest."
        }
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

    /// `label`: Hermes' own word for it; "Free" there counts too.
    func keeps(_ model: CatalogModel, label: String? = nil) -> Bool {
        switch self {
        case .free: return model.free == true || label?.lowercased() == "free"
        case .reasoning: return model.reasoning == true
        case .vision: return model.vision == true
        }
    }
}

enum LKModelSort: String, CaseIterable, Identifiable, Sendable {
    case maker = "By Maker", popular = "Popular", cheapest = "Cheapest", newest = "Newest", context = "Largest Context"
    var id: String { rawValue }

    /// Popular only where the list says which are.
    static func offered(for models: [CatalogModel]) -> [LKModelSort] {
        allCases.filter { $0 != .popular || models.contains { $0.popular != nil } }
    }
}

/// What's typed and chosen above a list of models.
struct LKModelQuery: Equatable, Sendable {
    var search = ""
    var filters: Set<LKModelFilter> = []

    var isSearching: Bool { !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var isActive: Bool { isSearching || !filters.isEmpty }

    func keeps(_ model: CatalogModel, provider: String? = nil, label: String? = nil) -> Bool {
        filters.allSatisfy { $0.keeps(model, label: label) } && LKModelText.matches(search, in: [model.id, model.name, model.maker_name, provider])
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

/// A list that isn't complete yet: say so, rather than "no models".
enum LKModelGap: Equatable, Sendable {
    case none, loading(String), failed(LKCatalogProvider, String)

    /// `offered`: the providers here with a whole list to come. `loaded`: every provider answered, or failed.
    static func of(_ offered: [LKCatalogProvider], catalogs: [LKCatalogProvider: [CatalogModel]],
                   problems: [LKCatalogProvider: String], loaded: Bool) -> LKModelGap {
        for provider in offered where catalogs[provider] == nil {
            if let problem = problems[provider] { return .failed(provider, problem) }
            if provider == .openRouter || !loaded { return .loading("Still loading \(provider.name)'s list…") }
        }
        return loaded ? .none : .loading("Still loading prices…")
    }
}

enum LKModelList {
    /// OpenRouter runs its ":batch" models only in batches: they can't chat.
    static func canChat(_ id: String) -> Bool { !id.hasSuffix(":batch") }

    static func chatting(_ models: [CatalogModel]) -> [CatalogModel] { models.filter { canChat($0.id) } }

    static func filter(_ models: [CatalogModel], _ query: LKModelQuery) -> [CatalogModel] {
        models.filter { query.keeps($0) }
    }

    static func sorted(_ models: [CatalogModel], by sort: LKModelSort) -> [CatalogModel] {
        func cost(_ model: CatalogModel) -> Double { (model.input ?? .infinity) + (model.output ?? .infinity) }
        switch sort {
        // The ranked ones by rank, then the rest, newest first.
        case .popular: return models.sorted { ($0.popular ?? .max, -($0.created ?? 0)) < ($1.popular ?? .max, -($1.created ?? 0)) }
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

    /// A provider's whole catalog, as asked: by maker, or one list.
    static func catalog(_ models: [CatalogModel], _ query: LKModelQuery, by sort: LKModelSort,
                        provider: LKCatalogProvider = .openRouter) -> [LKModelSection] {
        let found = sorted(filter(chatting(models), query), by: sort)
        guard !found.isEmpty else { return [] }
        let slug = provider.rawValue
        guard sort == .maker else {
            return [LKModelSection(id: sort.rawValue, title: sort.rawValue, entries: entries(found, provider: slug))]
        }
        return byMaker(found).map { LKModelSection(id: $0.name, title: $0.name, entries: entries($0.models, provider: slug)) }
    }

    /// Hermes' list: the current provider first, without the model in use (it's at the top of the page).
    /// Searching or filtering looks in the whole catalogs too, and shows the one in use where it is.
    /// `catalogs`: the providers with a whole list (empty if it didn't load). Without one, AIML API is
    /// a provider like any other (older plugins).
    static func picker(_ providers: [PromptCard.ModelProvider], details: [String: [String: CatalogModel]],
                       catalogs: [LKCatalogProvider: [CatalogModel]],
                       currentModel: String?, currentProvider: String?, _ query: LKModelQuery) -> [LKModelSection] {
        let ordered = providers.filter(\.isCurrent) + providers.filter({ !$0.isCurrent })
        /// OpenRouter, or a provider whose whole list the plugin has.
        func whole(_ slug: String) -> LKCatalogProvider? {
            guard let provider = LKCatalogProvider(rawValue: slug) else { return nil }
            return provider == .openRouter || catalogs[provider] != nil ? provider : nil
        }
        var sections: [LKModelSection] = []
        for provider in ordered {
            // AIML API: only the models that can use tools, which its catalog holds.
            let tools = provider.slug == LKCatalogProvider.aiml.rawValue ? Set((catalogs[.aiml] ?? []).map(\.id)) : []
            let models = provider.models
                .filter { provider.slug != "openrouter" || canChat($0) }
                .filter { tools.isEmpty || tools.contains($0) }
                .filter { query.isActive || !(provider.slug == currentProvider && $0 == currentModel) }
                .map { details[provider.slug]?[$0] ?? CatalogModel(id: $0) }
                .filter { query.keeps($0, provider: provider.name, label: provider.modelLabels?[$0.id]) }
            guard !models.isEmpty || (whole(provider.slug) != nil && !query.isActive) else { continue }
            let more = !query.isActive && whole(provider.slug) == nil && provider.totalModels > provider.models.count
            sections.append(LKModelSection(id: provider.slug, title: provider.name,
                                           entries: entries(models, provider: provider.slug, labels: provider.modelLabels),
                                           note: more ? "Hermes lists \(provider.models.count) of \(provider.name)'s \(provider.totalModels) models." : nil))
        }
        guard query.isActive else { return sections }
        for row in ordered {
            guard let provider = whole(row.slug) else { continue }
            let listed = Set(row.models)
            let rest = sorted(chatting(catalogs[provider] ?? []).filter { !listed.contains($0.id) && query.keeps($0) }, by: .newest)
            if !rest.isEmpty {
                sections.append(LKModelSection(id: "\(row.slug) more", title: "More on \(provider.name)",
                                               entries: entries(rest, provider: row.slug)))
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
        return chatting(models).filter { m in words.contains { (m.id + " " + (m.name ?? "")).lowercased().contains($0) } }
            .sorted { ($0.output ?? 99) < ($1.output ?? 99) }
            .prefix(8).map { $0 }
    }
}

// MARK: - The sheet

/// The list opened only to choose a model for something else (a backup, docs/backup-models.md): the
/// chat's model doesn't change, and nothing is asked of Hermes.
struct LKModelPickOnly {
    let title: String
    /// Why one can't be chosen ("Main", "Added"); nil: it can.
    let taken: (_ model: String, _ provider: String) -> String?
    let pick: (_ model: String, _ provider: String) -> Void
}

struct LKModelPickerSheet: View {
    let card: PromptCard
    let actions: LKPromptActions
    var agentName = "this agent"
    var pickOnly: LKModelPickOnly?
    @Environment(\.dismiss) private var dismiss
    @State private var query = LKModelQuery()
    @State private var details: [String: [String: CatalogModel]] = [:]   // provider -> model id -> details
    /// The whole catalogs that came (not here: still on its way, or in `problems`).
    @State private var catalogs: [LKCatalogProvider: [CatalogModel]] = [:]
    @State private var problems: [LKCatalogProvider: String] = [:]
    /// The plugin only knows the models Hermes lists (before AIML API's catalog).
    @State private var plain: Set<LKCatalogProvider> = []
    /// Every provider's details came, or failed.
    @State private var loaded = false
    @State private var sections: [LKModelSection]?
    @State private var expanded: Set<String> = []
    @State private var switching: String?
    @State private var warning: (model: String, provider: String, message: String)?
    @State private var problem: String?
    @State private var toast: LKToast?
    @State private var path: [LKModelRoute] = []
    @State private var pendingScope: String?
    /// The model tapped: asks "This Chat Only / Always Use / Advanced… / Cancel".
    @State private var confirming: LKModelChoice?
    /// Hermes was asked to switch, and hasn't said it did.
    @State private var asked = false

    private var providers: [PromptCard.ModelProvider] { card.providers ?? [] }

    /// The list is made again when one of these changes.
    private struct Shown: Equatable { let query: LKModelQuery; let details: Int; let catalogs: Int; let problems: Int }
    private var shown: Shown { Shown(query: query, details: details.count, catalogs: catalogs.count, problems: problems.count) }

    private var gap: LKModelGap {
        guard actions.models != nil else { return .none }
        let offered = providers.compactMap { LKCatalogProvider(rawValue: $0.slug) }.filter { !plain.contains($0) }
        return .of(offered, catalogs: catalogs, problems: problems, loaded: loaded)
    }

    /// The catalogs for the list: one that didn't load is there, empty, so it can be opened and tried again.
    private var known: [LKCatalogProvider: [CatalogModel]] {
        var known = catalogs
        for provider in problems.keys where known[provider] == nil { known[provider] = [] }
        return known
    }

    /// Where a model's companies can be chosen: OpenRouter, and AIML API once its catalog came.
    private func advanced(_ slug: String) -> LKCatalogProvider? {
        guard actions.models != nil, let provider = LKCatalogProvider(rawValue: slug) else { return nil }
        return provider == .openRouter || catalogs[provider] != nil ? provider : nil
    }

    var body: some View {
        // The questions, the loading and the messages are on the stack, not on its first page: they
        // work from OpenRouter's list and a model's own page too.
        NavigationStack(path: $path) {
            list
                .navigationTitle(pickOnly?.title ?? "Choose a Model")
                .navigationSubtitle(agentName)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .navigationDestination(for: LKModelRoute.self) { route in
                    switch route {
                    case .browse(let provider):
                        LKCatalogBrowser(provider: provider, models: catalogs[provider], problem: problems[provider],
                                         current: pickOnly == nil && card.currentProvider == provider.rawValue ? card.currentModel : nil,
                                         switching: switching, retry: { Task { await loadDetails(of: provider.rawValue) } },
                                         use: pickOnly == nil ? "Use" : "Add",
                                         taken: { pickOnly?.taken($0, provider.rawValue) },
                                         choose: { ask($0, provider.rawValue) })
                    case .detail(let model, let provider):
                        LKModelDetail(model: model, provider: provider,
                                      isCurrent: card.currentProvider == provider.rawValue && model.id == card.currentModel, actions: actions,
                                      agentName: agentName,
                                      pick: { scope in pick(model.id, provider.rawValue, confirmed: false, scope: scope) },
                                      switching: switching)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: asked ? .confirmationAction : .cancellationAction) {
                        Button(asked ? "Done" : "Cancel") { dismiss() }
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
            Button("This Chat Only") { pick(choice.model.id, choice.provider, confirmed: false, scope: "session") }
            Button("Always Use for \(agentName)") { pick(choice.model.id, choice.provider, confirmed: false, scope: "global") }
            if let provider = advanced(choice.provider) {
                Button("Advanced…") { path.append(.detail(choice.model, provider)) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { choice in
            Text(Self.howLong(agentName, advanced: advanced(choice.provider)))
        }
    }

    // MARK: The page

    private var list: some View {
        VStack(spacing: 0) {
            LKSearchField("Search models", text: $query.search)
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.bottom, LK.Spacing.xs)
            LKModelFilterBar(filters: $query.filters, models: details.values.flatMap(\.values) + catalogs.values.flatMap { $0 },
                             labels: providers.flatMap { ($0.modelLabels ?? [:]).values })
            LKPage(spacing: LK.Spacing.sm) {
                if !query.isActive, pickOnly == nil { inUse }
                if let sections {
                    if sections.isEmpty && query.isActive && gap == .none {
                        LKModelsNotFound(query: query)
                    }
                    ForEach(sections) { section in
                        LKSectionTitle(section.title, count: section.entries.isEmpty ? nil : section.entries.count)
                        if !query.isActive, actions.models != nil, let provider = LKCatalogProvider(rawValue: section.id),
                           provider == .openRouter || known[provider] != nil {
                            LKModelBrowseCard(provider: provider, count: catalogs[provider]?.count) { open(.browse(provider)) }
                            // AIML API's list from Hermes is its most popular first.
                            if !section.entries.isEmpty { LKDayHeader(provider == .aiml ? "Popular" : "Hermes' Picks") }
                        }
                        LKModelSectionRows(section: section, all: query.isSearching || sections.count == 1, expanded: $expanded) { entry in
                            let taken = pickOnly?.taken(entry.model.id, entry.provider)
                            LKModelRow(entry, isCurrent: pickOnly == nil ? entry.provider == card.currentProvider && entry.model.id == card.currentModel : taken != nil,
                                       busy: switching == entry.model.id, use: pickOnly == nil ? "Use" : "Add",
                                       current: taken ?? "In Use") { ask(entry.model, entry.provider) }
                        }
                    }
                    if query.isActive { stillMissing }
                    if !sections.isEmpty, !details.isEmpty { LKSectionNote(LKModelText.legend).padding(.top, LK.Spacing.sm) }
                }
            }
        }
        .background(LK.Canvas.page.ignoresSafeArea())
        .onChange(of: query.isActive) { _, active in
            if active { dropPricesMessage() }
        }
        .task(id: shown) {
            let (providers, details, catalogs, query) = (providers, details, known, query)
            // Choosing only: no card sits above the list, so nothing is left out of it.
            let (model, provider) = pickOnly == nil ? (card.currentModel, card.currentProvider) : (nil, card.currentProvider)
            let made = await Task.detached(priority: .userInitiated) {
                LKModelList.picker(providers, details: details, catalogs: catalogs, currentModel: model, currentProvider: provider, query)
            }.value
            if !Task.isCancelled { sections = made }
        }
    }

    /// What was searched for may still be on its way.
    @ViewBuilder
    private var stillMissing: some View {
        switch gap {
        case .none: EmptyView()
        case .loading(let words): LKLoading(words)
        case .failed(let provider, let reason):
            LKEmpty.failed("\(provider.name)'s List Didn't Load", reason) { Task { await loadDetails(of: provider.rawValue) } }
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // "OpenRouter's" stays whole
        }
    }

    @ViewBuilder
    private var inUse: some View {
        if let id = card.currentModel, !id.isEmpty {
            let slug = card.currentProvider ?? ""
            let model = details[slug]?[id] ?? CatalogModel(id: id)
            LKModelInUseCard(model: model, from: providers.first { $0.slug == slug }?.name ?? card.currentProvider,
                             busy: switching == id, pick: { ask(model, slug) },
                             advancedTitle: slug == "aimlapi" ? "Who Runs It" : "Hosts and Privacy",
                             advanced: advanced(slug).map { provider in { open(.detail(model, provider)) } })
        }
    }

    /// Under "Use …?": what the two choices mean, and what Advanced is for.
    static func howLong(_ agentName: String, advanced: LKCatalogProvider?) -> String {
        let base = "This chat only, until you start a new one, or saved as \(agentName)'s model from now on (other agents keep theirs)."
        switch advanced {
        case .openRouter?: return base + " Advanced lets you choose which companies host it, and whether they may train on your data."
        case .aiml?: return base + " Advanced lets you choose which company runs it."
        case nil: return base
        }
    }

    private func open(_ route: LKModelRoute) {
        LKKeyboard.dismiss()
        dropPricesMessage()
        path.append(route)
    }

    private func ask(_ model: CatalogModel, _ provider: String) {
        guard switching == nil else { return }
        LKKeyboard.dismiss()
        if let pickOnly {
            guard pickOnly.taken(model.id, provider) == nil else { return }
            pickOnly.pick(model.id, provider)
            return dismiss()
        }
        confirming = LKModelChoice(model: model, provider: provider)
    }

    // MARK: Asking and switching

    private static let pricesMissing = "Some prices didn't load. You can still choose a model."

    /// Where the failure itself shows (a search, OpenRouter's list), the message about it goes.
    private func dropPricesMessage() {
        if toast?.text == Self.pricesMissing { toast = nil }
    }

    /// Prices and abilities for every listed model, and OpenRouter's full catalog; each shows as it comes.
    private func loadDetails() async {
        guard actions.models != nil else { return }
        let loads = providers.map { provider in Task { await loadDetails(of: provider.slug) } }
        var missing = false
        for load in loads where await !load.value { missing = true }
        loaded = true
        if missing, !query.isActive, path.isEmpty { toast = LKToast(text: Self.pricesMissing) }
    }

    @discardableResult
    private func loadDetails(of slug: String) async -> Bool {
        guard let source = actions.models, let provider = providers.first(where: { $0.slug == slug }) else { return false }
        let catalog = LKCatalogProvider(rawValue: slug)
        if let catalog { problems[catalog] = nil }
        do {
            let result = try await source.catalog(slug, provider.models)
            var models = result.models
            if let catalog, catalog == .aiml, !result.complete {
                plain.insert(catalog)  // an older plugin: a provider like any other
            } else if let catalog {
                models = LKModelList.chatting(models)
                guard !models.isEmpty else {
                    problems[catalog] = "\(catalog.name) didn't answer. Try again in a moment."
                    return false
                }
                catalogs[catalog] = models
            }
            details[slug] = Dictionary(models.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            return true
        } catch {
            if let catalog { problems[catalog] = LKModelText.problem(error) }
            return false
        }
    }

    /// "switched" is Hermes' own confirmation, for a card in the chat too (`GatewayClient.pickModel`). "chosen"
    /// (older plugins) and "asked" (Hermes took too long) only mean Hermes was asked: it answers in the chat.
    static func onlyAsked(_ status: String) -> Bool { status == "chosen" || status == "asked" }

    private func pick(_ model: String, _ provider: String, confirmed: Bool, scope: String? = nil) {
        guard switching == nil else { return }
        switching = model
        Task {
            do {
                let (status, message) = try await actions.pickModel(model, provider, confirmed, scope)
                if Self.onlyAsked(status) {
                    // Everything stays off meanwhile (`switching`), so it isn't asked twice.
                    asked = true
                    toast = LKToast(text: "Asked Hermes to switch. Its answer shows in the chat.")
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    return dismiss()
                }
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
                problem = LKModelText.problem(error)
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
    var pickOnly: LKModelPickOnly?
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
                LKModelPickerSheet(card: card, actions: tracked(actions(card)), agentName: agentName, pickOnly: pickOnly)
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
            .navigationTitle(pickOnly?.title ?? "Choose a Model")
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
            if !Task.isCancelled { failure = LKModelText.problem(error) }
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
    case browse(LKCatalogProvider)
    case detail(CatalogModel, LKCatalogProvider)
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
    /// The button's word, and the tag on the one that's already chosen.
    let use: String
    let current: String
    let pick: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ entry: LKModelEntry, showsMaker: Bool = false, isCurrent: Bool, busy: Bool, use: String = "Use",
         current: String = "In Use", pick: @escaping () -> Void) {
        self.model = entry.model
        self.label = entry.label
        self.showsId = entry.showsId
        self.showsMaker = showsMaker
        self.isCurrent = isCurrent
        self.busy = busy
        self.use = use
        self.current = current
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
                    LKTag(current, symbol: "checkmark", tint: LK.Palette.success)
                } else {
                    LKPillLabel(use)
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
    var advancedTitle = "Hosts and Privacy"
    /// Its hosts and privacy (OpenRouter), or who runs it (AIML API).
    var advanced: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            if let pick {
                Button(action: pick) { words }
                    .buttonStyle(.lkPressable)
                    .disabled(busy)
                    .accessibilityHint("Choose whether it stays for this chat or always")
            } else {
                words.accessibilityElement(children: .combine)
            }
            if let advanced {
                LKPillButton(advancedTitle, systemImage: "slider.horizontal.3", action: advanced)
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
    var provider: LKCatalogProvider = .openRouter
    let count: Int?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: LK.Spacing.md) {
                Image(systemName: "square.grid.2x2.fill").foregroundStyle(LK.Palette.accent).accessibilityHidden(true)
                Text(count.map { "All \($0) \(provider.name) Models" } ?? "All \(provider.name) Models")
                    .font(LK.Typography.headline).foregroundStyle(.primary).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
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
    /// Hermes' own words for some of them ("Free").
    let labels: [String]
    @ViewBuilder let leading: Leading

    init(filters: Binding<Set<LKModelFilter>>, models: [CatalogModel], labels: [String] = [], @ViewBuilder leading: () -> Leading = { EmptyView() }) {
        self._filters = filters
        self.models = models
        self.labels = labels
        self.leading = leading()
    }

    var body: some View {
        let offered = LKModelFilter.allCases.filter { filter in filters.contains(filter) || models.contains { filter.keeps($0) } || (filter == .free && labels.contains { $0.lowercased() == "free" }) }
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

// MARK: - A provider's whole catalog

struct LKCatalogBrowser: View {
    var provider: LKCatalogProvider = .openRouter
    /// nil: still on its way, or `problem`.
    let models: [CatalogModel]?
    var problem: String?
    let current: String?
    let switching: String?
    var retry: () -> Void = {}
    var use = "Use"
    /// Choosing only (`LKModelPickOnly`): why one can't be chosen.
    var taken: (String) -> String? = { _ in nil }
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
                    LKEmpty.failed("\(provider.name)'s List Didn't Load", problem, retry: retry)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // "OpenRouter's" stays whole
                } else if let sections, models != nil {
                    if sections.isEmpty { LKModelsNotFound(query: query) }
                    ForEach(sections) { section in
                        LKSectionTitle(section.title, count: section.entries.count)
                        LKModelSectionRows(section: section, all: query.isSearching || sort != .maker, expanded: $expanded) { entry in
                            let tag = taken(entry.model.id)
                            LKModelRow(entry, showsMaker: sort != .maker, isCurrent: tag != nil || entry.model.id == current,
                                       busy: switching == entry.model.id, use: use, current: tag ?? "In Use") {
                                LKKeyboard.dismiss()
                                choose(entry.model)
                            }
                        }
                    }
                    if !sections.isEmpty { LKSectionNote(LKModelText.legend).padding(.top, LK.Spacing.sm) }
                } else {
                    LKLoading("Loading \(provider.name)'s models…")
                }
            }
            .id(sort)  // another order starts at its top
        }
        .background(LK.Canvas.page.ignoresSafeArea())
        .navigationTitle(provider.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: Asked(query: query, sort: sort, models: models?.count ?? 0)) {
            guard let models else { return }
            let (query, sort, provider) = (query, sort, provider)
            // Off the main thread, so typing stays smooth with hundreds of models.
            let made = await Task.detached(priority: .userInitiated) { LKModelList.catalog(models, query, by: sort, provider: provider) }.value
            if !Task.isCancelled { sections = made }
        }
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort", selection: $sort) {
                ForEach(LKModelSort.offered(for: models ?? [])) { Text($0.rawValue).tag($0) }
            }
        } label: {
            LKPillLabel(sort.rawValue, systemImage: "arrow.up.arrow.down")
        }
        .accessibilityLabel("Sort: \(sort.rawValue)")
        .accessibilityInputLabels([sort.rawValue, "Sort"])  // Voice Control: the words on it
    }
}

// MARK: - A model's hosts and routing ("Advanced")

/// What's chosen on a model's page, and what's saved in Hermes (pure, tested in ModelBrowserTests).
struct LKRoutingDraft: Equatable {
    /// AIML API's company that is itself a go-between, with choices of its own.
    static let opentree = "opentree"

    let provider: LKCatalogProvider
    private(set) var saved: RoutingChoice
    private(set) var mode: String
    var hosts: [String]
    var noTraining: Bool
    /// How opentree picks: price, throughput, or nil (its default).
    var sort: String?

    init(_ saved: RoutingChoice = RoutingChoice(mode: "balanced"), provider: LKCatalogProvider = .openRouter) {
        self.provider = provider
        self.saved = saved
        mode = saved.mode
        hosts = saved.hosts
        noTraining = saved.no_training ?? false
        sort = saved.sort
    }

    var picksHosts: Bool { mode == "one" || mode == "only" || mode == "prefer" }
    var savedNoTraining: Bool { saved.no_training ?? false }
    var opentreeChosen: Bool { provider == .aiml && mode == "one" && hosts == [Self.opentree] }
    /// What would be saved. On AIML API, No Training and the sort only go with opentree (kept here
    /// meanwhile, for coming back to it).
    var wantedNoTraining: Bool { provider == .openRouter || mode == "custom" || opentreeChosen ? noTraining : false }
    var wantedSort: String? { opentreeChosen || mode == "custom" ? sort : nil }
    var changed: Bool {
        mode != saved.mode || (picksHosts && hosts != saved.hosts) || wantedNoTraining != savedNoTraining || wantedSort != saved.sort
    }
    var canSave: Bool { !picksHosts || !hosts.isEmpty }

    /// opentree is the only company running the model: there's no company to pick, only its choices.
    /// Its defaults need no setting at all.
    mutating func onlyOpentree(sort new: String?, noTraining wanted: Bool) {
        (sort, noTraining) = (new, wanted)
        if new == saved.sort && wanted == savedNoTraining {
            (mode, hosts) = (saved.mode, saved.hosts)
        } else if new == nil && !wanted {
            (mode, hosts) = ("balanced", [])
        } else {
            (mode, hosts) = ("one", [Self.opentree])
        }
    }

    mutating func choose(mode new: String) {
        guard new != mode else { return }
        mode = new
        hosts = new == saved.mode ? saved.hosts : new == "one" ? Array(hosts.prefix(1)) : []
    }

    mutating func tap(host tag: String) {
        if mode == "one" {
            hosts = [tag]
        } else if let position = hosts.firstIndex(of: tag) {
            hosts.remove(at: position)
        } else {
            hosts.append(tag)
        }
    }

    /// Saved or picked hosts that don't run the model any more: shown, so they can be taken out.
    func gone(from offered: [ModelHost]) -> [String] {
        guard picksHosts else { return [] }
        let tags = Set(offered.map(\.tag))
        let ofMode = mode == saved.mode ? saved.hosts : []
        return (ofMode + hosts.filter { !ofMode.contains($0) }).filter { !tags.contains($0) }
    }

    /// Saves it, then goes on with `next`. A save that fails changes nothing and goes nowhere: returns why.
    @MainActor
    static func save(_ draft: Binding<LKRoutingDraft>, of model: String, with source: LKModelSource,
                     then next: (RoutingChoice) -> Void) async -> String? {
        let wanted = draft.wrappedValue
        do {
            let result = try await source.setRouting(model, wanted.provider, wanted.mode, wanted.picksHosts ? wanted.hosts : [],
                                                     wanted.wantedNoTraining, wanted.wantedSort)
            draft.wrappedValue = LKRoutingDraft(result, provider: wanted.provider)  // as Hermes has it now ("Only" one host is "One Host")
            next(result)
            return nil
        } catch {
            // Plugins before 2026-12-24 can't change part of a setting made by hand.
            return wanted.mode == "custom" && error.localizedDescription == "Unknown routing choice"
                ? "This model's routing was set by hand in Hermes. The Lekora plugin on your Hermes instance needs an update to keep it and change only No Training on My Data."
                : LKModelText.problem(error)
        }
    }

    /// Plugins before 2026-12-24 list the paid model's hosts for its ":free" one.
    static func isPaidList(_ hosts: [ModelHost], for id: String) -> Bool {
        id.hasSuffix(":free") && !hosts.isEmpty && !hosts.contains { ($0.input ?? 0) == 0 && ($0.output ?? 0) == 0 }
    }
}

struct LKModelDetail: View {
    let model: CatalogModel
    var provider: LKCatalogProvider = .openRouter
    let isCurrent: Bool
    let actions: LKPromptActions
    var agentName = "this agent"
    let pick: (_ scope: String) -> Void
    let switching: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    /// nil: on their way, or `failure`.
    @State private var hosts: [ModelHost]?
    @State private var draft = LKRoutingDraft()
    @State private var failure: String?
    @State private var problem: String?
    @State private var saving = false
    @State private var confirming = false
    /// Leaving with something unsaved: asks first.
    @State private var leaving: Leaving?
    /// The plugin gave the paid model's hosts.
    @State private var paidList = false
    @State private var toast: LKToast?

    enum Leaving: Equatable { case back, use(scope: String) }

    static let modes: [(value: String, title: String, detail: String)] = [
        ("balanced", "Balanced", "OpenRouter's default: price and speed together."),
        ("cheapest", "Cheapest", "Always the lowest price."),
        ("fastest", "Fastest", "The host with the highest speed right now."),
        ("one", "One Host", "Only the host you pick below."),
        ("prefer", "Prefer These", "Try the hosts you pick, in your order, then others."),
        ("only", "Only These", "Only the hosts you pick; fails if none are available."),
    ]

    static let aimlModes: [(value: String, title: String, detail: String)] = [
        ("balanced", "Automatic", "AIML API picks the company, and switches to another if one is down."),
        ("one", "One Company", "Only the company you pick below. If it's down, there's no switching to another."),
    ]

    static let opentreeSorts: [(value: String?, title: String, detail: String)] = [
        (nil, "Balanced", "It chooses the way it normally does."),
        ("price", "Cheapest", "It goes for the lowest price."),
        ("throughput", "Fastest", "It goes for the highest speed."),
    ]

    /// One company runs it, and the setting can't mean anything else: no choosing, just who it is.
    static func onlyCompany(_ hosts: [ModelHost], _ saved: RoutingChoice) -> ModelHost? {
        guard hosts.count == 1, let only = hosts.first else { return nil }
        return saved.mode == "balanced" || (saved.mode == "one" && saved.hosts == [only.tag]) ? only : nil
    }

    private var modes: [(value: String, title: String, detail: String)] { provider == .aiml ? Self.aimlModes : Self.modes }

    private var changed: Bool { hosts != nil && draft.changed }

    var body: some View {
        LKPage {
            LKModelHeader(model: model, isCurrent: isCurrent, busy: switching == model.id, agentName: agentName) { scope in
                if changed { leaving = .use(scope: scope) } else { pick(scope) }
            }
            if let about = model.description, !about.isEmpty { LKModelAbout(text: about) }
            if let hosts {
                Group {
                    if provider == .aiml {
                        companies(hosts)
                    } else {
                        routing
                        hostList(hosts)
                    }
                }
                .disabled(saving)
            } else if let failure {
                LKEmpty.failed("Couldn't Load the Hosts", failure) {
                    self.failure = nil
                    Task { await load() }
                }
            } else {
                LKLoading("Asking \(provider.name) who runs it…")
            }
        }
        // Pinned at the bottom, so it's at hand after picking hosts further down.
        .lkBottomBar {
            if changed {
                LKPrimaryButton(saving ? "Saving…" : "Save Routing") { confirming = true }
                    .disabled(saving || !draft.canSave)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.snap), value: changed)
        // Unsaved choices aren't lost to an accidental swipe down, nor to Back.
        .interactiveDismissDisabled(changed)
        .navigationBarBackButtonHidden(changed)
        .toolbar {
            if changed {
                ToolbarItem(placement: .cancellationAction) {
                    Button { leaving = .back } label: { Image(systemName: "chevron.backward") }
                        .accessibilityLabel("Back")
                        .disabled(saving)
                }
            }
        }
        .sensoryFeedback(.selection, trigger: draft.mode)
        .sensoryFeedback(.selection, trigger: draft.hosts)
        .sensoryFeedback(.selection, trigger: draft.sort)
        .navigationTitle(model.maker_name ?? "Model")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { if hosts == nil { await load() } }
        .lkToast($toast)
        .alert("Save routing for this model?", isPresented: $confirming) {
            Button("Save") { save { result in toast = LKToast(text: result.backup == nil ? "Already set" : "Saved. Used from the next message.") } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This changes \(whatSavingChanges)")
        }
        .alert("Save your routing?", isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }),
               presenting: leaving) { leaving in
            switch leaving {
            case .use(let scope):
                if draft.canSave { Button("Save and Use") { save { _ in pick(scope) } } }
                Button("Use Without Saving") { pick(scope) }
            case .back:
                if draft.canSave { Button("Save") { save { _ in dismiss() } } }
                Button("Discard", role: .destructive) { dismiss() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(unsaved)
        }
        .alert("Couldn't Save", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    private var whatSavingChanges: String {
        "your Hermes settings for \(model.name ?? model.id) (this agent only). A backup is kept, so it can be undone."
    }

    private var unsaved: String {
        let what = draft.wantedNoTraining && !draft.savedNoTraining ? "No Training on My Data isn't on until you save it."
            : "You changed who runs this model, and it isn't saved."
        return what + " " + (draft.canSave ? "Saving changes \(whatSavingChanges)" : "To save it, pick a host first.")
    }

    // MARK: Which hosts OpenRouter uses

    @ViewBuilder
    private var routing: some View {
        LKSectionTitle("Who Runs It")
        modeCard("OpenRouter sends your messages to one of the companies below, its hosts. How should it choose?")
        LKRowsCard {
            LKToggleRow("No Training on My Data", "hand.raised",
                        words: "OpenRouter skips hosts that store or train on your prompts. Its public data doesn't say which ones, so all of them still show below.",
                        isOn: $draft.noTraining)
        }
        savedNote
    }

    /// The ways of choosing, as chips, with what the chosen one means.
    private func modeCard(_ question: String) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Text(question)
                .font(LK.Typography.subheadline).foregroundStyle(.secondary)
            LKFlow(spacing: 6, lineSpacing: 0) {
                ForEach(modes, id: \.value) { choice in
                    LKChip(title: choice.title, fill: LK.Canvas.page, selected: draft.mode == choice.value) { draft.choose(mode: choice.value) }
                }
                if draft.saved.mode == "custom" {
                    LKChip(title: "Custom", fill: LK.Canvas.page, selected: draft.mode == "custom") { draft.choose(mode: "custom") }
                }
            }
            Text(modes.first { $0.value == draft.mode }?.detail
                 ?? (provider == .aiml ? "Set by hand in Hermes' config. Saving another choice here replaces it."
                     : "Set by hand in Hermes' config. No Training on My Data is the only part changed here."))
                .font(LK.Typography.body.weight(.medium))
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)  // "OpenRouter" stays whole
                .fixedSize(horizontal: false, vertical: true)
        }
        .lkSoftCard(padding: 16)
    }

    // MARK: AIML API's companies

    /// Who runs it: AIML picks (and switches if one is down), or one company; opentree has choices of its own.
    @ViewBuilder
    private func companies(_ hosts: [ModelHost]) -> some View {
        LKSectionTitle("Who Runs It")
        if let only = Self.onlyCompany(hosts, draft.saved) {
            Text("\(only.name) is the only company running this model.")
                .font(LK.Typography.body)
                .fixedSize(horizontal: false, vertical: true)
                .lkSoftCard(padding: 16)
            LKRowsCard { hostWords(only, position: nil, chooses: false).accessibilityElement(children: .combine) }
            if only.tag == LKRoutingDraft.opentree {
                opentreeChoices(only.name, alone: true)
                savedNote
            }
        } else if hosts.isEmpty && draft.saved.mode == "balanced" {
            Text("AIML API lists no company for this model.")
                .font(LK.Typography.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .lkSoftCard(padding: 16)
        } else {
            modeCard("AIML API sends your messages to one of the companies below. How should it choose?")
            hostList(hosts)
            if draft.opentreeChosen {
                opentreeChoices(hosts.first { $0.tag == LKRoutingDraft.opentree }?.name ?? LKRoutingDraft.opentree, alone: false)
            }
            savedNote
        }
    }

    /// opentree picks among suppliers of its own, which AIML API doesn't name.
    @ViewBuilder
    private func opentreeChoices(_ name: String, alone: Bool) -> some View {
        let set = { (sort: String?, noTraining: Bool) in
            if alone {
                draft.onlyOpentree(sort: sort, noTraining: noTraining)
            } else {
                (draft.sort, draft.noTraining) = (sort, noTraining)
            }
        }
        LKSectionTitle("\(name)'s Choices")
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Text("\(name) is a go-between with suppliers of its own. How should it choose among them?")
                .font(LK.Typography.subheadline).foregroundStyle(.secondary)
            LKFlow(spacing: 6, lineSpacing: 0) {
                ForEach(Self.opentreeSorts, id: \.title) { choice in
                    LKChip(title: choice.title, fill: LK.Canvas.page, selected: draft.sort == choice.value) { set(choice.value, draft.noTraining) }
                }
            }
            Text(Self.opentreeSorts.first { $0.value == draft.sort }?.detail ?? "")
                .font(LK.Typography.body.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
        }
        .lkSoftCard(padding: 16)
        LKRowsCard {
            LKToggleRow("No Training on My Data", "hand.raised",
                        words: "\(name) skips suppliers that store or train on your prompts.",
                        isOn: Binding(get: { draft.noTraining }, set: { set(draft.sort, $0) }))
        }
    }

    private var savedNote: some View {
        LKSectionNote("Saved for this agent in your Hermes settings and used from its next message. A backup of the settings is kept first.")
    }

    // MARK: The hosts

    @ViewBuilder
    private func hostList(_ hosts: [ModelHost]) -> some View {
        let gone = draft.gone(from: hosts)
        LKSectionTitle(provider == .aiml ? "Companies" : "Hosts", count: hosts.isEmpty ? nil : hosts.count)
        if !gone.isEmpty {
            LKSectionNote(provider == .aiml ? "The company you chose no longer runs this model. Pick another."
                          : draft.mode == "one" ? "The host you chose no longer runs this model. Pick another."
                          : "\(gone.count == 1 ? "A host" : "\(gone.count) hosts") you chose no longer \(gone.count == 1 ? "runs" : "run") this model. Tap to take \(gone.count == 1 ? "it" : "them") out.")
            LKRowsCard {
                ForEach(gone, id: \.self) { goneRow($0) }
            }
        }
        if hosts.isEmpty {
            Text(paidList ? "The hosts of this free model can't be shown yet. Update the Lekora plugin on your Hermes instance to see them."
                 : "\(provider.name) lists no \(provider == .aiml ? "company" : "hosts") for this model.")
                .font(LK.Typography.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .lkSoftCard(padding: 16)
        } else {
            LKSectionNote(LKModelText.hostHint(draft.mode, provider))
            LKRowsCard {
                ForEach(hosts) { hostRow($0) }
            }
            if hosts.contains(where: { $0.quantization != nil }) {
                LKSectionNote("Tags like FP8 or INT4 say how compactly a host runs the model. Higher numbers stay closer to the original.")
            }
        }
    }

    /// A chosen host that doesn't run the model any more: only its name is known.
    private func goneRow(_ tag: String) -> some View {
        let position = draft.hosts.firstIndex(of: tag)
        return Button { draft.tap(host: tag) } label: {
            HStack(spacing: LK.Spacing.md) {
                mark(position)
                VStack(alignment: .leading, spacing: 3) {
                    Text(tag).font(LK.Typography.headline).foregroundStyle(.primary).multilineTextAlignment(.leading)
                    Text("No longer runs this model").font(LK.Typography.subheadline).foregroundStyle(LK.Palette.warning)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            .padding(.vertical, 10)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(position == nil ? [] : .isSelected)
    }

    private func hostRow(_ host: ModelHost) -> some View {
        let position = draft.hosts.firstIndex(of: host.tag)
        return HStack(spacing: LK.Spacing.xs) {
            if draft.picksHosts {
                Button { draft.tap(host: host.tag) } label: { hostWords(host, position: position) }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(position == nil ? [] : .isSelected)
            } else {
                hostWords(host, position: nil).accessibilityElement(children: .combine)
            }
            if host.privacy_url != nil || host.terms_url != nil {
                Menu { links(host) } label: {
                    Image(systemName: "ellipsis").foregroundStyle(LK.Palette.accent)
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // leaves the words room
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("\(host.name)'s privacy policy and terms")
            }
        }
        .contentShape(Rectangle())
        .contextMenu { links(host) }
    }

    private func hostWords(_ host: ModelHost, position: Int?, chooses: Bool = true) -> some View {
        HStack(spacing: LK.Spacing.md) {
            if chooses && draft.picksHosts { mark(position) }
            VStack(alignment: .leading, spacing: 3) {
                LKFlow(spacing: 6, lineSpacing: 4) {
                    Text([Self.flag(host.country), host.name].compactMap { $0 }.joined(separator: " "))
                        .font(LK.Typography.headline).foregroundStyle(.primary)
                    // Same company, different setups ("wafer/us", "inference-net/fp8"): tell them apart.
                    ForEach(Self.variant(of: host), id: \.self) { LKTag($0) }
                    if host.default == true && chooses { LKTag("Default", tint: LK.Palette.accent) }
                    if let off = LKModelText.off(host.discount) { LKTag(off, tint: LK.Palette.success) }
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
        if draft.mode == "prefer", let position {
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
            let result = try await source.hosts(model.id, provider)
            // An older plugin would answer with OpenRouter's hosts.
            if provider == .aiml && result.provider != provider.rawValue {
                failure = "The Lekora plugin on your Hermes instance needs an update to show who runs AIML API's models."
                return
            }
            draft = LKRoutingDraft(result.routing, provider: provider)
            paidList = LKRoutingDraft.isPaidList(result.hosts, for: model.id)
            hosts = paidList ? [] : result.hosts
        } catch {
            if !Task.isCancelled { failure = LKModelText.problem(error) }
        }
    }

    /// Saves, and only then goes on (`next`).
    private func save(then next: @escaping (RoutingChoice) -> Void) {
        guard let source = actions.models, !saving else { return }
        saving = true
        Task {
            problem = await LKRoutingDraft.save($draft, of: model.id, with: source, then: next)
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
                ForEach(LKModelText.extras(model), id: \.text) { LKTag($0.text, symbol: $0.symbol, tint: LK.Palette.accent) }
                if let off = LKModelText.off(model.discount) { LKTag(off, symbol: "tag", tint: LK.Palette.success) }
            }
            .padding(.horizontal, 4)

            if !isCurrent {  // the tag already says so for the model in use
                Menu {
                    Button("This Chat Only", systemImage: "bubble.left") { use("session") }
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

/// What the provider says about the model (AIML API), a few lines until asked for more.
struct LKModelAbout: View {
    let text: String
    @State private var all = false

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            Text(text).font(LK.Typography.subheadline)
                .lineLimit(all ? nil : 4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if !all && text.count > 160 {
                LKPillButton("Show More", systemImage: "chevron.down") { all = true }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .lkSoftCard(padding: 16)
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
