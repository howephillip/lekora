import SwiftUI

/// More Voice Options (docs/voice.md): the voice settings used less often, opened from Chat Settings.
/// How spoken replies sound, and what reads a text reply aloud. Which voice it is has its own row there.
struct VoiceOptionsView: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    let agentName: String
    @StateObject private var changes = VoiceChanges()
    @StateObject private var speaker = ReplySpeaker()

    @State private var page: Page?
    @State private var asked = false
    /// The service chosen under Voice in Chat Settings ("auto" for Hermes' own voice); nil until it's known.
    @State private var direct: String?
    /// The speed under the finger; saved when it lifts.
    @State private var speed: Double?
    @State private var sliding = false
    @State private var speedWait: Task<Void, Never>?
    @State private var toast: LKToast?

    private enum Page: String, Identifiable, Hashable {
        case personality, iphone
        var id: String { rawValue }
    }

    private var isConnected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }

    /// What's saved, with the changes on their way; nil until it's loaded (nothing is saved over it before).
    private var voice: AgentVoiceSettings? {
        guard gateway.hermesVoice[profileId] != nil, let saved = gateway.voiceSettings[profileId] else { return nil }
        return changes.shown(saved)
    }

    private var hermes: HermesVoiceInfo? { gateway.hermesVoice[profileId].flatMap { $0.available ? $0 : nil } }
    private var usesHermes: Bool { voice?.engine == "hermes" && hermes != nil }

    var body: some View {
        LKPage {
            if let voice {
                voiceCard(voice)
                if !isConnected { VoiceOfflineNote() }
                if hermes != nil {
                    style(voice)
                }
                listening(voice)
                LKSectionNote("Saved on the Hermes instance, so your other phones use it too.")
            } else if !isConnected {
                LKEmpty.notConnected("\(agentName)'s voice is", gateway.savedHost?.instanceName)
            } else if asked {
                LKEmpty.failed("Couldn't Load the Voice Options", "\(gateway.savedHost?.instanceName ?? "The Hermes instance") didn't answer.") {
                    asked = false
                    Task { await load() }
                }
            } else {
                LKLoading()
            }
        }
        .navigationTitle("Voice Options")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $page) { destination($0) }
        .refreshable { await load() }
        .task(id: isConnected) { if isConnected { await load() } }
        .lkToast($toast)
        .onDisappear {
            speaker.stop()
            saveSpeed()
        }
    }

    // MARK: - The parts

    /// Whose voice you hear, at a glance.
    private func voiceCard(_ voice: AgentVoiceSettings) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(agentName)'s voice").font(LK.Typography.subheadline).foregroundStyle(.secondary)
            Text(VoiceWords.heard(hermes, direct: direct, settings: voice))
                .font(.system(.title, design: .rounded).weight(.bold))
            Text(hermes == nil ? "\(agentName) has no voice set up in Hermes, so the iPhone voice below reads its replies." : "To change it, go back and tap Voice.")
                .font(LK.Typography.subheadline).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .lkSoftCard(padding: 16)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func style(_ voice: AgentVoiceSettings) -> some View {
        LKSectionTitle("Voice Style")
        LKRowsCard {
            VoiceChoiceRow("Plain Voice", words: "Reads the reply as it's written", chosen: voice.style != "personality") { change { $0.style = "tts" } }
            VoiceChoiceRow("Personality Voice", words: "\(agentName) writes and speaks in character", chosen: voice.style == "personality") {
                change { $0.style = "personality" }
            }
            if voice.style == "personality" {
                LKFactRow("Voice Personality", "theatermasks", value: VoiceWords.personality(voice, agentName: agentName)) { page = .personality }
            }
        }
        .disabled(!isConnected)
        LKSectionNote(voice.speak == "off" ? "For voice replies and calls. Voice replies are off right now." : "For voice replies and calls.")
    }

    /// The speaker button under a text reply; without a Hermes voice, everything that's read aloud.
    @ViewBuilder
    private func listening(_ voice: AgentVoiceSettings) -> some View {
        LKSectionTitle(hermes == nil ? "Reading Aloud" : "Listening to Text Replies")
        LKRowsCard {
            if let hermes {
                LKToggleRow("Listen With Hermes' Voice", "speaker.wave.2",
                            words: usesHermes ? "\(LKVoiceNames.provider(hermes.provider)) reads it, once the reply is complete"
                                : "Off: the iPhone voice reads it, straight away",
                            isOn: Binding(get: { usesHermes }, set: { on in change { $0.engine = on ? "hermes" : "iphone" } }))
                    .disabled(!isConnected)
            }
            if !usesHermes {
                LKFactRow("iPhone Voice", "person.wave.2", value: LKVoiceNames.name(of: voice.voice)) { page = .iphone }
                speedRow(voice).disabled(!isConnected)
            }
        }
        if hermes != nil { LKSectionNote("What you hear when you tap the speaker under a text reply.") }
    }

    private func speedRow(_ voice: AgentVoiceSettings) -> some View {
        let shown = speed ?? voice.rate
        return VStack(alignment: .leading, spacing: 0) {
            LKHeadRow {
                VoiceSpeedLabel(value: VoiceWords.speed(shown)).accessibilityHidden(true)
            } button: {
                LKPillButton("Hear It", systemImage: "play.fill") {
                    speaker.preview(voice: voice.voice, rate: shown, text: "Hi, this is how fast I'll read your replies.")
                }
            }
            HStack(spacing: LK.Spacing.sm) {
                Image(systemName: "tortoise").foregroundStyle(.secondary).accessibilityHidden(true)
                Slider(value: Binding(get: { shown }, set: { speed = $0; saveSpeedSoon() }), in: 0.2...0.8, step: 0.05) {
                    Text("Speed")
                } onEditingChanged: { on in
                    sliding = on
                    saveSpeedSoon()
                }
                .tint(LK.Palette.accent)
                .accessibilityValue(VoiceWords.speed(shown))
                Image(systemName: "hare").foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // the slider keeps its room
            .frame(minHeight: 44)
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func destination(_ page: Page) -> some View {
        let voice = voice ?? .standard
        switch page {
        case .personality:
            PersonalityVoiceView(agentName: agentName, settings: voice,
                                 presets: gateway.chatSettings[profileId]?.personality?.options.map(\.name) ?? [],
                                 draft: gateway.unsavedVoiceWords[profileId], toast: $toast) { updated in
                do {
                    try await changes.make(in: gateway, for: profileId) { $0.takePersonality(from: updated) }
                    gateway.unsavedVoiceWords[profileId] = nil
                } catch {
                    gateway.unsavedVoiceWords[profileId] = updated.style_instructions
                    fail(error)
                    throw error
                }
            }
        case .iphone:
            LKVoicePicker(selected: voice.voice, rate: voice.rate, toast: $toast) { picked in
                do { try await changes.make(in: gateway, for: profileId) { $0.voice = picked } }
                catch { fail(error); throw error }
            }
        }
    }

    // MARK: - Loading and saving

    private func load() async {
        await gateway.loadVoiceSettings(for: profileId)
        guard !Task.isCancelled else { return }
        asked = true
        // Hermes' personalities, for the page behind.
        if gateway.chatSettings[profileId] == nil { await gateway.loadSettings(for: profileId) }
        if hermes != nil, let info = try? await gateway.directVoice(for: profileId) {
            direct = ChatSettingsWords.directSource(info)
        }
    }

    private func change(_ edit: @escaping (inout AgentVoiceSettings) -> Void) {
        Task {
            do { try await changes.make(in: gateway, for: profileId, edit) } catch { fail(error) }
        }
    }

    private func fail(_ error: Error) {
        toast = LKToast(text: VoiceWords.notSaved(error, connected: isConnected))
    }

    /// One save once it rests, not one for every step (VoiceOver moves it with no finger to lift).
    private func saveSpeedSoon() {
        speedWait?.cancel()
        guard !sliding else { return }
        speedWait = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if !Task.isCancelled { saveSpeed() }
        }
    }

    private func saveSpeed() {
        speedWait?.cancel()
        guard let value = speed else { return }
        speed = nil  // from here it shows what's saved or on its way, so a failure goes back to the old one
        if voice?.rate != value { change { $0.rate = value } }
    }
}

// MARK: - Saving

/// Voice settings on their way to the instance, one after another: each changes only its own part of what's
/// saved, shows at once, and goes away again if it couldn't be saved.
@MainActor
final class VoiceChanges: ObservableObject {
    typealias Edit = (inout AgentVoiceSettings) -> Void
    @Published private var waiting: [(id: UUID, edit: Edit)] = []
    private var last: Task<Void, Error>?

    func shown(_ saved: AgentVoiceSettings) -> AgentVoiceSettings {
        waiting.reduce(into: saved) { $1.edit(&$0) }
    }

    func make(in gateway: GatewayClient, for profileId: String, _ edit: @escaping Edit) async throws {
        let id = UUID(), before = last
        waiting.append((id, edit))
        // Its own task: it goes on when the page closes.
        let task = Task {
            defer { waiting.removeAll { $0.id == id } }
            _ = await before?.result
            let saved = gateway.voiceSettings[profileId] ?? .standard
            var updated = saved
            edit(&updated)
            if updated != saved { try await gateway.setVoiceSettings(updated, for: profileId) }
        }
        last = task
        try await task.value
    }
}

extension AgentVoiceSettings {
    /// Who's speaking and the cadence, and nothing else.
    mutating func takePersonality(from other: AgentVoiceSettings) {
        style_source = other.style_source
        style_preset = other.style_preset
        style_instructions = other.style_instructions
        fillers = other.fillers
        pauses = other.pauses
        pace = other.pace
    }
}

/// The voice pages' words.
enum VoiceWords {
    static let sources = ["auto": "Automatic", "fish": "Fish Audio", "elevenlabs": "ElevenLabs", "openai": "OpenAI-compatible", "off": "Sentence by Sentence"]

    /// Whose voice voice replies are spoken in, the same as Chat Settings says.
    static func heard(_ hermes: HermesVoiceInfo?, direct: String?, settings: AgentVoiceSettings) -> String {
        guard let hermes else { return "iPhone voice" }
        return ChatSettingsWords.Heard(hermes: hermes, direct: direct ?? "auto", settings: settings, iphoneVoice: "").name ?? LKVoiceNames.provider(hermes.provider)
    }

    static func personality(_ voice: AgentVoiceSettings, agentName: String) -> String {
        switch voice.style_source {
        case "custom": return "My Own"
        case "preset": return (voice.style_preset ?? "").capitalized
        default: return "\(agentName)'s Own"
        }
    }

    static func notSaved(_ error: Error, connected: Bool) -> String {
        connected ? "Couldn't save that: \(error.localizedDescription)" : "Not saved: Lekora isn't connected right now."
    }

    /// 0.5 is the voice's normal speed.
    static func speed(_ rate: Double) -> String {
        switch rate {
        case ..<0.325: return "Very Slow"
        case ..<0.475: return "Slow"
        case ...0.525: return "Normal"
        case ...0.675: return "Fast"
        default: return "Very Fast"
        }
    }
}

// MARK: - Pieces

/// One of a few things to choose, in an `LKRowsCard`: its name, a few words, and a tick when it's the one.
struct VoiceChoiceRow: View {
    let title: String
    let words: String?
    let chosen: Bool
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ title: String, words: String? = nil, chosen: Bool, action: @escaping () -> Void) {
        self.title = title
        self.words = words
        self.chosen = chosen
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Group {
                if typeSize.isAccessibilitySize {
                    // The words get the whole width.
                    VStack(alignment: .leading, spacing: 2) { tick; label }
                } else {
                    HStack(spacing: LK.Spacing.md) { label; Spacer(minLength: 0); tick }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).fontWeight(chosen ? .semibold : .regular).foregroundStyle(.primary)
            if let words { Text(words).font(LK.Typography.caption).foregroundStyle(.secondary) }
        }
        .multilineTextAlignment(.leading)
    }

    private var tick: some View {
        Image(systemName: chosen ? "checkmark.circle.fill" : "circle").font(.title3)
            .foregroundStyle(chosen ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(.tertiary))
            .contentTransition(.symbolEffect(.replace))
            .accessibilityHidden(true)
    }
}

/// "Speed  Normal", on two lines when there's no room.
struct VoiceSpeedLabel: View {
    let value: String
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24

    var body: some View {
        LKFlow(spacing: LK.Spacing.md, lineSpacing: 0) {
            Image(systemName: "gauge.with.dots.needle.50percent").foregroundStyle(LK.Palette.accent).frame(width: iconWidth)
                .accessibilityHidden(true)
            Text("Speed")
            Text(value).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

/// The page still shows what's saved, but can't change it now.
struct VoiceOfflineNote: View {
    var body: some View {
        Label("Not connected. You can change this when Lekora reaches your Hermes instance.", systemImage: "wifi.slash")
            .font(LK.Typography.subheadline)
            .lkSoftCard(tint: LK.Palette.warning)
    }
}

// MARK: - Voice Personality

/// Voice Personality (docs/voice.md §2): who's speaking (the agent's own Hermes personality, one of
/// Hermes' personalities, or the user's own words) and how they talk: filler words, pauses, pace.
struct PersonalityVoiceView: View {
    let agentName: String
    /// Hermes' personalities for this agent (catgirl, helpful, hype…), from its Hermes settings.
    let presets: [String]
    /// What went wrong, shown here and on the page before.
    @Binding var toast: LKToast?
    let save: (AgentVoiceSettings) async throws -> Void

    @State private var settings: AgentVoiceSettings
    @State private var custom: String
    /// What the instance has, and what was last sent to it.
    @State private var saved: AgentVoiceSettings
    @State private var sent: AgentVoiceSettings
    @FocusState private var writing: Bool
    @Environment(\.scenePhase) private var scenePhase

    /// `draft`: the user's own words from last time, when they couldn't be saved.
    init(agentName: String, settings: AgentVoiceSettings, presets: [String], draft: String? = nil,
         toast: Binding<LKToast?> = .constant(nil), save: @escaping (AgentVoiceSettings) async throws -> Void) {
        self.agentName = agentName
        self.presets = presets
        self.save = save
        _toast = toast
        _settings = State(initialValue: settings)
        _saved = State(initialValue: settings)
        _sent = State(initialValue: settings)
        _custom = State(initialValue: draft ?? settings.style_instructions ?? "")
    }

    /// Hermes' list, and the chosen one if Hermes no longer has it.
    private var names: [String] {
        guard settings.style_source == "preset", let chosen = settings.style_preset, !presets.contains(chosen) else { return presets }
        return presets + [chosen]
    }

    var body: some View {
        LKPage {
            LKSectionTitle("Who's Speaking")
            LKRowsCard {
                VoiceChoiceRow("\(agentName)'s Own", words: "Its personality, as set up in Hermes", chosen: settings.style_source == "hermes") {
                    choose("hermes")
                }
                VoiceChoiceRow("My Own", words: "You describe it in your words", chosen: settings.style_source == "custom") {
                    choose("custom")
                    if custom.isEmpty { writing = true }
                }
                if settings.style_source == "custom" { ownWords }
            }
            if !names.isEmpty {
                VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                    Text("Or One of Hermes' Personalities").font(LK.Typography.headline).accessibilityAddTraits(.isHeader)
                    LKFlow(spacing: 8, lineSpacing: 0) {
                        ForEach(names, id: \.self) { name in
                            LKChip(title: name.capitalized, fill: LK.Canvas.page,
                                   selected: settings.style_source == "preset" && settings.style_preset == name) { choose("preset", name) }
                        }
                    }
                }
                .lkSoftCard()
            }

            LKSectionTitle("How It Talks")
            LKRowsCard {
                level("Filler Words", "“Uh”, “um”, “like”, “you know”", \.fillers, ["None", "Some", "Lots"])
                level("Pauses", "Beats between thoughts", \.pauses, ["Few", "Natural", "Lots"])
                level("Pace", nil, \.pace, ["Calm", "Natural", "Lively"])
            }
            LKSectionNote("Only while Personality Voice is on. \(agentName) then writes its replies the way it talks, so you read exactly what you hear.")
        }
        .navigationTitle("Voice Personality")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.selection, trigger: settings)
        .lkToast($toast)
        .onChange(of: writing) { if !writing { commit() } }
        .onChange(of: scenePhase) { if scenePhase != .active { commit() } }
        .onDisappear(perform: commit)
    }

    private var ownWords: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            TextField("Your personality", text: $custom,
                      prompt: Text("A laid-back surfer who laughs easily and says “dude” a lot."), axis: .vertical)
                .lineLimit(4...)
                .focused($writing)
                .padding(12)
                .background(LK.Surface.inset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture { writing = true }
                .accessibilityLabel("Your personality")
            Text("Character, attitude, accent, catchphrases; also [laughs] or (whispers) if the voice knows them. Be direct: “swears in most sentences” works better than “a bit edgy”. The model may still hold some things back.")
                .font(LK.Typography.footnote).foregroundStyle(.secondary)
            Text("Saved when you leave this page.").font(LK.Typography.footnote).foregroundStyle(.secondary)
        }
        .padding(.vertical, 12)
    }

    private func level(_ title: String, _ words: String?, _ key: WritableKeyPath<AgentVoiceSettings, Int>, _ names: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let words { Text(words).font(LK.Typography.caption).foregroundStyle(.secondary) }
            LKFlow(spacing: 8, lineSpacing: 0) {
                ForEach(names.indices, id: \.self) { index in
                    LKChip(title: names[index], fill: LK.Canvas.page, selected: settings[keyPath: key] == index) {
                        settings[keyPath: key] = index
                        commit()
                    }
                    .accessibilityLabel("\(title), \(names[index])")
                    .accessibilityInputLabels([names[index], "\(title) \(names[index])"])  // Voice Control: the words on it
                }
            }
        }
        .padding(.vertical, 8)
    }

    private func choose(_ source: String, _ preset: String? = nil) {
        settings.style_source = source
        settings.style_preset = preset
        commit()
    }

    /// Saved when a choice changes, and the text when leaving it or the page.
    private func commit() {
        var updated = settings
        let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.style_instructions = trimmed.isEmpty ? nil : trimmed
        guard updated != sent else { return }
        sent = updated
        Task {
            do {
                try await save(updated)
                saved = updated
            } catch {
                guard sent == updated else { return }  // a later change decides
                // The choices go back to what's saved; the words stay, to try again.
                sent = saved
                settings = saved
            }
        }
    }
}
