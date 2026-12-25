import SwiftUI

/// Hands-free conversation, full screen like a call (docs/voice.md §3): the agent's face,
/// whether it's listening, thinking or speaking, plain or personality voice, and Mute / End.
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
    private var personality: Bool { voice.style == "personality" }
    private var tint: Color { personality ? LKVoiceBubble.personalityColor : LK.Palette.accent }

    private var status: String {
        switch phase {
        case .starting: return "Starting…"
        case .listening: return isMuted ? "Muted" : "Listening…"
        case .hearing: return "Listening…"
        case .thinking:
            // What the agent is doing, as Hermes says it ("Searching the web…"; owner, 2026-11-22).
            if let doing = gateway.agentActivity[profileId]?.status, !doing.isEmpty { return doing }
            return "Thinking…"
        case .speaking: return live == nil ? "Speaking… talk to interrupt" : "Speaking…"
        case .failed(let reason): return reason
        }
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [tint.opacity(0.35), Color.black], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            // What it's doing, Mute and End stay on screen; the rest scrolls above them when it doesn't fit.
            VStack(spacing: 0) {
                GeometryReader { space in
                    ScrollView {
                        call(small: space.size.height < 500)
                            .frame(maxWidth: .infinity, minHeight: space.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
                }
                Text(status)
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.9))
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.2), value: status)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, LK.Spacing.xl)
                    .padding(.vertical, LK.Spacing.md)
                    .layoutPriority(1)
                HStack(spacing: 56) {
                    callButton(isMuted ? "mic.slash.fill" : "mic.fill",
                               label: isMuted ? "Unmute" : "Mute",
                               fill: isMuted ? .white : .white.opacity(0.18),
                               glyph: isMuted ? .black : .white) {
                        if let live { live.muted.toggle() } else { session.muted.toggle() }
                    }
                    callButton("phone.down.fill", label: "End", fill: LK.Palette.danger, glyph: .white) {
                        dismiss()
                    }
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .padding(.top, LK.Spacing.md)
                .padding(.bottom, LK.Spacing.xl)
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

    /// Who it is, how it answers, and the agent (smaller where there's less room).
    private func call(small: Bool) -> some View {
        VStack(spacing: small ? LK.Spacing.md : LK.Spacing.xl) {
            Text(agentName)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.top, small ? LK.Spacing.sm : LK.Spacing.xl)

            engineMenu

            if engine == "agent", gateway.hermesVoice[profileId]?.available == true {
                Picker("Voice", selection: Binding(get: { voice.style }, set: { style in
                    var updated = voice
                    updated.style = style
                    Task { try? await gateway.setVoiceSettings(updated, for: profileId) }
                })) {
                    Text("Voice").tag("tts")
                    Text("Personality").tag("personality")
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 260)
                .accessibilityLabel("Voice style")
            }

            if engine == "agent" {
                Button {
                    choosingModel = true
                } label: {
                    // Only what's known: until Hermes says which, just "Call model".
                    Label(callModel.map { "Call model: \($0.model.map(LKCallModelSheet.short) ?? "main model")" } ?? "Call model",
                          systemImage: "bolt.fill")
                        .font(LK.Typography.caption)
                        .foregroundStyle(.white.opacity(0.75))
                }
                .accessibilityHint("The faster model this agent answers calls with")
            }

            Spacer(minLength: 0)

            ZStack {
                ForEach(0..<3, id: \.self) { ring in
                    Circle()
                        .stroke(tint.opacity(0.35 - Double(ring) * 0.1), lineWidth: 2)
                        .frame(width: 180 + CGFloat(ring) * 36, height: 180 + CGFloat(ring) * 36)
                        .scaleEffect(ringScale(ring))
                        .animation(.easeOut(duration: 0.12), value: level)
                }
                LKAgentAvatar(id: profileId, palette: gateway.avatarPalettes[profileId], size: 150,
                              working: phase == .thinking || phase == .speaking)
            }
            .scaleEffect(small ? 0.7 : 1)
            .frame(height: small ? 210 : 300)
            .accessibilityHidden(true)

            Spacer(minLength: 0)
        }
    }

    /// Engine: your agent's own voice, GPT-Live or Fish Live 3; kept for this agent until changed, and
    /// switchable during the call (owner, 2026-11-22).
    private var engineMenu: some View {
        Menu {
            ForEach(engines?.engines ?? []) { option in
                Button {
                    switchTo(option.id)
                } label: {
                    if option.id == engine { Label(option.name, systemImage: "checkmark") }
                    else { Text(option.available ? option.name : "\(option.name) — \(option.reason ?? "unavailable")") }
                }
                .disabled(!option.available)
            }
        } label: {
            Label(engines?.engines.first { $0.id == engine }?.name ?? "Your agent", systemImage: "waveform.circle")
                .font(LK.Typography.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.white.opacity(0.12), in: Capsule())
        }
        .accessibilityLabel("Call engine")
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

    private func ringScale(_ ring: Int) -> CGFloat {
        switch phase {
        case .listening, .hearing:
            return 1 + CGFloat(isMuted ? 0 : level) * (0.25 + CGFloat(ring) * 0.1)
        case .speaking:
            return 1.05 + CGFloat(ring) * 0.03
        default:
            return 1
        }
    }

    private func callButton(_ symbol: String, label: String, fill: Color, glyph: Color,
                            action: @escaping () -> Void) -> some View {
        VStack(spacing: LK.Spacing.xs) {
            Button(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(glyph)
                    .frame(width: 72, height: 72)
                    .background(fill, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            Text(label).font(.caption).foregroundStyle(.white.opacity(0.8))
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
    /// OpenRouter's (nil: still on their way, or `failure`).
    @State private var models: [CatalogModel]?
    @State private var failure: String?
    @State private var problem: String?
    @State private var query = LKModelQuery()
    /// nil: still looking.
    @State private var found: [LKModelSection]?
    @State private var browsing = false
    /// From OpenRouter's whole list or a search: asks first, with the price.
    @State private var confirming: CatalogModel?
    /// The model being saved ("" the main one).
    @State private var saving: String?

    static func short(_ model: String) -> String { model.split(separator: "/").last.map(String.init) ?? model }

    /// Whether that's the one answering calls: the same id from another provider isn't. nil: not known yet.
    static func isInUse(_ model: String, _ provider: String, _ inUse: CallModelData?) -> Bool? {
        guard let inUse else { return nil }
        guard let current = inUse.model, !current.isEmpty else { return model.isEmpty }
        return current == model && inUse.provider == provider
    }

    private struct Asked: Equatable { let query: LKModelQuery; let models: Int }

    var body: some View {
        // The question and the failure message is on the stack, so it shows over OpenRouter's list too.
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
                LKOpenRouterBrowser(models: models, problem: failure, current: inUse?.provider == "openrouter" ? inUse?.model : nil, switching: saving,
                                    retry: { Task { await load() } }) { ask($0) }
            }
            .task(id: Asked(query: query, models: models?.count ?? 0)) {
                guard query.isSearching, let models else { return }
                let query = query
                let made = await Task.detached(priority: .userInitiated) { LKModelList.catalog(models, query, by: .newest) }.value
                if !Task.isCancelled { found = made }
            }
        }
        .task { await load() }
        .task { await loadInUse() }
        .alert(confirming.map { "Use \($0.name ?? $0.id) for Calls?" } ?? "",
               isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming) { model in
            Button("Use for Calls") { save(model.id, provider: "openrouter") }
            Button("Cancel", role: .cancel) {}
        } message: { model in
            Text("\(LKModelText.priceToAskAbout(model)) \(agentName) answers calls with it until you change it.")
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
                let known = inUse.provider == "openrouter" ? models?.first { $0.id == id } : nil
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
        if let models {
            ForEach(LKModelList.quickPicks(models).filter { Self.isInUse($0.id, "openrouter", inUse) != true }) { model in
                row(LKModelEntry(model: model, provider: "openrouter")) { save(model.id, provider: "openrouter") }
            }
            LKModelBrowseCard(count: models.count) { browsing = true }
            LKSectionNote(LKModelText.legend)
        } else if let failure {
            LKEmpty.failed("OpenRouter's List Didn't Load", failure) { Task { await load() } }
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // "OpenRouter's" stays whole
        } else {
            LKLoading("Loading OpenRouter's models…")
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
        case let provider?: return "From \(provider)"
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
            ForEach(found.first?.entries ?? []) { entry in row(entry, showsMaker: true) { ask(entry.model) } }
        } else {
            LKLoading("Looking…")
        }
    }

    private func row(_ entry: LKModelEntry, showsMaker: Bool = false, use: @escaping () -> Void) -> some View {
        LKModelRow(entry, showsMaker: showsMaker, isCurrent: Self.isInUse(entry.model.id, entry.provider, inUse) == true,
                   busy: saving == entry.model.id, pick: use)
    }

    private func ask(_ model: CatalogModel) {
        guard saving == nil else { return }
        LKKeyboard.dismiss()
        if Self.isInUse(model.id, "openrouter", inUse) == true { dismiss() } else { confirming = model }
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
            if !Task.isCancelled { inUseProblem = error.localizedDescription }
        }
    }

    private func load() async {
        failure = nil
        do {
            let all = LKModelList.chatting(try await gateway.modelCatalog(provider: "openrouter", in: profileId).models)
            if all.isEmpty { failure = "OpenRouter didn't answer. Try again in a moment." } else { models = all }
        } catch {
            failure = error.localizedDescription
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
                problem = Self.why(error.localizedDescription, model)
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
