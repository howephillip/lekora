import SwiftUI

/// Chat Settings › Voice, for an agent with a Hermes voice ("direct voice", docs/voice.md §4): where
/// its voice comes from when Lekora talks to the voice service itself, streaming the sound while it's made. Saved on
/// the Hermes instance; a key typed here is kept there and never shown again.
struct DirectVoiceView: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    let agentName: String

    @State private var info: DirectVoiceInfo?
    @State private var settings: DirectVoiceSettings?
    @State private var newKey = ""
    @State private var saving = false
    @State private var testing = false
    @State private var confirmingForget = false
    /// Why it didn't load.
    @State private var failure: String?
    @State private var toast: LKToast?
    @State private var saves = 0
    /// The page is closed: a sample that arrives now isn't played.
    @State private var left = false
    @StateObject private var player = VoicePlayer()
    /// Back with something unsaved: asks first.
    @State private var askingToLeave = false
    /// Goes back once what's being saved is saved.
    @State private var leaving = false
    @FocusState private var typing: Bool
    @Environment(\.dismiss) private var dismiss

    private var source: String { settings?.source ?? "auto" }
    private var provider: String? { ["fish", "elevenlabs", "openai"].contains(source) ? source : nil }
    private var typedKey: String { newKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var unsaved: Bool { DirectVoiceWords.unsaved(settings, saved: info?.settings, key: typedKey) }

    private var isConnected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }

    var body: some View {
        LKPage {
            if let settings {
                if !isConnected { VoiceOfflineNote() }
                LKSectionNote("The voice plays while it's still being made, so \(agentName) answers sooner. Where should it come from?")
                LKRowsCard {
                    from("auto", "\(agentName)'s Hermes voice. Nothing to set up")
                    from("fish", "Your Fish Audio voice")
                    from("elevenlabs", "Your ElevenLabs voice")
                    from("openai", "OpenAI, Kokoro, or any service that works like it")
                    from("off", "\(agentName)'s Hermes voice, each sentence once it's ready")
                }
                if let note = DirectVoiceWords.note(settings.source, agentName: agentName, streaming: info?.hermes_streaming) {
                    LKSectionNote(note)
                }
                service(settings)
                if let provider { key(provider) }
                sample
            } else if let failure {
                LKEmpty.failed("Couldn't Load the Voice", failure) { Task { await load() } }
            } else if !isConnected {
                LKEmpty.notConnected("\(agentName)'s voice is", gateway.savedHost?.instanceName)
            } else {
                LKLoading()
            }
        }
        .focused($typing)
        .lkBottomBar {
            if unsaved || saving {
                LKPrimaryButton(saving ? "Saving…" : "Save", systemImage: "checkmark") { save() }
                    .disabled(saving || !isConnected)
            }
        }
        .navigationTitle("Voice")
        .navigationBarTitleDisplayMode(.inline)
        // Nothing is dropped by going back, swiping back or pulling the sheet down.
        .navigationBarBackButtonHidden(unsaved || saving)
        .interactiveDismissDisabled(unsaved || saving)
        .toolbar {
            if unsaved || saving {
                ToolbarItem(placement: .topBarLeading) {
                    Button { back() } label: { Image(systemName: "chevron.backward") }
                        .accessibilityLabel("Back")
                }
            }
        }
        .alert("Save your changes?", isPresented: $askingToLeave) {
            Button("Save") { save(thenLeave: true) }
            Button("Discard", role: .destructive) { dismiss() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(DirectVoiceWords.leaving(withKey: !typedKey.isEmpty))
        }
        .sensoryFeedback(.selection, trigger: source)
        .sensoryFeedback(.success, trigger: saves)
        .lkToast($toast, above: unsaved ? 84 : 12)
        .task(id: isConnected) { if settings == nil, isConnected { await load() } }
        .onChange(of: player.failedId) {
            if player.failedId != nil { toast = LKToast(text: "This iPhone couldn't play the sample.") }
        }
        .onAppear { left = false }
        .onDisappear {
            left = true
            player.stop()
        }
    }

    // MARK: - The parts

    private func from(_ value: String, _ words: String) -> some View {
        VoiceChoiceRow(VoiceWords.sources[value] ?? value, words: words, chosen: source == value) {
            guard source != value else { return }
            newKey = ""  // it was for the other service
            settings?.source = value
        }
        .disabled(saving)
    }

    @ViewBuilder
    private func service(_ settings: DirectVoiceSettings) -> some View {
        let speed = String(format: "%.2f×", settings.fish.speed)
        switch source {
        case "fish":
            LKSectionTitle("Fish Audio")
            LKRowsCard {
                McpField(title: "Voice ID", words: "The long code in the voice's web address (fish.audio/m/…).", prompt: "Paste it here", text: binding(\.fish.voice_id))
                McpField(title: "Model", words: "s2.1-pro, or drama-3 to act out [tags] like [laughs].", prompt: "s2.1-pro", text: binding(\.fish.model))
                LKHeadRow {
                    VoiceSpeedLabel(value: speed).accessibilityHidden(true)
                } button: {
                    Stepper("Speed", value: binding(\.fish.speed), in: 0.5...2, step: 0.05)
                        .labelsHidden()
                        .accessibilityValue(speed)
                }
                .padding(.vertical, 8)
            }
        case "elevenlabs":
            LKSectionTitle("ElevenLabs")
            LKRowsCard {
                McpField(title: "Voice ID", words: "In ElevenLabs, under Voices.", prompt: "Paste it here", text: binding(\.elevenlabs.voice_id))
                McpField(title: "Model", prompt: "eleven_flash_v2_5", text: binding(\.elevenlabs.model_id))
            }
        case "openai":
            LKSectionTitle("OpenAI-compatible")
            LKRowsCard {
                McpField(title: "Service Address", words: "Any service with OpenAI's speech API, also one of your own.",
                         prompt: "https://api.openai.com/v1", problem: DirectVoiceWords.addressProblem(settings), keyboard: .URL, text: binding(\.openai.base_url))
                McpField(title: "Model", prompt: "gpt-4o-mini-tts", text: binding(\.openai.model))
                McpField(title: "Voice", prompt: "alloy", text: binding(\.openai.voice))
            }
        default:
            EmptyView()
        }
    }

    private func key(_ provider: String) -> some View {
        let origin = info?.keys[provider] ?? ""
        return LKRowsCard {
            McpField(title: "Key", words: DirectVoiceWords.key(provider, origin: origin, agentName: agentName),
                     prompt: origin.isEmpty ? "Paste the API key" : "Type to replace it", secret: true, text: $newKey)
                .textContentType(.password)
            if origin == "app" {
                Button(role: .destructive) { confirmingForget = true } label: {
                    Text("Forget Saved Key…").foregroundStyle(LK.Palette.danger)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(saving || !isConnected)
                .confirmationDialog("Forget this key?", isPresented: $confirmingForget, titleVisibility: .visible) {
                    Button("Forget Key", role: .destructive) { save(clearingKey: true) }
                } message: {
                    Text("It's deleted from the Hermes instance. \(agentName) then uses the instance's own \(VoiceWords.sources[provider] ?? provider) key, if it has one.")
                }
            }
        }
    }

    @ViewBuilder
    private var sample: some View {
        if source != "off" {
            VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                LKPillButton(testing ? "Making a Sample…" : "Hear a Sample", systemImage: "play.fill") { test() }
                    .disabled(testing || saving || !isConnected)
                Text(typedKey.isEmpty ? "A few seconds of speech, at the voice service's usual price."
                     : "A few seconds of speech, at the voice service's usual price. Save first to hear it with the new key.")
                    .font(LK.Typography.footnote).foregroundStyle(.secondary)
            }
            .lkSoftCard()
        }
    }

    private func binding<Value>(_ path: WritableKeyPath<DirectVoiceSettings, Value>) -> Binding<Value> {
        Binding(get: { settings![keyPath: path] }, set: { settings?[keyPath: path] = $0 })
    }

    // MARK: - Loading, saving, a sample

    private func load() async {
        failure = nil
        do {
            let got = try await gateway.directVoice(for: profileId)
            info = got
            settings = got.settings
        } catch {
            if !Task.isCancelled {
                failure = "\(error.localizedDescription) The Lekora plugin on the Hermes instance may need updating."
            }
        }
    }

    /// The plugin would use OpenAI's own address instead, and send it the key.
    private var addressIsFine: Bool {
        guard let settings, let problem = DirectVoiceWords.addressProblem(settings) else { return true }
        toast = LKToast(text: problem)
        return false
    }

    private func back() {
        typing = false
        if saving { leaving = true } else { askingToLeave = true }
    }

    private func save(clearingKey: Bool = false, thenLeave: Bool = false) {
        guard let sent = settings, !saving, addressIsFine else { return }
        typing = false
        saving = true
        leaving = thenLeave
        let typed = typedKey
        // An empty field leaves the saved key alone; "Forget Saved Key…" clears it.
        let key = provider.flatMap { provider -> (provider: String, value: String)? in
            clearingKey ? (provider, "") : typed.isEmpty ? nil : (provider, typed)
        }
        Task {
            defer { saving = false }
            do {
                took(try await gateway.setDirectVoice(sent, key: key, for: profileId), sent: sent)
                if typedKey == typed || clearingKey { newKey = "" }
                saves += 1
                toast = LKToast(text: clearingKey ? "Key forgotten" : "Saved")
                if leaving, !unsaved { dismiss() }
                leaving = false
            } catch {
                leaving = false
                toast = LKToast(text: VoiceWords.notSaved(error, connected: isConnected))
            }
        }
    }

    /// It speaks with what's chosen here, so that's saved first.
    private func test() {
        guard !testing, addressIsFine else { return }
        typing = false
        testing = true
        Task {
            defer { testing = false }
            do {
                if let settings { took(try await gateway.setDirectVoice(settings, for: profileId), sent: settings) }
                let url = try await gateway.testDirectVoice(for: profileId)
                if !left { player.play(id: "direct-voice-sample", url: url, from: 0) }
            } catch {
                toast = LKToast(text: error.localizedDescription)
            }
        }
    }

    /// The instance tidies what it's given; what was typed meanwhile stays.
    private func took(_ got: DirectVoiceInfo, sent: DirectVoiceSettings) {
        info = got
        if settings == sent { settings = got.settings }
    }
}

/// The Voice page's words.
enum DirectVoiceWords {
    /// Something here isn't on the instance yet.
    static func unsaved(_ now: DirectVoiceSettings?, saved: DirectVoiceSettings?, key: String) -> Bool {
        now != nil && (now != saved || !key.isEmpty)
    }

    /// Says that a key was typed, never the key itself.
    static func leaving(withKey: Bool) -> String {
        withKey ? "What you changed and the key you typed aren't saved yet." : "What you changed isn't saved yet."
    }

    /// An address the plugin can't use; empty means OpenAI's own.
    static func addressProblem(_ settings: DirectVoiceSettings) -> String? {
        let address = settings.openai.base_url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard settings.source == "openai", !address.isEmpty,
              !address.hasPrefix("http://"), !address.hasPrefix("https://") else { return nil }
        return "Start the address with http:// or https://"
    }

    /// What the choice means, when its row doesn't say it all.
    static func note(_ source: String, agentName: String, streaming: String?) -> String? {
        switch source {
        case "off": return nil
        case "auto":
            return streaming.map { "Streamed by \($0)." }
                ?? "\(agentName)'s Hermes voice can't be played while it's made, so it comes a sentence at a time. Choose the service it uses to speed it up."
        default: return "If this fails, you hear \(agentName)'s Hermes voice instead."
        }
    }

    /// Whose key is in use; `origin` is "app", the name of one in Hermes' settings, or "".
    static func key(_ provider: String, origin: String, agentName: String) -> String {
        switch origin {
        case "": return provider == "openai"
            ? "Your own service may not need one. It's kept on the Hermes instance, never on this iPhone."
            : "None found on the Hermes instance yet. It's kept there, never on this iPhone."
        case "app": return "The key you saved is in use. It's never shown again."
        default: return "Using \(origin) from \(agentName)'s Hermes settings. Type another to use that instead."
        }
    }
}
