import SwiftUI

/// Setup's pages after pairing (docs/setup-wizard.md): Checking, choosing an AI model when it's needed, and what the
/// agents can do. Open until they're done; closing Lekora comes back to Checking.
struct SetupPagesView: View {
    @ObservedObject var gateway: GatewayClient
    /// One of several instances: the welcome isn't counted.
    var adding = false

    var body: some View {
        SetupPagesStack(gateway: gateway, model: gateway.setupPages, adding: adding)
    }
}

private struct SetupPagesStack: View {
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var model: SetupModel
    let adding: Bool

    private var steps: Int { adding ? 5 : 6 }

    var body: some View {
        NavigationStack(path: $model.path) {
            SetupCheckingPage(gateway: gateway, model: model)
                .setupStep(steps, of: steps)
                .navigationDestination(for: SetupStep.self) { step in
                    SetupStepPage(step: step, gateway: gateway, model: model, inSetup: true) { model.showExtras() }
                        .setupStep(steps, of: steps)
                }
        }
        .tint(LK.Palette.accent)
        // The connection dropped: keep trying, whatever page is open.
        .task {
            while (try? await Task.sleep(nanoseconds: 2_000_000_000)) != nil, !Task.isCancelled {
                switch gateway.state {
                case .disconnected: Task { await gateway.resumeSavedSession() }
                case .error where gateway.retryDue: Task { await gateway.resumeSavedSession() }
                default: break
                }
            }
        }
        .overlay {
            if gateway.isForgetting { LKBlockingProgress("Forgetting \(InstanceWords.name(gateway))…") }
        }
    }
}

/// Setup's pages for an instance among others, and then choosing its agents: one sheet for both.
struct SetupInstanceSheet: View {
    @ObservedObject var gateway: GatewayClient

    var body: some View {
        if gateway.isSettingUp {
            SetupPagesView(gateway: gateway, adding: true)
        } else {
            ChooseProfilesView(gateway: gateway, mode: .setup)
        }
    }
}

/// Set Up a Model, from a chat whose agent has none: the same pages, from Provider to the test message.
struct SetupModelSheet: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    @StateObject private var model: SetupModel
    @Environment(\.dismiss) private var dismiss

    init(gateway: GatewayClient, profileId: String) {
        self.gateway = gateway
        self.profileId = profileId
        _model = StateObject(wrappedValue: SetupModel(gateway: gateway))
    }

    var body: some View {
        NavigationStack(path: $model.path) {
            SetupProvidersPage(gateway: gateway, model: model, inSetup: false) {}
                .navigationTitle("Set Up a Model")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { cancel }
                .navigationDestination(for: SetupStep.self) { step in
                    SetupStepPage(step: step, gateway: gateway, model: model, inSetup: false) { dismiss() }
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { cancel }
                }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // words stay whole
        .tint(LK.Palette.accent)
        .task {
            model.aim(at: [profileId])
            await model.loadStatus()
            if model.path.isEmpty { model.aim(at: [profileId]) }  // not once a key may have been saved
        }
    }

    private var cancel: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) { Button("Cancel") { dismiss() } }
    }
}

/// In a chat whose agent can't answer yet: no AI model, or one whose provider isn't set up.
struct SetupNoModelCard: View {
    let agent: SetupAgent
    let action: () -> Void

    var body: some View {
        SetupResultCard(symbol: "sparkles", tint: LK.Palette.warning,
                        title: agent.readiness == .noKey ? "\(agent.name)'s Model Isn't Set Up" : "\(agent.name) Has No Model Yet",
                        words: agent.readiness == .noKey ? SetupWords.needsProvider(agent)
                            : "It needs an AI model to think with before it can answer you.") {
            LKPillButton("Set Up a Model", filled: true, action: action)
        }
    }
}

/// A chat's part of that: asks whether its agent has an AI model that's set up, and opens Set Up a Model.
struct SetsUpModel: ViewModifier {
    @ObservedObject var gateway: GatewayClient
    /// nil in a group.
    let agent: String?
    @Binding var settingUp: SetupAgent?

    func body(content: Content) -> some View {
        content
            .task(id: "\(agent ?? "")|\(gateway.isOnline)|\(gateway.keysChanges)") {
                if let agent { await gateway.loadSetupAgent(agent) }
            }
            .sheet(item: $settingUp) { SetupModelSheet(gateway: gateway, profileId: $0.profile_id) }
    }
}

/// The page for a step.
private struct SetupStepPage: View {
    let step: SetupStep
    let gateway: GatewayClient
    let model: SetupModel
    let inSetup: Bool
    /// The model answers, or it's left for later.
    let done: () -> Void

    var body: some View {
        switch step {
        case .providers: SetupProvidersPage(gateway: gateway, model: model, inSetup: inSetup, done: done)
        case .key(let provider): SetupKeyPage(gateway: gateway, model: model, provider: provider)
        case .signIn(let provider): SetupSignInPage(gateway: gateway, model: model, provider: provider)
        case .address(let provider): SetupAddressPage(gateway: gateway, model: model, provider: provider)
        case .terminal(let provider): SetupTerminalPage(gateway: gateway, model: model, provider: provider)
        case .models(let provider): SetupModelsPage(gateway: gateway, model: model, provider: provider, done: done)
        case .extras: SetupExtrasPage(gateway: gateway, model: model)
        }
    }
}

// MARK: - 6. Checking

private struct SetupCheckingPage: View {
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var model: SetupModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmingForget = false

    private struct Row: Identifiable {
        let title: String
        let detail: String
        var isFine = true
        var id: String { title }
    }

    /// What's known so far, in the order it's ticked.
    private var known: [Row] {
        guard gateway.isOnline || model.status != nil else { return [] }
        var rows = [
            Row(title: "Connected", detail: SetupWords.connected(via: gateway.connectedVia, own: gateway.savedHost?.ownEndpoint)),
            Row(title: "Encrypted", detail: "Only you can read it"),
        ]
        if let status = model.status {
            rows.append(Row(title: "Hermes", detail: status.hermes.flatMap { $0.isEmpty ? nil : "Version \($0)" } ?? "Running"))
            rows.append(Row(title: "Lekora on Hermes", detail: status.plugin.flatMap { $0.isEmpty ? nil : "Version \($0)" } ?? "Running"))
            rows.append(Row(title: status.agents.count == 1 ? "Agent" : "Agents", detail: SetupWords.agents(status.agents.map(\.name)),
                            isFine: !status.agents.isEmpty))
            rows.append(aiRow(status.agents))
        }
        return rows
    }

    private func aiRow(_ agents: [SetupAgent]) -> Row {
        switch SetupFinding.of(agents) {
        case .none: return Row(title: "AI Model", detail: "Not set up yet", isFine: false)
        case .needsProvider: return Row(title: "AI Model", detail: "Needs its provider", isFine: false)
        case .found(let groups, let missing):
            if hasFailed { return Row(title: "AI Model", detail: "Didn't answer", isFine: false) }
            let detail = groups.count == 1 ? SetupWords.model(groups[0].model) : "\(groups.count) models"
            return Row(title: "AI Model", detail: missing.isEmpty ? detail : "Missing for \(missing.count)", isFine: missing.isEmpty)
        }
    }

    /// The test message got no answer: its reason takes the place of what was found, and nothing looks finished.
    private var hasFailed: Bool {
        if case .failed = model.work { return true }
        return false
    }

    private static let titles = ["Connected", "Encrypted", "Hermes", "Lekora on Hermes", "Agents", "AI Model"]
    private var isChecked: Bool { model.ticked >= Self.titles.count && model.status != nil }
    private var trouble: ReconnectWords.Trouble? {
        guard gateway.lastTryFailed || InstanceWords.health(gateway.state) == .down else { return nil }
        return ReconnectWords.trouble(gateway.state, name: InstanceWords.name(gateway))
    }

    var body: some View {
        LKPage {
            SetupHeader(symbol: header.symbol, title: header.title, words: header.words, tint: header.tint)
            if let trouble {
                troubleCard(trouble)
            } else {
                rowsCard
                if let problem = model.statusProblem {
                    SetupResultCard(symbol: "exclamationmark.triangle.fill", tint: LK.Palette.warning,
                                    title: "Couldn't Check the AI Model", words: problem)
                }
                if isChecked {
                    if !hasFailed { findingCard }
                    SetupTestCard(work: model.work)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: model.ticked)
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: model.work)
        .lkBottomBar { buttons }
        .task(id: gateway.isOnline) { await model.loadStatus() }
        .task(id: "\(known.count)|\(trouble == nil)") { await tick() }
        .onChange(of: model.work) { _, work in
            if let said = SetupTestCard.spoken(work) { LKSpoken.now(said) }
        }
        .onChange(of: isChecked) { _, checked in
            if checked { LKSpoken.now("\(header.title). \(header.words ?? "")") }
        }
        .alert("Start Over?", isPresented: $confirmingForget) {
            Button("Start Over", role: .destructive) { Task { await gateway.forgetHost() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This iPhone forgets \(InstanceWords.name(gateway)). You'll need a new code to pair again.")
        }
    }

    /// One row at a time, so each can be read.
    private func tick() async {
        guard trouble == nil else { return }
        while model.ticked < known.count, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if !Task.isCancelled { model.ticked += 1 }
        }
    }

    private var header: (symbol: String, title: String, words: String?, tint: Color) {
        if trouble != nil { return ("wifi.slash", "Not Connected", nil, LK.Palette.warning) }
        guard isChecked, let finding = model.finding else {
            return ("checklist", "Checking Everything", "This takes a few seconds.", LK.Palette.accent)
        }
        switch finding {
        case .found(_, let missing) where missing.isEmpty && !hasFailed: return ("checkmark", "You're Connected", nil, LK.Palette.success)
        default: return ("sparkles", "One Thing Left", nil, LK.Palette.accent)
        }
    }

    private var rowsCard: some View {
        let known = known
        return LKRowsCard {
            ForEach(Self.titles.indices, id: \.self) { index in
                let row = index < model.ticked && index < known.count ? known[index] : nil
                SetupCheckRow(title: row?.title ?? Self.titles[index], detail: row?.detail,
                              state: row.map { $0.isFine ? .fine : .attention }
                                  ?? (index == model.ticked && model.statusProblem == nil ? .checking : .waiting))
            }
        }
    }

    @ViewBuilder
    private var findingCard: some View {
        switch model.finding {
        case .found(let groups, let missing):
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                if groups.count == 1, let agent = groups[0].agents.first {
                    Text("I found \(SetupWords.from(agent)).").font(LK.Typography.headline)
                } else {
                    Text("I found these models:").font(LK.Typography.headline)
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(SetupWords.from(group.agents[0])).font(LK.Typography.body)
                            Text(SetupWords.agents(group.agents.map(\.name)))
                                .font(LK.Typography.subheadline).foregroundStyle(LK.Palette.quietText)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                if !missing.isEmpty { Text(SetupWords.noModel(for: missing.map(\.name))).font(LK.Typography.callout) }
                if missing.isEmpty, model.work == .idle {
                    Text("Lekora sends one short message to make sure it answers.")
                        .font(LK.Typography.subheadline).foregroundStyle(LK.Palette.quietText)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .lkSoftCard(padding: 16)
        case .needsProvider(let agent): words(SetupWords.needsProvider(agent))
        case .some(.none): words(SetupWords.noModel)
        case nil: EmptyView()
        }
    }

    private func words(_ text: String) -> some View {
        Text(text).font(LK.Typography.callout).fixedSize(horizontal: false, vertical: true).lkSoftCard(padding: 16)
    }

    private func troubleCard(_ trouble: ReconnectWords.Trouble) -> some View {
        SetupResultCard(symbol: "exclamationmark.triangle.fill", tint: LK.Palette.warning, title: trouble.title, words: trouble.words) {
            if trouble.networkMightHelp { LKTailscaleHelp(endpoints: gateway.savedHost?.endpoints ?? []) }
        }
    }

    // MARK: What to do next

    /// One agent of each model: that's what's tested.
    private var onePerModel: [String] {
        if case .found(let groups, _) = model.finding { return groups.compactMap { $0.agents.first?.profile_id } }
        return []
    }

    private func changeModel() { model.chooseProvider(changing: model.agents.map(\.profile_id)) }

    @ViewBuilder
    private var buttons: some View {
        if trouble != nil || !gateway.isOnline && model.status != nil {
            let working = InstanceWords.health(gateway.state) == .connecting
            LKPrimaryButton(working ? "Trying…" : "Try Again", systemImage: "arrow.clockwise") {
                Task { await gateway.resumeSavedSession() }
            }
            .disabled(working)
            SetupQuietButton("Start Over") { confirmingForget = true }
        } else if model.statusProblem != nil {
            LKPrimaryButton("Try Again", systemImage: "arrow.clockwise") { Task { await model.loadStatus() } }
            SetupQuietButton("Continue Without Checking") { gateway.finishSetup() }
        } else if isChecked, let finding = model.finding {
            switch finding {
            case .none:
                LKPrimaryButton("Choose a Provider") { model.chooseProvider() }
            case .needsProvider(let agent):
                LKPrimaryButton(agent.provider_name.isEmpty ? "Set It Up" : "Set Up \(agent.provider_name)") {
                    Task { await model.connect(agent.provider, for: []) }
                }
                LKSecondaryButton("Use Something Else") { model.chooseProvider() }
            case .found(_, let missing) where !missing.isEmpty:
                LKPrimaryButton(missing.count == 1 ? "Set Up \(missing[0].name)" : "Choose a Provider") { model.chooseProvider() }
                SetupQuietButton("Continue Without") { model.showExtras() }
            case .found: testButtons
            }
        }
    }

    @ViewBuilder
    private var testButtons: some View {
        switch model.work {
        case .answered:
            LKPrimaryButton("Continue") { model.showExtras() }
        case .failed(let problem):
            switch problem.next {
            case .newKey:
                LKPrimaryButton("Set It Up Again") {
                    guard let agent = model.tested else { return changeModel() }
                    Task { await model.connect(agent.provider, for: sharing(agent)) }
                }
            case .anotherModel:
                LKPrimaryButton("Choose Another Model") {
                    guard let agent = model.tested else { return changeModel() }
                    Task { await model.chooseModel(of: agent.provider, for: sharing(agent)) }
                }
            case .tryAgain:
                LKPrimaryButton("Try Again", systemImage: "arrow.clockwise") { Task { await model.test(onePerModel) } }
            }
            LKSecondaryButton("Use Something Else", action: changeModel)
            SetupQuietButton("Continue Anyway") { model.showExtras() }
        default:
            LKPrimaryButton(model.work.isBusy ? "Testing…" : onePerModel.count > 1 ? "Use These" : "Use This") {
                Task { await model.test(onePerModel) }
            }
            .disabled(model.work.isBusy)
            LKSecondaryButton("Use Something Else", action: changeModel).disabled(model.work.isBusy)
        }
    }

    /// The agents with the same model as this one.
    private func sharing(_ agent: SetupAgent) -> [String] {
        model.agents.filter { $0.provider == agent.provider && $0.model == agent.model }.map(\.profile_id)
    }
}

/// A thing that's checked: what it is, what was found, and its tick.
private struct SetupCheckRow: View {
    enum Look { case waiting, checking, fine, attention }

    let title: String
    let detail: String?
    let state: Look

    var body: some View {
        HStack(spacing: LK.Spacing.md) {
            mark.frame(width: 24).dynamicTypeSize(...DynamicTypeSize.accessibility1)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: LK.Spacing.md) {
                    name.fixedSize()
                    Spacer(minLength: 0)
                    found.fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    name
                    found
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minHeight: 42)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(state == .waiting || state == .checking ? "Checking" : detail ?? "")
    }

    private var name: some View {
        Text(title).font(LK.Typography.body).foregroundStyle(state == .waiting ? .secondary : .primary)
    }

    private var found: some View {
        Text(detail ?? "").font(LK.Typography.subheadline)
            .foregroundStyle(state == .attention ? AnyShapeStyle(LK.Palette.warning) : AnyShapeStyle(LK.Palette.quietText))
    }

    @ViewBuilder
    private var mark: some View {
        switch state {
        case .waiting: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .checking: ProgressView()
        case .fine: Image(systemName: "checkmark.circle.fill").foregroundStyle(LK.Palette.success)
        case .attention: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(LK.Palette.warning)
        }
    }
}

// MARK: - 10. What You Can Do

private struct SetupExtrasPage: View {
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var model: SetupModel
    /// Keys, for its own editor: locked like the Keys screen.
    @StateObject private var keys: KeysModel
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var toast: LKToast?
    /// Adding a key is opening.
    @State private var opening = false

    init(gateway: GatewayClient, model: SetupModel) {
        self.gateway = gateway
        self.model = model
        _keys = StateObject(wrappedValue: KeysModel(gateway: gateway))
    }

    private struct Known: Identifiable {
        let extra: SetupExtra
        let words: SetupWords.Extra
        var id: String { extra.id }
    }

    private var extras: [Known] {
        (model.status?.extras ?? []).compactMap { extra in SetupWords.extra(extra.id).map { Known(extra: extra, words: $0) } }
    }
    private var ready: [SetupAgent] { model.agents.filter { $0.readiness == .ready } }
    private var waitsForRestart: Bool { keys.reports.values.contains { !$0.restart.isEmpty } }

    var body: some View {
        let on = extras.filter(\.extra.on), off = extras.filter { !$0.extra.on }
        LKPage {
            SetupHeader(symbol: "sparkles", title: "What You Can Do", words: "Add these now, or any time with \(SetupWords.keysPlace).")
            SetupOfflineNotice(gateway: gateway)
            if !ready.isEmpty || !on.isEmpty {
                LKSectionTitle("Works Now")
                LKRowsCard {
                    if !ready.isEmpty {
                        row("Chats", "bubble.left.and.text.bubble.right", "Your agents answer you, with files, photos, projects and scheduled jobs.") { tick }
                        row("Voice", "mic", "Voice memos, spoken replies and calls.") { tick }
                    }
                    ForEach(on) { known in
                        row(known.words.title, known.words.symbol, by(known.extra)) { tick }
                    }
                }
            }
            if ready.isEmpty || !off.isEmpty {
                LKSectionTitle("Add Later")
                LKRowsCard {
                    if ready.isEmpty {
                        row("AI Model", "brain", "Your agents can't reply until you add one.") {
                            LKPillButton("Set Up") { model.chooseProvider() }.accessibilityLabel("Set up a model")
                        }
                    }
                    ForEach(off) { known in
                        row(known.words.title, known.words.symbol, known.words.without) {
                            if gateway.hasKeys { addButton(known.words) }
                        }
                    }
                }
            }
            if waitsForRestart { HermesRestartSection(gateway: gateway) }
        }
        .lkBottomBar { LKPrimaryButton("Continue") { gateway.finishSetup() } }
        .lkToast($toast, above: 84)
        .task(id: "\(gateway.isOnline)|\(gateway.keysChanges)") { await model.loadStatus() }
        .sheet(isPresented: Binding(get: { keys.isUnlocked && keys.draft != nil }, set: { if !$0 { keys.draft = nil } })) {
            KeyEditorView(gateway: gateway, model: keys) { toast = LKToast(text: $0) }
        }
        .onDisappear { keys.lock() }
    }

    private func by(_ extra: SetupExtra) -> String {
        guard let names = extra.by, !names.isEmpty else { return "Ready to use." }
        return "With \(names.formatted(.list(type: .and)))."
    }

    /// What it is, and at the end its tick or its button (under it with the largest text).
    private func row<End: View>(_ title: String, _ symbol: String, _ words: String, @ViewBuilder end: () -> End) -> some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: LK.Spacing.xs)) : AnyLayout(HStackLayout(spacing: LK.Spacing.sm))
        return layout {
            SetupIconRow(symbol: symbol, size: 38) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(LK.Typography.headline)
                    Text(words).font(LK.Typography.subheadline).foregroundStyle(LK.Palette.quietText)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            end()
        }
        .padding(.vertical, 8)
    }

    private var tick: some View {
        Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(LK.Palette.success)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityHidden(true)  // the part it's in says so
    }

    /// One service: its key. Several: which one.
    @ViewBuilder
    private func addButton(_ words: SetupWords.Extra) -> some View {
        Group {
            if words.services.count == 1 {
                LKPillButton("Add", systemImage: "plus") { add(words.services[0]) }
            } else {
                Menu {
                    ForEach(words.services) { service in Button(service.name) { add(service) } }
                } label: {
                    LKPillLabel("Add", systemImage: "plus")
                }
                .buttonStyle(.lkPressable)
            }
        }
        .disabled(!gateway.isOnline || opening)
        .accessibilityLabel("Add a key for \(words.title)")
    }

    private func add(_ service: SetupWords.Extra.Service) {
        opening = true
        Task {
            defer { opening = false }
            await keys.unlock()
            guard keys.isUnlocked else {
                if let problem = keys.lockProblem { toast = LKToast(text: problem) }
                return
            }
            let problem = await keys.load()
            guard let key = service.keys.lazy.compactMap({ name in keys.key(name) }).first else {
                toast = LKToast(text: problem ?? "Add it later with \(SetupWords.keysPlace).")
                return
            }
            keys.draft = KeyDraft(key: key, agents: KeysList.ticked(key, agents: keys.agents))
        }
    }
}
