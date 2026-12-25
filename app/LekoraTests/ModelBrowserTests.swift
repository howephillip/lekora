import SwiftUI
import XCTest
@testable import Lekora

/// Prices, OpenRouter's catalog, hosts and routing (docs/model-picker.md).
@MainActor
final class ModelBrowserTests: XCTestCase {
    func testPriceAndContextWording() {
        XCTAssertEqual(LKModelText.price(3), "$3.00")
        XCTAssertEqual(LKModelText.price(15), "$15")
        XCTAssertEqual(LKModelText.price(0.038), "$0.038")
        XCTAssertEqual(LKModelText.price(0), "Free")
        XCTAssertNil(LKModelText.price(nil))
        XCTAssertEqual(LKModelText.prices(input: 0.08, output: 0.5), "$0.08 in · $0.50 out")
        XCTAssertEqual(LKModelText.prices(input: 0, output: 0), "Free")
        XCTAssertNil(LKModelText.prices(input: nil, output: 1))
        XCTAssertEqual(LKModelText.context(1_048_576), "1M")
        XCTAssertEqual(LKModelText.context(131_072), "131K")
        XCTAssertEqual(LKModelText.context(2_500_000), "2.5M")
        XCTAssertNil(LKModelText.context(0))
        XCTAssertEqual(LKModelText.price(0.05), "$0.05")
        XCTAssertEqual(LKModelText.price(0.1), "$0.10")
        XCTAssertEqual(LKModelText.price(0.006), "$0.006")
        XCTAssertEqual(LKModelText.price(12.5), "$12.50", "cents when there are some")
        XCTAssertEqual(LKModelText.price(10.004), "$10")
        XCTAssertEqual(LKModelText.price(75), "$75")
    }

    func testHostVariantsTellSameNamedHostsApart() {
        func host(_ tag: String, _ quant: String?) -> ModelHost {
            ModelHost(name: "X", tag: tag, input: nil, output: nil, cache_read: nil, discount: nil, context: nil,
                      max_output: nil, quantization: quant, uptime: nil)
        }
        XCTAssertEqual(LKModelDetail.variant(of: host("wafer/us", "mxfp4")), ["US", "MXFP4"])
        XCTAssertEqual(LKModelDetail.variant(of: host("deepinfra/fp8/flex", "fp8")), ["FP8", "FLEX"])
        XCTAssertEqual(LKModelDetail.variant(of: host("together", nil)), [])
        var us = host("wafer/us", "mxfp4")
        us.country = "US"
        XCTAssertEqual(LKModelDetail.variant(of: us), ["MXFP4"], "the flag already says US")
        XCTAssertEqual(LKModelDetail.flag("US"), "🇺🇸")
        XCTAssertEqual(LKModelDetail.flag("sg"), "🇸🇬")
        XCTAssertNil(LKModelDetail.flag("EU-WEST"))
    }

    private let models = [
        CatalogModel(id: "deepseek/v4", name: "DeepSeek V4", maker: "deepseek", maker_name: "DeepSeek", created: 3,
                     context: 1_048_576, input: 0.08, output: 0.5, free: false, reasoning: true, vision: true),
        CatalogModel(id: "deepseek/v3", name: "DeepSeek V3", maker: "deepseek", maker_name: "DeepSeek", created: 1,
                     context: 64_000, input: 0.2, output: 0.8, free: false, reasoning: false),
        CatalogModel(id: "meta/llama:free", name: "Llama", maker: "meta", maker_name: "Meta", created: 2,
                     context: 131_072, input: 0, output: 0, free: true),
    ]

    private func found(_ search: String = "", _ filters: Set<LKModelFilter> = []) -> [String] {
        LKModelList.filter(models, LKModelQuery(search: search, filters: filters)).map(\.id)
    }

    func testFilteringAndSorting() {
        XCTAssertEqual(found("", [.free]), ["meta/llama:free"])
        XCTAssertEqual(found("meta"), ["meta/llama:free"])
        XCTAssertEqual(found("deepseek v4"), ["deepseek/v4"], "every word, anywhere in the name or id")
        XCTAssertTrue(LKModelText.matches("v4.1 flash", in: ["deepseek/deepseek-v4.1-flash-1017", nil]))
        XCTAssertEqual(found("", [.reasoning]), ["deepseek/v4"])
        XCTAssertEqual(found("", [.reasoning, .free]), [], "all the filters at once")
        XCTAssertEqual(LKModelList.sorted(models, by: .cheapest).map(\.id), ["meta/llama:free", "deepseek/v4", "deepseek/v3"])
        XCTAssertEqual(LKModelList.sorted(models, by: .newest).map(\.id), ["deepseek/v4", "meta/llama:free", "deepseek/v3"])
        XCTAssertEqual(LKModelList.sorted(models, by: .context).first?.id, "deepseek/v4")
        let groups = LKModelList.byMaker(models)
        XCTAssertEqual(groups.map(\.name), ["DeepSeek", "Meta"], "most models first")
        XCTAssertFalse(LKModelQuery(search: "  ").isActive)
    }

    func testOpenRoutersListByMakerOrInOneList() {
        let byMaker = LKModelList.catalog(models, LKModelQuery(), by: .maker)
        XCTAssertEqual(byMaker.map(\.title), ["DeepSeek", "Meta"])
        XCTAssertEqual(byMaker[0].entries.map(\.model.id), ["deepseek/v4", "deepseek/v3"], "a maker's newest first")
        let cheapest = LKModelList.catalog(models, LKModelQuery(), by: .cheapest)
        XCTAssertEqual(cheapest.count, 1)
        XCTAssertEqual(cheapest[0].entries.first?.model.id, "meta/llama:free")
        XCTAssertTrue(LKModelList.catalog(models, LKModelQuery(search: "nothing like it"), by: .maker).isEmpty)
    }

    func testALongSectionShowsAFewFirst() {
        func section(_ count: Int) -> LKModelSection {
            LKModelSection(id: "x", title: "X", entries: (0..<count).map { LKModelEntry(model: CatalogModel(id: "m\($0)"), provider: "x") })
        }
        XCTAssertEqual(section(40).shown(all: false).count, LKModelSection.few)
        XCTAssertEqual(section(40).shown(all: true).count, 40)
        XCTAssertEqual(section(6).shown(all: false).count, 6, "no button for just one more")
    }

    func testPickerSections() {
        let providers = [
            PromptCard.ModelProvider(slug: "openrouter", name: "OpenRouter", models: ["deepseek/v4"], modelLabels: ["deepseek/v4": "New"]),
            PromptCard.ModelProvider(slug: "anthropic", name: "Anthropic", models: ["claude-a", "claude-b"], isCurrent: true, totalModels: 9),
        ]
        let details = ["openrouter": Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0) })]
        func sections(_ query: LKModelQuery) -> [LKModelSection] {
            LKModelList.picker(providers, details: details, catalog: models, currentModel: "claude-a", currentProvider: "anthropic", query)
        }
        let all = sections(LKModelQuery())
        XCTAssertEqual(all.map(\.title), ["Anthropic", "OpenRouter"], "the provider in use first")
        XCTAssertEqual(all[0].entries.map(\.model.id), ["claude-b"], "the model in use has its own card above")
        XCTAssertEqual(all[0].note, "Hermes lists 2 of Anthropic's 9 models.")
        XCTAssertEqual(all[1].entries.first?.model.name, "DeepSeek V4")
        XCTAssertEqual(all[1].entries.first?.label, "New")
        XCTAssertNil(all[1].note)

        XCTAssertEqual(sections(LKModelQuery(search: "anthropic")).map { $0.entries.map(\.model.id) }, [["claude-a", "claude-b"]],
                       "a provider's name finds all of its models, the one in use too")
        let deepseek = sections(LKModelQuery(search: "deepseek"))
        XCTAssertEqual(deepseek.map(\.title), ["OpenRouter", "More on OpenRouter"], "searching looks in the whole catalog")
        XCTAssertEqual(deepseek.last?.entries.map(\.model.id), ["deepseek/v3"], "without repeating Hermes' picks")
        XCTAssertEqual(sections(LKModelQuery(filters: [.free])).flatMap(\.entries).map(\.model.id), ["meta/llama:free"])
        XCTAssertTrue(sections(LKModelQuery(search: "zzz")).isEmpty)

        let onlyRouter = LKModelList.picker([providers[0]], details: [:], catalog: [], currentModel: "deepseek/v4",
                                            currentProvider: "openrouter", LKModelQuery())
        XCTAssertEqual(onlyRouter.map(\.id), ["openrouter"], "still there, for Browse All")
    }

    func testSameNamesShowTheirIds() {
        let twins = [CatalogModel(id: "a/one", name: "One"), CatalogModel(id: "b/one", name: "One"), CatalogModel(id: "c/two", name: "Two")]
        let entries = LKModelList.catalog(twins, LKModelQuery(), by: .newest)[0].entries
        XCTAssertEqual(entries.filter(\.showsId).map(\.model.id).sorted(), ["a/one", "b/one"])
    }

    func testPlainWords() {
        XCTAssertEqual(LKModelText.words(1_048_576), "about 750,000 words")
        XCTAssertEqual(LKModelText.words(1_000_000), "about 750,000 words")
        XCTAssertEqual(LKModelText.words(200_000), "about 150,000 words")
        XCTAssertEqual(LKModelText.words(262_144), "about 195,000 words")
        XCTAssertEqual(LKModelText.words(262_000), "about 195,000 words")
        XCTAssertEqual(LKModelText.words(400_000), "about 300,000 words")
        XCTAssertEqual(LKModelText.words(2_500_000), "about 1,875,000 words")
        XCTAssertEqual(LKModelText.words(8_192), "about 6,000 words")
        XCTAssertNil(LKModelText.words(0))
        XCTAssertEqual(LKModelText.tags(models[0]), ["1M context", "Reasoning", "Reads Images"])
        XCTAssertEqual(LKModelText.tags(models[2], label: "Free"), ["131K context"], "the price already says free")
        XCTAssertEqual(LKModelText.tags(CatalogModel(id: "x"), label: "Free"), ["Free"])
        XCTAssertEqual(LKModelText.explained(models[2]), "It keeps about 100,000 words of a chat in mind.")
        XCTAssertEqual(LKModelText.explained(CatalogModel(id: "x")), "Its price and context aren't known.")
        XCTAssertEqual(LKModelText.hostHint("prefer"), "Tap hosts in the order to try them. Cheapest first.")
    }

    func testQuickPicksForCalls() {
        let some = [CatalogModel(id: "a/big", output: 1), CatalogModel(id: "a/x-flash", output: 3), CatalogModel(id: "b/mini", output: 2),
                    CatalogModel(id: "c/haiku")]
        XCTAssertEqual(LKModelList.quickPicks(some).map(\.id), ["b/mini", "a/x-flash", "c/haiku"], "quick ones, cheapest first")
    }

    func testBatchModelsAreNowhere() {
        let some = [CatalogModel(id: "a/flash", output: 3), CatalogModel(id: "a/flash:batch", output: 1), CatalogModel(id: "a/flash:free", output: 0)]
        XCTAssertEqual(LKModelList.quickPicks(some).map(\.id), ["a/flash:free", "a/flash"])
        XCTAssertEqual(LKModelList.catalog(some, LKModelQuery(), by: .newest)[0].entries.map(\.model.id), ["a/flash", "a/flash:free"])
        XCTAssertEqual(LKModelList.chatting(some).count, 2, "counted without them")
        let providers = [PromptCard.ModelProvider(slug: "openrouter", name: "OpenRouter", models: ["b/x", "b/x:batch"]),
                         PromptCard.ModelProvider(slug: "mine", name: "Mine", models: ["local:batch"])]
        func ids(_ query: LKModelQuery) -> [String] {
            LKModelList.picker(providers, details: [:], catalog: some, currentModel: nil, currentProvider: nil, query).flatMap(\.entries).map(\.model.id)
        }
        XCTAssertEqual(ids(LKModelQuery()), ["b/x", "local:batch"], "only OpenRouter's ending means batch")
        XCTAssertEqual(ids(LKModelQuery(search: "flash")), ["a/flash", "a/flash:free"])
    }

    func testFreeCountsHermesLabelToo() {
        let nous = PromptCard.ModelProvider(slug: "nous", name: "Nous", models: ["hermes-5", "hermes-5-big"], modelLabels: ["hermes-5": "Free"])
        let found = LKModelList.picker([nous], details: [:], catalog: [], currentModel: nil, currentProvider: nil, LKModelQuery(filters: [.free]))
        XCTAssertEqual(found.flatMap(\.entries).map(\.model.id), ["hermes-5"])
        XCTAssertFalse(LKModelFilter.reasoning.keeps(CatalogModel(id: "x"), label: "Free"))
    }

    func testAListStillLoadingIsNotAnEmptyOne() {
        XCTAssertEqual(LKModelGap.of(openRouter: true, catalog: nil, problem: nil, loaded: false), .loading("Still loading OpenRouter's list…"))
        XCTAssertEqual(LKModelGap.of(openRouter: true, catalog: nil, problem: "Offline", loaded: true), .failed("Offline"))
        XCTAssertEqual(LKModelGap.of(openRouter: true, catalog: models, problem: nil, loaded: true), .none)
        XCTAssertEqual(LKModelGap.of(openRouter: false, catalog: nil, problem: nil, loaded: true), .none)
        XCTAssertEqual(LKModelGap.of(openRouter: false, catalog: nil, problem: nil, loaded: false), .loading("Still loading prices…"))
    }

    func testOnlyHermesOwnConfirmationIsASwitch() {
        XCTAssertFalse(LKModelPickerSheet.onlyAsked("switched"))
        XCTAssertTrue(LKModelPickerSheet.onlyAsked("chosen"), "today's plugin says so before Hermes did it")
        XCTAssertTrue(LKModelPickerSheet.onlyAsked("asked"))
    }

    // MARK: Routing not saved yet

    private func host(_ tag: String, price: Double? = 1) -> ModelHost {
        ModelHost(name: tag, tag: tag, input: price, output: price, cache_read: nil, discount: nil, context: nil,
                  max_output: nil, quantization: nil, uptime: nil)
    }

    private func source(_ save: @escaping (String, [String], Bool) throws -> RoutingChoice) -> LKModelSource {
        LKModelSource(catalog: { _, _ in [] }, hosts: { _ in throw URLError(.badURL) },
                      setRouting: { _, mode, hosts, noTraining in try save(mode, hosts, noTraining) })
    }

    func testUnsavedRoutingIsNoticed() {
        var draft = LKRoutingDraft()
        XCTAssertFalse(draft.changed)
        draft.noTraining = true
        XCTAssertTrue(draft.changed, "No Training on My Data alone counts")
        XCTAssertTrue(draft.canSave)
        draft.choose(mode: "prefer")
        XCTAssertFalse(draft.canSave, "a host has to be picked first")
        draft.tap(host: "b"); draft.tap(host: "a"); draft.tap(host: "b"); draft.tap(host: "b")
        XCTAssertEqual(draft.hosts, ["a", "b"], "in the order tapped")
        draft.choose(mode: "balanced")
        draft.noTraining = false
        XCTAssertFalse(draft.changed, "back as it was")
    }

    func testAFailedSaveGoesNoFurther() async {
        var draft = LKRoutingDraft()
        draft.noTraining = true
        let binding = Binding(get: { draft }, set: { draft = $0 })
        var used = 0
        let why = await LKRoutingDraft.save(binding, of: "a/b", with: source { _, _, _ in throw URLError(.timedOut) }) { _ in used += 1 }
        XCTAssertNotNil(why)
        XCTAssertEqual(used, 0, "not switched, not left")
        XCTAssertTrue(draft.changed && draft.noTraining, "nothing lost")
        let fine = await LKRoutingDraft.save(binding, of: "a/b", with: source { RoutingChoice(mode: $0, hosts: $1, no_training: $2) }) { _ in used += 1 }
        XCTAssertNil(fine)
        XCTAssertEqual(used, 1)
        XCTAssertFalse(draft.changed)
    }

    func testAfterSavingItIsAsHermesHasIt() async {
        var draft = LKRoutingDraft()
        draft.choose(mode: "only")
        draft.tap(host: "wafer/us")
        let binding = Binding(get: { draft }, set: { draft = $0 })
        // Hermes keeps "only these" with one host as "one host".
        _ = await LKRoutingDraft.save(binding, of: "a/b", with: source { _, hosts, _ in RoutingChoice(mode: "one", hosts: hosts) }) { _ in }
        XCTAssertEqual(draft.mode, "one")
        XCTAssertFalse(draft.changed, "Save Routing goes away")
    }

    func testCustomRoutingKeepsItsModeAndSaysWhenThePluginIsTooOld() async {
        var draft = LKRoutingDraft(RoutingChoice(mode: "custom"))
        draft.noTraining = true
        let binding = Binding(get: { draft }, set: { draft = $0 })
        var sent = ""
        struct Refused: LocalizedError { var errorDescription: String? { "Unknown routing choice" } }
        let old = await LKRoutingDraft.save(binding, of: "a/b", with: source { mode, _, _ in sent = mode; throw Refused() }) { _ in }
        XCTAssertEqual(sent, "custom", "never replaced by another choice")
        XCTAssertTrue(old?.contains("needs an update") == true)
    }

    func testSavedHostsThatAreGoneCanBeTakenOut() {
        var draft = LKRoutingDraft(RoutingChoice(mode: "prefer", hosts: ["gone", "a"]))
        let offered = [host("a"), host("b")]
        XCTAssertEqual(draft.gone(from: offered), ["gone"])
        draft.tap(host: "gone")
        XCTAssertEqual(draft.hosts, ["a"])
        XCTAssertEqual(draft.gone(from: offered), ["gone"], "stays in sight until it's saved")
        XCTAssertTrue(draft.changed && draft.canSave)
        draft.choose(mode: "cheapest")
        XCTAssertEqual(draft.gone(from: offered), [], "no hosts to pick there")
    }

    func testAFreeModelNeverShowsThePaidOnesHosts() {
        XCTAssertTrue(LKRoutingDraft.isPaidList([host("a")], for: "x/y:free"))
        XCTAssertFalse(LKRoutingDraft.isPaidList([host("a", price: 0)], for: "x/y:free"))
        XCTAssertFalse(LKRoutingDraft.isPaidList([], for: "x/y:free"))
        XCTAssertFalse(LKRoutingDraft.isPaidList([host("a")], for: "x/y"))
    }

    // MARK: The call model

    func testWhichModelAnswersCalls() {
        XCTAssertNil(LKCallModelSheet.isInUse("", "main", nil), "not known yet isn't the main model")
        XCTAssertEqual(LKCallModelSheet.isInUse("", "main", CallModelData()), true)
        let flash = CallModelData(model: "google/flash", provider: "openrouter")
        XCTAssertEqual(LKCallModelSheet.isInUse("google/flash", "openrouter", flash), true)
        XCTAssertEqual(LKCallModelSheet.isInUse("google/flash", "openrouter", CallModelData(model: "google/flash", provider: "nous")), false,
                       "the same id from another provider")
        XCTAssertEqual(LKCallModelSheet.isInUse("", "main", flash), false)
        XCTAssertTrue(LKCallModelSheet.why("That isn't a model name", "~google/flash-latest").contains("needs an update"))
        XCTAssertEqual(LKCallModelSheet.why("Offline", "~google/flash-latest"), "Offline")
        XCTAssertEqual(LKModelText.priceToAskAbout(models[0]), "Its price is $0.08 in · $0.50 out, for a million tokens (about 750,000 words).")
        XCTAssertEqual(LKModelText.priceToAskAbout(models[2]), "It's free.")
        XCTAssertEqual(LKModelText.priceToAskAbout(CatalogModel(id: "x")), "Its price isn't known.")
    }

    func testFindingInHundredsOfModelsIsQuick() {
        let many = (0..<600).map { n in
            CatalogModel(id: "maker\(n % 60)/model-\(n)", name: "Model \(n)", maker_name: "Maker \(n % 60)", created: n,
                         context: 1000 * n, input: Double(n % 17), output: Double(n % 31))
        }
        let start = Date()
        for search in ["", "m", "mo", "mod", "model 5", "maker 12"] {
            XCTAssertFalse(LKModelList.catalog(many, LKModelQuery(search: search), by: .maker).isEmpty)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testCatalogHostsAndRoutingFromTheHost() async throws {
        let host = try FakeHost()
        try await host.start()
        defer { host.stop() }
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["assistant"], activeProfileId: "assistant").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()

        let catalog = try await gateway.modelCatalog(provider: "openrouter", in: "assistant")
        XCTAssertEqual(catalog.models.count, 2)
        XCTAssertEqual(catalog.models.first?.input, 0.08)
        XCTAssertEqual(catalog.models.last?.free, true)

        let hosts = try await gateway.modelHosts("deepseek/v4", in: "assistant")
        XCTAssertEqual(hosts.hosts.first?.quantization, "mxfp4")
        XCTAssertEqual(hosts.routing.mode, "balanced")

        let saved = try await gateway.setRouting("deepseek/v4", mode: "only", hosts: ["wafer/us"], noTraining: true, in: "assistant")
        XCTAssertEqual(saved.mode, "only")
        XCTAssertEqual(saved.hosts, ["wafer/us"])
        XCTAssertNotNil(saved.backup)
        let sent = host.received(type: "models.routing.set").last?["data"] as? [String: Any]
        XCTAssertEqual(sent?["model"] as? String, "deepseek/v4")
        XCTAssertEqual(sent?["hosts"] as? [String], ["wafer/us"])
        XCTAssertEqual(sent?["no_training"] as? Bool, true)
    }
}
