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

    private var phase: HandsFreeSession.Phase { _ = liveTick; return live?.phase ?? session.phase }
    private var level: Double { live?.level ?? session.level }
    private var isMuted: Bool { live?.muted ?? session.muted }

    init(gateway: GatewayClient, agentName: String) {
        self.gateway = gateway
        self.agentName = agentName
        _session = StateObject(wrappedValue: HandsFreeSession(gateway: gateway))
    }

    private var profileId: String { gateway.activeProfileId }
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
        LKCallScreen(agentId: profileId, agentName: agentName, palette: gateway.avatarPalettes[profileId],
                     state: callState, level: isMuted ? 0 : level, muted: isMuted, prompt: prompt,
                     promptActions: prompt.map { gateway.promptActions(for: $0, in: profileId) } ?? .none,
                     mute: { if let live { live.muted.toggle() } else { session.muted.toggle() } },
                     end: { dismiss() }) {
            LKCallControls(engines: engines, engine: engine,
                           style: gateway.hermesVoice[profileId]?.available == true ? voice.style : nil,
                           callModel: callModel?.model, pickEngine: switchTo, pickStyle: setStyle,
                           pickModel: { choosingModel = true })
                .equatable()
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
        .task {
            engines = try? await gateway.liveEngines(for: profileId)
            let chosen = engines?.engine ?? "agent"
            let usable = engines?.engines.first { $0.id == chosen }?.available ?? (chosen == "agent")
            await begin(usable ? chosen : "agent")
        }
        .onDisappear { stopCurrent() }
    }

    private func findPrompt() {
        let open = gateway.openPrompt(for: profileId)
        if open != prompt { prompt = open }
    }

    private func setStyle(_ style: String) {
        var updated = voice
        updated.style = style
        Task { try? await gateway.setVoiceSettings(updated, for: profileId) }
    }

    private func switchTo(_ id: String) {
        guard id != engine else { return }
        Task {
            if let updated = try? await gateway.setLiveEngine(id, for: profileId) { engines = updated }
            stopCurrent()
            await begin(id)
        }
    }

    private func begin(_ id: String) async {
        engine = id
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
    let current: CallModelData?
    let changed: (CallModelData) -> Void
    @Environment(\.dismiss) private var dismiss
    /// OpenRouter's (nil: still on their way, or `failure`).
    @State private var models: [CatalogModel]?
    @State private var failure: String?
    @State private var problem: String?
    @State private var query = LKModelQuery()
    @State private var found: [LKModelSection] = []
    @State private var browsing = false
    /// The model being saved ("" the main one).
    @State private var saving: String?

    static func short(_ model: String) -> String { model.split(separator: "/").last.map(String.init) ?? model }

    private struct Asked: Equatable { let query: LKModelQuery; let models: Int }

    var body: some View {
        // The failure message is on the stack, so it shows over OpenRouter's list too.
        NavigationStack {
            VStack(spacing: 0) {
                if models != nil {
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
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .navigationDestination(isPresented: $browsing) {
                LKOpenRouterBrowser(models: models, problem: failure, current: current?.model, switching: saving,
                                    retry: { Task { await load() } }) { save($0.id, provider: "openrouter") }
            }
            .task(id: Asked(query: query, models: models?.count ?? 0)) {
                guard query.isSearching, let models else { return }
                let query = query
                let made = await Task.detached(priority: .userInitiated) { LKModelList.catalog(models, query, by: .newest) }.value
                if !Task.isCancelled { found = made }
            }
        }
        .task { await load() }
        .alert("Couldn't Change the Call Model", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    @ViewBuilder
    private var choices: some View {
        if let id = current?.model {
            LKModelInUseCard(title: "In Use for Calls", model: models?.first { $0.id == id } ?? CatalogModel(id: id, name: Self.short(id)),
                             from: nil)
            mainModel
        } else {
            LKModelInUseCard(title: "In Use for Calls", model: CatalogModel(id: "", name: "Main Model"), from: "The same model as chats")
        }
        LKSectionNote("Calls feel fast when the agent starts talking quickly. A quick model here answers words said in calls; typed chats keep \(agentName)'s main model. Same agent, same voice, same tools.")
        LKSectionTitle("Quick Picks")
        if let models {
            ForEach(LKModelList.quickPicks(models).filter { $0.id != current?.model }) { model in
                row(LKModelEntry(model: model, provider: "openrouter"))
            }
            LKModelBrowseCard(count: models.count) { browsing = true }
            LKSectionNote(LKModelText.legend)
        } else if let failure {
            LKEmpty.failed("OpenRouter's List Didn't Load", failure) { Task { await load() } }
        } else {
            LKLoading("Loading OpenRouter's models…")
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
        if let entries = found.first?.entries {
            ForEach(entries) { row($0, showsMaker: true) }
        } else {
            LKModelsNotFound(query: query)
        }
    }

    private func row(_ entry: LKModelEntry, showsMaker: Bool = false) -> some View {
        LKModelRow(entry, showsMaker: showsMaker, isCurrent: entry.model.id == current?.model, busy: saving == entry.model.id) {
            save(entry.model.id, provider: "openrouter")
        }
    }

    private func load() async {
        failure = nil
        do {
            let all = try await gateway.modelCatalog(provider: "openrouter", in: profileId).models
            if all.isEmpty { failure = "OpenRouter didn't answer. Try again in a moment." } else { models = all }
        } catch {
            failure = error.localizedDescription
        }
    }

    private func save(_ model: String, provider: String) {
        guard saving == nil else { return }
        guard model != current?.model else { return dismiss() }  // already the one
        saving = model
        Task {
            defer { saving = nil }
            do {
                let result = try await gateway.setCallModel(model, provider: provider, for: profileId)
                changed(result)
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
