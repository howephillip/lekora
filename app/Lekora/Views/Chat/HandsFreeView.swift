import SwiftUI
import AVFAudio

/// Hands-free conversation, full screen like a call (docs/voice.md §3; how it looks: docs/live-calls.md, `LKCallScreen`
/// in DesignSystem/LKVoice.swift): the agent's face, its state in big words, a card that needs your answer, Mute / End.
/// What was said lives in the chat history, not on this screen. Keeps going with the screen locked.
struct HandsFreeView: View {
    @ObservedObject var gateway: GatewayClient
    let agentName: String
    @StateObject private var session: HandsFreeSession
    @Environment(\.dismiss) private var dismiss
    @State private var choosingModel = false
    @State private var callModel: CallModelData?
    /// Live voice engines (docs/live-calls.md): the one chosen is kept per agent until changed.
    @State private var engines: LiveEngines?
    @State private var live: LiveCallSession?
    @State private var engine = "agent"
    /// Bumped whenever the live call changes, so the screen shows its state.
    @State private var liveTick = 0
    /// An approval or question the agent waits on: its card is on the call screen.
    @State private var prompt: PromptCard?
    /// Whether this screen is still up, for a call that's only getting ready when it's closed.
    private final class Presence { var open = true }
    @State private var presence = Presence()

    /// Goes up with Call Again: the call starts anew, as when the page opened.
    @State private var calls = 0
    /// From that tap until the new call takes over: "Connecting…", and no second one.
    @State private var restarting = false

    private var phase: HandsFreeSession.Phase {
        _ = liveTick
        return restarting ? .starting : live?.phase ?? session.phase
    }
    private var level: CallLevel { live?.level ?? session.level }
    private var isMuted: Bool { live?.muted ?? session.muted }

    init(gateway: GatewayClient, agentName: String) {
        self.gateway = gateway
        self.agentName = agentName
        _session = StateObject(wrappedValue: HandsFreeSession(gateway: gateway))
    }

    /// The chat the call was started in, for the whole call, whatever becomes the open one meanwhile.
    private var profileId: String { session.chat }
    /// A live voice was chosen, but this chat isn't made yet: said on the screen.
    @State private var liveWaits = false
    private var voice: AgentVoiceSettings { gateway.voiceSettings[profileId] ?? .standard }
    private var isConnected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }

    private var callState: LKCallState {
        let phase = phase
        var microphoneOff = false
        if case .failed = phase { microphoneOff = AVAudioApplication.shared.recordPermission == .denied }
        let activity = gateway.agentActivity[profileId]
        // What the agent is doing, as Hermes says it ("Searching the web…"; owner, 2026-11-22).
        return LKCallState(phase: phase, muted: isMuted, connected: isConnected, agentName: agentName, liveVoice: live != nil,
                           activity: activity?.status, workingSince: activity?.since, prompt: prompt, microphoneOff: microphoneOff)
    }

    var body: some View {
        LKCallScreen(agentId: ChatKey.agent(of: profileId), agentName: agentName,
                     palette: gateway.avatarPalettes[ChatKey.agent(of: profileId)],
                     state: callState, level: level, muted: isMuted, prompt: prompt,
                     promptActions: prompt.map { gateway.promptActions(for: $0, in: profileId) } ?? .none,
                     mute: { if let live { live.muted.toggle() } else { session.muted.toggle() } },
                     end: { dismiss() }, callAgain: callAgain) {
            VStack(spacing: LK.Spacing.sm) {
                if liveWaits {
                    Text("A new chat starts with \(agentName)'s own voice. Live voice works once you've said something here.")
                        .font(LK.Typography.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                LKCallControls(engines: engines, engine: engine,
                               style: gateway.hermesVoice[profileId]?.available == true ? voice.style : nil,
                               callModel: callModel.map { $0.model ?? "" }, pickEngine: switchTo, pickStyle: setStyle,
                               pickModel: { choosingModel = true })
                    .equatable()
            }
        }
        // The approval or question the agent waits on, if any: at once when the chat changes, and each second
        // for one whose time runs out.
        .onReceive(gateway.$timeline.receive(on: RunLoop.main)) { _ in findPrompt() }
        .task {
            while !Task.isCancelled {
                findPrompt()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: phase)
        .sheet(isPresented: $choosingModel) {
            LKCallModelSheet(gateway: gateway, profileId: profileId, agentName: agentName, current: callModel) { callModel = $0 }
        }
        .task { callModel = try? await gateway.callModel(for: profileId) }
        .task(id: calls) {
            engines = try? await gateway.liveEngines(for: profileId)
            guard !Task.isCancelled else { return }  // closed meanwhile
            let chosen = engines?.engine ?? "agent"
            let usable = engines?.engines.first { $0.id == chosen }?.available ?? (chosen == "agent")
            await begin(usable ? chosen : "agent")
        }
        .onAppear { presence.open = true }
        .onDisappear {
            presence.open = false
            stopCurrent()
            AppLockStops.shared.set(.call, on: false, by: presence) {}
        }
        // Behind App Lock the call can be ended from the lock screen (docs/app-lock.md).
        .onChange(of: isCallOn, initial: true) { _, on in
            AppLockStops.shared.set(.call, on: on, by: presence) {
                presence.open = false
                stopCurrent()
                dismiss()
            }
        }
    }

    /// Not a call that failed: there's nothing left of it to end.
    private var isCallOn: Bool {
        if case .failed = phase { return false }
        return true
    }

    private func findPrompt() {
        let open = gateway.callPrompt(for: profileId, keeping: prompt?.id)
        if open != prompt { prompt = open }
    }

    private func setStyle(_ style: String) {
        var updated = voice
        updated.style = style
        Task { try? await gateway.setVoiceSettings(updated, for: profileId) }
    }

    private func switchTo(_ id: String) {
        guard id != engine, !restarting else { return }
        if case .failed = phase { restarting = true }  // that starts a call as well: not a second one with Call Again
        Task {
            if let updated = try? await gateway.setLiveEngine(id, for: profileId) { engines = updated }
            guard presence.open else { return }
            stopCurrent()
            await begin(id)
        }
    }

    private func callAgain() {
        guard !restarting else { return }
        stopCurrent()
        session.muted = false
        restarting = true
        calls += 1
    }

    private func begin(_ id: String) async {
        guard presence.open else { return }
        // A live voice needs a chat that's made: a new one's first words make it, with the agent's own voice.
        liveWaits = id != "agent" && gateway.isNotMadeYet(profileId)
        let id = liveWaits ? "agent" : id
        engine = id
        restarting = false
        if id == "agent" {
            await session.start()
        } else {
            let call = LiveCallSession(gateway: gateway, profileId: profileId, engine: id)
            let tick = $liveTick
            call.onChange = { tick.wrappedValue &+= 1 }
            live = call
            await call.start()
        }
    }

    private func stopCurrent() {
        if let live {
            live.end()
            self.live = nil
        } else {
            session.end()
        }
    }
}

/// The faster model an agent answers calls with (docs/voice.md §3, "Speed"): Hermes' own voice-chat
/// model, set per agent and kept until changed. The same agent, voice and tools; only calls use it.
struct LKCallModelSheet: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    let agentName: String
    /// What the call screen knows already (nil: not loaded).
    var current: CallModelData?
    let changed: (CallModelData) -> Void
    /// The one in use, once Hermes said so (no model in it: the main one).
    @State private var inUse: CallModelData?
    @State private var inUseProblem: String?
    @Environment(\.dismiss) private var dismiss
    /// OpenRouter's and AIML API's whole lists (not here: still on its way, or in `failures`).
    @State private var catalogs: [LKCatalogProvider: [CatalogModel]] = [:]
    @State private var failures: [LKCatalogProvider: String] = [:]
    @State private var problem: String?
    @State private var query = LKModelQuery()
    /// nil: still looking.
    @State private var found: [LKModelSection]?
    @State private var browsing: LKCatalogProvider?
    /// From a whole list or a search: asks first, with the price.
    @State private var confirming: LKModelChoice?
    /// The model being saved ("" the main one).
    @State private var saving: String?

    static func short(_ model: String) -> String { model.split(separator: "/").last.map(String.init) ?? model }

    /// Whether that's the one answering calls: the same id from another provider isn't. nil: not known yet.
    static func isInUse(_ model: String, _ provider: String, _ inUse: CallModelData?) -> Bool? {
        guard let inUse else { return nil }
        guard let current = inUse.model, !current.isEmpty else { return model.isEmpty }
        return current == model && inUse.provider == provider
    }

    /// AIML API's models are offered when the agent has it (or one already answers its calls).
    static func providers(_ inUse: CallModelData?) -> [LKCatalogProvider] {
        inUse?.aimlapi == true || inUse?.provider == "aimlapi" ? [.openRouter, .aiml] : [.openRouter]
    }

    private var providers: [LKCatalogProvider] { Self.providers(inUse ?? current) }

    private struct Asked: Equatable { let query: LKModelQuery; let models: Int }
    private var listed: Int { catalogs.values.reduce(0) { $0 + $1.count } }

    var body: some View {
        // The question and the failure message is on the stack, so it shows over OpenRouter's list too.
        NavigationStack {
            VStack(spacing: 0) {
                if !catalogs.isEmpty {
                    LKSearchField("Search models", text: $query.search)
                        .padding(.horizontal, LK.Spacing.lg)
                        .padding(.bottom, LK.Spacing.xs)
                }
                LKPage(spacing: LK.Spacing.sm) {
                    if query.isSearching { results } else { choices }
                }
            }
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Call Model")
            .navigationSubtitle(agentName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .navigationDestination(item: $browsing) { provider in
                LKCatalogBrowser(provider: provider, models: catalogs[provider], problem: failures[provider],
                                 current: inUse?.provider == provider.rawValue ? inUse?.model : nil, switching: saving,
                                 retry: { Task { await load(provider) } }) { ask($0, provider) }
            }
            .task(id: Asked(query: query, models: listed)) {
                guard query.isSearching, !catalogs.isEmpty else { return }
                let (query, lists) = (query, providers.compactMap { provider in catalogs[provider].map { (provider, $0) } })
                let made = await Task.detached(priority: .userInitiated) {
                    lists.compactMap { provider, models in
                        LKModelList.catalog(models, query, by: .newest, provider: provider).first.map {
                            LKModelSection(id: provider.rawValue, title: provider.name, entries: $0.entries)
                        }
                    }
                }.value
                if !Task.isCancelled { found = made }
            }
        }
        .task { await load(.openRouter) }
        .task(id: providers.contains(.aiml)) {
            if providers.contains(.aiml), catalogs[.aiml] == nil { await load(.aiml) }
        }
        .task { await loadInUse() }
        .alert(confirming.map { "Use \($0.model.name ?? $0.model.id) for Calls?" } ?? "",
               isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming) { choice in
            Button("Use for Calls") { save(choice.model.id, provider: choice.provider) }
            Button("Cancel", role: .cancel) {}
        } message: { choice in
            Text("\(LKModelText.priceToAskAbout(choice.model)) \(agentName) answers calls with it until you change it.")
        }
        .alert("Couldn't Change the Call Model", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    @ViewBuilder
    private var choices: some View {
        if let inUse {
            if let id = inUse.model, !id.isEmpty {
                let known = inUse.provider.flatMap(LKCatalogProvider.init(rawValue:)).flatMap { catalogs[$0]?.first { $0.id == id } }
                LKModelInUseCard(title: "In Use for Calls", model: known ?? CatalogModel(id: id, name: Self.short(id)), from: Self.from(inUse.provider))
            } else {
                LKModelInUseCard(title: "In Use for Calls", model: CatalogModel(id: "", name: "Main Model"), from: "The same model as chats")
            }
        } else if let inUseProblem {
            notKnown(inUseProblem)
        } else {
            HStack(spacing: LK.Spacing.md) {
                ProgressView()
                Text("Asking Hermes which model answers calls…").font(LK.Typography.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            .lkSoftCard(padding: 16)
        }
        if Self.isInUse("", "main", inUse) != true { mainModel }
        LKSectionNote("Calls feel fast when the agent starts talking quickly. A quick model here answers words said in calls; typed chats keep \(agentName)'s main model. Same agent, same voice, same tools.")
        LKSectionTitle("Quick Picks")
        ForEach(providers, id: \.self) { provider in
            if providers.count > 1 { LKDayHeader(provider.name) }
            quickPicks(provider)
        }
        if !catalogs.isEmpty { LKSectionNote(LKModelText.legend) }
    }

    @ViewBuilder
    private func quickPicks(_ provider: LKCatalogProvider) -> some View {
        if let models = catalogs[provider] {
            ForEach(LKModelList.quickPicks(models).filter { Self.isInUse($0.id, provider.rawValue, inUse) != true }) { model in
                row(LKModelEntry(model: model, provider: provider.rawValue)) { save(model.id, provider: provider.rawValue) }
            }
            LKModelBrowseCard(provider: provider, count: models.count) { browsing = provider }
        } else if let failure = failures[provider] {
            LKEmpty.failed("\(provider.name)'s List Didn't Load", failure) { Task { await load(provider) } }
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // "OpenRouter's" stays whole
        } else {
            LKLoading("Loading \(provider.name)'s models…")
        }
    }

    /// Which one is in use didn't load. The way back to the main model stays below.
    private func notKnown(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            Label("Can't Tell Which Model Is in Use", systemImage: "exclamationmark.triangle").font(LK.Typography.headline)
                .fixedSize(horizontal: false, vertical: true)
            Text(reason).font(LK.Typography.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            LKPillButton("Try Again", systemImage: "arrow.clockwise") { Task { await loadInUse() } }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .lkSoftCard(padding: 16, tint: LK.Palette.warning)
    }

    /// Where a model that isn't OpenRouter's comes from.
    static func from(_ provider: String?) -> String? {
        switch provider {
        case nil, "openrouter": return nil
        case "main", "auto", "": return "From the main model's provider"
        case "anthropic": return "From Anthropic"
        case let provider?: return "From \(LKAnalyticsText.provider(provider))"
        }
    }

    private var mainModel: some View {
        Button { save("", provider: "main") } label: {
            LKHeadRow {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Main Model").font(LK.Typography.headline).foregroundStyle(.primary)
                    Text("Calls use the same model as chats").font(LK.Typography.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
            } button: {
                if saving == "" { ProgressView().frame(minWidth: 44, minHeight: 44) } else { LKPillLabel("Use") }
            }
            .lkSoftCard()
        }
        .buttonStyle(.lkPressable)
    }

    @ViewBuilder
    private var results: some View {
        if let found {
            if found.isEmpty { LKModelsNotFound(query: query) }
            ForEach(found) { section in
                if providers.count > 1 { LKDayHeader(section.title) }
                ForEach(section.entries) { entry in
                    row(entry, showsMaker: true) {
                        if let provider = LKCatalogProvider(rawValue: entry.provider) { ask(entry.model, provider) }
                    }
                }
            }
        } else {
            LKLoading("Looking…")
        }
    }

    private func row(_ entry: LKModelEntry, showsMaker: Bool = false, use: @escaping () -> Void) -> some View {
        LKModelRow(entry, showsMaker: showsMaker, isCurrent: Self.isInUse(entry.model.id, entry.provider, inUse) == true,
                   busy: saving == entry.model.id, pick: use)
    }

    private func ask(_ model: CatalogModel, _ provider: LKCatalogProvider) {
        guard saving == nil else { return }
        LKKeyboard.dismiss()
        if Self.isInUse(model.id, provider.rawValue, inUse) == true {
            dismiss()
        } else {
            confirming = LKModelChoice(model: model, provider: provider.rawValue)
        }
    }

    private func loadInUse() async {
        if inUse == nil { inUse = current }
        inUseProblem = nil
        do {
            let answer = try await gateway.callModel(for: profileId)
            guard saving == nil else { return }  // one was just chosen
            inUse = answer
            changed(answer)
        } catch {
            if !Task.isCancelled { inUseProblem = LKModelText.problem(error) }
        }
    }

    private func load(_ provider: LKCatalogProvider) async {
        failures[provider] = nil
        do {
            let result = try await gateway.modelCatalog(provider: provider.rawValue, in: profileId)
            let all = LKModelList.chatting(result.models)
            if all.isEmpty { failures[provider] = "\(provider.name) didn't answer. Try again in a moment." } else { catalogs[provider] = all }
        } catch {
            if !Task.isCancelled { failures[provider] = LKModelText.problem(error) }
        }
    }

    private func save(_ model: String, provider: String) {
        guard saving == nil else { return }
        guard Self.isInUse(model, provider, inUse) != true else { return dismiss() }  // already the one
        saving = model
        Task {
            defer { saving = nil }
            do {
                let result = try await gateway.setCallModel(model, provider: provider, for: profileId)
                inUse = result
                changed(result)
                dismiss()
            } catch {
                problem = Self.why(LKModelText.problem(error), model)
            }
        }
    }

    /// Plugins before 2026-12-24 refuse OpenRouter's "…Latest" models, whose ids start with "~".
    static func why(_ reason: String, _ model: String) -> String {
        model.hasPrefix("~") && reason == "That isn't a model name"
            ? "The Lekora plugin on your Hermes instance needs an update before calls can use a “Latest” model. Until then, pick one by its version."
            : reason
    }
}
