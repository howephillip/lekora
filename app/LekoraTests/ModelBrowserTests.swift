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
        XCTAssertEqual(LKModelText.words(8_192), "about 6,000 words")
        XCTAssertNil(LKModelText.words(0))
        XCTAssertEqual(LKModelText.tags(models[0]), ["1M context", "Reasoning", "Reads Images"])
        XCTAssertEqual(LKModelText.tags(models[2], label: "Free"), ["131K context"], "the price already says free")
        XCTAssertEqual(LKModelText.tags(CatalogModel(id: "x"), label: "Free"), ["Free"])
        XCTAssertEqual(LKModelText.explained(models[2]), "It keeps about 95,000 words of a chat in mind.")
        XCTAssertEqual(LKModelText.explained(CatalogModel(id: "x")), "Its price and context aren't known.")
        XCTAssertEqual(LKModelText.hostHint("prefer"), "Tap hosts in the order to try them. Cheapest first.")
    }

    func testQuickPicksForCalls() {
        let some = [CatalogModel(id: "a/big", output: 1), CatalogModel(id: "a/x-flash", output: 3), CatalogModel(id: "b/mini", output: 2),
                    CatalogModel(id: "c/haiku")]
        XCTAssertEqual(LKModelList.quickPicks(some).map(\.id), ["b/mini", "a/x-flash", "c/haiku"], "quick ones, cheapest first")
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
