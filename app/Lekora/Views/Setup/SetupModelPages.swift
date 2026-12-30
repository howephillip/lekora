import SwiftUI

// Choosing an AI model (docs/setup-wizard.md, pages 7 to 9): who runs it, connecting to them, and which one.

// MARK: - 7. Provider

struct SetupProvidersPage: View {
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var model: SetupModel
    /// In the wizard, which can be finished without one.
    let inSetup: Bool
    let done: () -> Void
    @State private var query = ""
    @State private var askingToFinish = false

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    /// No agent can answer yet.
    private var hasNone: Bool { !model.agents.contains { $0.readiness == .ready } }

    var body: some View {
        LKPage(spacing: LK.Spacing.sm) {
            SetupHeader(symbol: "sparkles", title: "Choose a Provider",
                        words: "Your agents think with a provider's AI model. Pick one you have an account with.")
            SetupOfflineNotice(gateway: gateway)
            if let providers = model.providers {
                let found = SetupWords.matching(providers, query)
                let popular = found.filter { $0.popular == true }, rest = found.filter { $0.popular != true }
                LKSearchField("Search providers", text: $query)
                if found.isEmpty {
                    LKSectionNote("No provider called “\(query.trimmingCharacters(in: .whitespaces))”.")
                }
                if !popular.isEmpty {
                    if !searching { LKSectionTitle("Popular") }
                    ForEach(popular) { row($0) }
                }
                if !rest.isEmpty {
                    if !searching { LKSectionTitle("All Providers") }
                    ForEach(rest) { row($0) }
                }
            } else if let problem = model.providersProblem {
                LKEmpty("Couldn't Load the Providers", problem, symbol: "exclamationmark.triangle", tint: LK.Palette.warning,
                        button: "Try Again") { Task { await model.loadProviders() } }
            } else {
                LKLoading()
            }
        }
        .lkBottomBar {
            // Out of the way of what was found, above the keyboard.
            if inSetup, hasNone, !searching { LKSecondaryButton("Finish Without a Model") { askingToFinish = true } }
        }
        .task(id: gateway.isOnline) { await model.loadProviders() }
        .alert("Finish Without a Model?", isPresented: $askingToFinish) {
            Button("Finish", action: done)
            Button("Go Back", role: .cancel) {}
        } message: {
            Text(SetupWords.finishWithout)
        }
    }

    private func row(_ provider: SetupProvider) -> some View {
        Button {
            LKKeyboard.dismiss()
            model.open(provider)
        } label: {
            HStack(spacing: LK.Spacing.md) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.name).font(LK.Typography.headline).foregroundStyle(.primary)
                    Text(SetupWords.how(provider)).font(LK.Typography.subheadline).foregroundStyle(LK.Palette.quietText)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                if provider.isReady { LKTag("Ready", symbol: "checkmark", tint: LK.Palette.success) }
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .lkSoftCard(padding: 14)
        }
        .buttonStyle(.lkPressable)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - 8. Key

struct SetupKeyPage: View {
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var model: SetupModel
    let provider: SetupProvider
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    /// The key, only while it's in the field: gone when it's sent, when the page goes, and when Lekora does.
    @State private var value = ""
    @State private var saving = false
    @State private var problem: String?
    @FocusState private var typing: Bool

    private var isEmpty: Bool { KeysText.sent(value).isEmpty }

    var body: some View {
        LKPage {
            SetupHeader(symbol: "key", title: "Add Your \(provider.name) Key",
                        words: "A key lets your agents use your \(provider.name) account.")
            SetupOfflineNotice(gateway: gateway)
            if let page = SetupLinks.safe(provider.url) {
                VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                    Text("1. Get a Key").font(LK.Typography.headline)
                    Text("Sign in on their website, make a new key and copy it.")
                        .font(LK.Typography.subheadline).foregroundStyle(LK.Palette.quietText)
                    LKPillButton("Get a Key", systemImage: "arrow.up.forward.square") { openURL(page) }
                        .accessibilityHint("Opens \(page.host() ?? "their website")")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .lkSoftCard(padding: 16)
            }
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                SetupField(title: SetupLinks.safe(provider.url) == nil ? "Your Key" : "2. Paste It Here", words: SetupWords.keptOnHermes) {
                    SecureField("API key", text: $value)
                        .focused($typing)
                        .vaultTyping()
                        .submitLabel(.done)
                        .onSubmit(save)
                        .accessibilityLabel("API key")
                }
                // iOS' own button: it reads the clipboard only when tapped, and needs no permission question.
                PasteButton(payloadType: String.self) { copied in
                    let text = copied.first ?? ""
                    Task { @MainActor in value = text }
                }
                .labelStyle(.titleAndIcon)
                .buttonBorderShape(.capsule)
                .tint(LK.Palette.accent)
                if let problem { SetupComplaint(problem) }
            }
            .lkSoftCard(padding: 16)
            LKSectionNote("\(provider.name) may charge your account for what your agents use.")
        }
        .disabled(saving)
        .lkBottomBar {
            LKPrimaryButton(saving ? "Checking the Key…" : "Save Key", action: save)
                .disabled(isEmpty || saving || !gateway.isOnline)
        }
        .navigationBarBackButtonHidden(saving)
        .onChange(of: value) { _, now in
            if !now.isEmpty { problem = nil }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { value = "" }
        }
        .onDisappear { value = "" }
    }

    private func save() {
        let key = KeysText.sent(value)
        guard !key.isEmpty, !saving, gateway.isOnline else { return }
        if let wrong = KeysText.valueProblem(key, for: provider.key_name ?? "") {
            problem = wrong
            LKSpoken.now(wrong)
            return
        }
        typing = false
        saving = true
        value = ""
        Task {
            let went = await model.saveKey(key, for: provider)
            saving = false
            problem = went
            if let went { LKSpoken.now(went) }
        }
    }
}

// MARK: - 8. Sign in

struct SetupSignInPage: View {
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var model: SetupModel
    let provider: SetupProvider
    @Environment(\.openURL) private var openURL
    @State private var signIn: SetupSignIn?
    @State private var problem: String?
    @State private var opened = false
    /// Counts codes asked for.
    @State private var tries = 0
    /// Signed in: this page is on its way out.
    @State private var finished = false

    var body: some View {
        LKPage {
            SetupHeader(symbol: "person.badge.key", title: "Sign In to \(provider.name)",
                        words: "Copy this code, sign in on their page, and enter it there.")
            SetupOfflineNotice(gateway: gateway)
            if let problem {
                SetupResultCard(symbol: "exclamationmark.triangle.fill", tint: LK.Palette.warning, title: "Not Signed In Yet", words: problem)
            } else if let signIn {
                VStack(spacing: LK.Spacing.md) {
                    if !signIn.code.isEmpty {
                        Text(signIn.code)
                            .font(.system(.largeTitle, design: .monospaced).weight(.bold))
                            .minimumScaleFactor(0.4).lineLimit(1)
                            .accessibilityLabel("Your code: " + signIn.code.map(String.init).joined(separator: " "))
                    }
                    if opened {
                        HStack(spacing: LK.Spacing.sm) {
                            ProgressView()
                            Text("Waiting for you to sign in…").font(LK.Typography.subheadline).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, LK.Spacing.sm)
                .lkSoftCard(padding: 16)
                LKSectionNote(SetupWords.codeLasts(signIn.expires_in) + " Your sign-in is kept on your Hermes, not on this iPhone.")
            } else {
                LKLoading("Getting a code…")
            }
        }
        .lkBottomBar {
            if problem != nil {
                LKPrimaryButton("Get a New Code", systemImage: "arrow.clockwise") {
                    problem = nil
                    tries += 1
                }
                .disabled(!gateway.isOnline)
            } else if let signIn {
                LKPrimaryButton(signIn.code.isEmpty ? "Open Their Page" : "Copy Code and Open") { open(signIn) }
            }
        }
        // Asks again only for a new code: coming back from Safari keeps this one.
        .task(id: "\(tries)|\(gateway.isOnline)") { await start() }
        .task(id: signIn?.session) { await wait() }
        .onDisappear {
            guard let session = signIn?.session else { return }
            signIn = nil
            Task { await gateway.cancelSetupSignIn(session) }
        }
    }

    private func start() async {
        guard gateway.isOnline, signIn == nil, problem == nil, !finished else { return }
        opened = false
        do {
            let got = try await gateway.setupSignIn(provider.id, for: model.targets)
            guard !Task.isCancelled else {
                Task { await gateway.cancelSetupSignIn(got.session) }
                return
            }
            if SetupLinks.safe(got.url) == nil {
                Task { await gateway.cancelSetupSignIn(got.session) }
                fail("Hermes gave a page Lekora won't open, because it isn't secure. Choose another provider.")
            } else {
                signIn = got
            }
        } catch {
            if !Task.isCancelled { fail(SetupWords.failure(error)) }
        }
    }

    private func fail(_ words: String) {
        signIn = nil
        problem = words
        LKSpoken.now(words)
    }

    /// Asks every few seconds whether it's done. A dropped connection is only waited out.
    private func wait() async {
        guard let session = signIn?.session else { return }
        while (try? await Task.sleep(nanoseconds: 2_500_000_000)) != nil, !Task.isCancelled {
            guard gateway.isOnline else { continue }
            do {
                let answer = try await gateway.setupSignInStatus(session)
                guard signIn?.session == session else { return }
                switch answer.state {
                case "waiting": continue
                case "done":
                    finished = true
                    signIn = nil  // nothing to cancel
                    LKSpoken.now("Signed in.")
                    model.connected(provider)
                    return
                case "expired": return fail(answer.reason.map(SetupWords.sentence) ?? "The code ran out. Get a new one.")
                default: return fail(answer.reason.map(SetupWords.sentence) ?? "The sign-in didn't go through. Try again.")
                }
            } catch {
                guard let refusal = error as? HostError, !["DISCONNECTED", "TIMEOUT"].contains(refusal.code) else { continue }
                if signIn?.session == session { return fail(SetupWords.failure(refusal)) }
            }
        }
    }

    private func open(_ signIn: SetupSignIn) {
        guard let page = SetupLinks.safe(signIn.url) else { return }
        if !signIn.code.isEmpty {
            // Only this iPhone's clipboard, and only as long as the code works.
            UIPasteboard.general.setItems([["public.utf8-plain-text": signIn.code]],
                                          options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(signIn.expires_in ?? 600)])
        }
        opened = true
        openURL(page)
    }
}

// MARK: - 8. A server of your own

struct SetupAddressPage: View {
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var model: SetupModel
    let provider: SetupProvider
    @State private var address = ""
    @State private var asking = false
    @State private var problem: String?
    @FocusState private var typing: Bool

    private var isEmpty: Bool { address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        LKPage {
            SetupHeader(symbol: "desktopcomputer", title: "Your Own Model Server",
                        words: "For Ollama, LM Studio or another app that runs models on your own computer.")
            SetupOfflineNotice(gateway: gateway)
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                SetupField(title: "Address", words: "Localhost means the computer Hermes runs on.") {
                    TextField("http://localhost:11434/v1", text: $address)
                        .focused($typing)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.continue)
                        .onSubmit(go)
                        .accessibilityLabel("Address")
                }
                LKFlow {
                    LKPillButton("Ollama") { address = "http://localhost:11434/v1" }
                        .accessibilityLabel("Use Ollama's usual address")
                    LKPillButton("LM Studio") { address = "http://localhost:1234/v1" }
                        .accessibilityLabel("Use LM Studio's usual address")
                }
                if let problem { SetupComplaint(problem) }
            }
            .lkSoftCard(padding: 16)
        }
        .disabled(asking)
        .lkBottomBar {
            LKPrimaryButton(asking ? "Looking…" : "Continue", action: go).disabled(isEmpty || asking || !gateway.isOnline)
        }
        .navigationBarBackButtonHidden(asking)
        .onChange(of: address) { _, _ in problem = nil }
        .onDisappear { address = "" }
    }

    private func go() {
        guard !isEmpty, !asking, gateway.isOnline else { return }
        typing = false
        asking = true
        problem = nil
        Task {
            let went = await model.connectServer(address.trimmingCharacters(in: .whitespacesAndNewlines), for: provider)
            asking = false
            problem = went
            if let went { LKSpoken.now(went) }
        }
    }
}

// MARK: - 8. Only in the terminal

struct SetupTerminalPage: View {
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var model: SetupModel
    let provider: SetupProvider
    @State private var checking = false
    @State private var problem: String?

    var body: some View {
        LKPage {
            SetupHeader(symbol: "terminal", title: "Set Up \(provider.name)",
                        words: "Hermes can only set this one up on its own computer. Run this there and choose \(provider.name):")
            SetupOfflineNotice(gateway: gateway)
            SetupCommand(SetupWords.modelCommand, share: true).lkSoftCard(padding: 16)
            if let problem { SetupComplaint(problem).lkSoftCard(padding: 16, tint: LK.Palette.warning) }
        }
        .lkBottomBar {
            LKPrimaryButton(checking ? "Checking…" : "Check Again", systemImage: "arrow.clockwise", action: check)
                .disabled(checking || !gateway.isOnline)
        }
    }

    private func check() {
        checking = true
        problem = nil
        Task {
            await model.loadStatus()
            await model.loadProviders()
            checking = false
            if model.providers?.first(where: { $0.id == provider.id })?.isReady == true {
                model.connected(provider)
            } else {
                let words = model.providersProblem ?? "\(provider.name) isn't set up on Hermes yet."
                problem = words
                LKSpoken.now(words)
            }
        }
    }
}

// MARK: - 9. Model

struct SetupModelsPage: View {
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var model: SetupModel
    let provider: SetupProvider
    /// The model answered, or it's left at that.
    let done: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var models: [SetupModelChoice]?
    @State private var problem: String?
    @State private var chosen: String?
    @State private var query = ""

    var body: some View {
        ScrollViewReader { page in
            LKPage(spacing: LK.Spacing.sm) {
                SetupHeader(symbol: "brain", title: "Choose a Model", words: who).id("top")
                SetupOfflineNotice(gateway: gateway)
                if let note = model.note { LKNotice(.info, note) }
                SetupTestCard(work: model.work)
                if model.work == .needsRestart {
                    restartCard
                } else if case .answered = model.work {
                    EmptyView()
                } else if !model.work.isBusy {
                    list
                }
            }
            .onChange(of: model.work) { _, work in
                withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.appear)) { page.scrollTo("top", anchor: .top) }
                if let said = SetupTestCard.spoken(work) { LKSpoken.now(said) }
            }
        }
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: model.work)
        .lkBottomBar { buttons }
        .navigationBarBackButtonHidden(model.work.isBusy)
        .task(id: "\(gateway.isOnline)|\(model.connections)") { await load() }
    }

    private var who: String {
        let names = model.targets.map(model.agentName)
        if names.count > 1, names.count == model.agents.count { return "For all your agents. You can change it per agent later." }
        if provider.way == .address { return names.isEmpty ? "On your own computer." : "For \(SetupWords.agents(names)), on your own computer." }
        return names.isEmpty ? "From \(provider.name)." : "For \(SetupWords.agents(names)), from \(provider.name)."
    }

    // MARK: The models

    @ViewBuilder
    private var list: some View {
        if let models {
            if models.isEmpty {
                LKEmpty("No Models Yet", "\(provider.name) didn't list any models that can chat.", symbol: "questionmark.circle",
                        tint: LK.Palette.warning, button: "Try Again") { Task { await load(again: true) } }
            } else {
                let found = models.filter { LKModelText.matches(query, in: [$0.name, $0.id]) }
                let first = found.filter(\.recommended), rest = found.filter { !$0.recommended }
                if models.count > 8 { LKSearchField("Search models", text: $query) }
                if found.isEmpty { LKSectionNote("No model called “\(query.trimmingCharacters(in: .whitespaces))”.") }
                if !first.isEmpty {
                    LKSectionTitle("Recommended")
                    ForEach(first) { row($0) }
                }
                if !rest.isEmpty {
                    if !first.isEmpty { LKSectionTitle("More Models") }
                    ForEach(rest) { row($0) }
                }
            }
        } else if let problem {
            LKEmpty("Couldn't Load the Models", problem, symbol: "exclamationmark.triangle", tint: LK.Palette.warning,
                    button: "Try Again") { Task { await load(again: true) } }
        } else {
            LKLoading()
        }
    }

    private func row(_ choice: SetupModelChoice) -> some View {
        let on = chosen == choice.id
        return Button {
            chosen = choice.id
            LKKeyboard.dismiss()
            model.stopTest()
        } label: {
            HStack(spacing: LK.Spacing.md) {
                Text(choice.name == choice.id ? SetupWords.model(choice.id) : choice.name)
                    .font(LK.Typography.body.weight(on ? .semibold : .regular)).foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                SetupRadio(on: on)
            }
            .lkSoftCard(padding: 14)
        }
        .buttonStyle(.lkPressable)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }

    private func load(again: Bool = false) async {
        guard gateway.isOnline else { return }
        if again {
            models = nil
            problem = nil
        }
        do {
            let got = try await model.models(of: provider)
            guard !Task.isCancelled else { return }
            models = got
            problem = nil
            if chosen == nil || !got.contains(where: { $0.id == chosen }) { chosen = model.firstChoice(of: got, from: provider) }
        } catch {
            guard !Task.isCancelled, models == nil else { return }
            problem = SetupWords.failure(error)
        }
    }

    // MARK: After choosing

    /// The key only counts once Hermes has restarted.
    private var restartCard: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Text("Hermes Needs a Restart").font(LK.Typography.headline).accessibilityAddTraits(.isHeader)
            Text("It's saved. After a restart Hermes uses the new key, and Lekora sends the test message by itself.")
                .font(LK.Typography.callout)
                .fixedSize(horizontal: false, vertical: true)
            if gateway.hermesBoot != nil || gateway.restartingFrom != nil {
                HermesRestartSection(gateway: gateway)
            } else {
                SetupCommand(SetupWords.restartCommand)
                LKPillButton("I've Restarted It", systemImage: "checkmark") { model.restartedByHand() }
            }
        }
        .lkSoftCard(padding: 16)
    }

    @ViewBuilder
    private var buttons: some View {
        switch model.work {
        case .answered:
            LKPrimaryButton("Continue", action: done)
        case .needsRestart:
            SetupQuietButton("Continue Without Testing", action: done)
        case .saving, .testing:
            LKPrimaryButton(model.work == .saving ? "Saving…" : "Testing…") {}.disabled(true)
        case .failed(let problem):
            switch problem.next {
            case .newKey:
                LKPrimaryButton(provider.way == .signIn ? "Sign In Again" : "Add a New Key") { model.reconnect(provider) }
            case .anotherModel: useButton
            case .tryAgain: LKPrimaryButton("Try Again", systemImage: "arrow.clockwise", action: use)
            }
            SetupQuietButton("Continue Anyway", action: done)
        case .idle:
            useButton
            if provider.way != .terminal, provider.way != .address, models != nil {
                SetupQuietButton(provider.way == .signIn ? "Sign In Again" : "Use a Different Key") { model.reconnect(provider) }
            }
        }
    }

    private var useButton: some View {
        LKPrimaryButton("Use This Model", action: use).disabled(chosen == nil || !gateway.isOnline)
    }

    private func use() {
        guard let chosen else { return }
        LKKeyboard.dismiss()
        Task { await model.use(chosen, of: provider) }
    }
}
