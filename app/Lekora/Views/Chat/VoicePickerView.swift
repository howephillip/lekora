import SwiftUI
import AVFoundation

/// Names for voices (docs/voice.md §2).
enum LKVoiceNames {
    static func name(of identifier: String?) -> String {
        guard let identifier, let voice = AVSpeechSynthesisVoice(identifier: identifier) else { return "iPhone Default" }
        return voice.name
    }

    static func quality(_ voice: AVSpeechSynthesisVoice) -> String {
        switch voice.quality {
        case .premium: return "Premium"
        case .enhanced: return "Enhanced"
        default: return "Standard"
        }
    }

    static func provider(_ id: String?) -> String {
        switch id ?? "" {
        case "elevenlabs": return "ElevenLabs"
        case "openai": return "OpenAI"
        case "gemini": return "Google Gemini"
        case "xai": return "xAI"
        case "mistral": return "Mistral"
        case "minimax": return "MiniMax"
        case "deepinfra": return "DeepInfra"
        case "fish", "fishaudio": return "Fish Audio"
        default:
            // A custom or plugin voice: its name as set up in Hermes, tidied ("fish_audio" -> "Fish Audio").
            guard let id, !id.isEmpty else { return "Hermes" }
            return id.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ").capitalized
        }
    }
}

/// One iPhone voice, as the list needs it.
struct LKPhoneVoice: Identifiable, Equatable {
    let id: String
    let name: String
    let language: String
    /// "Premium", "Enhanced" or "Standard".
    var quality = "Standard"
    var personal = false

    struct Group: Equatable {
        let title: String
        let voices: [LKPhoneVoice]
    }

    /// Your own first, then the best; by name in each. `language` ("en") nil for every language.
    static func groups(_ voices: [LKPhoneVoice], language: String?) -> [Group] {
        let shown = voices.filter { language == nil || $0.language.hasPrefix(language!) }
            .sorted { ($0.name, $0.language) < ($1.name, $1.language) }
        let mine = Group(title: "Personal Voice", voices: shown.filter(\.personal))
        let others = ["Premium", "Enhanced", "Standard"].map { quality in
            Group(title: quality, voices: shown.filter { !$0.personal && $0.quality == quality })
        }
        return ([mine] + others).filter { !$0.voices.isEmpty }
    }

    /// Every voice on this iPhone but the joke ones.
    static func installed() -> [LKPhoneVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { !$0.voiceTraits.contains(.isNoveltyVoice) }.map {
            LKPhoneVoice(id: $0.identifier, name: $0.name, language: $0.language, quality: LKVoiceNames.quality($0),
                         personal: $0.voiceTraits.contains(.isPersonalVoice))
        }
    }
}

/// Every iPhone voice for your language (or all languages), best first, each with a sample.
struct LKVoicePicker: View {
    let rate: Double
    /// What went wrong, shown here and on the page before.
    @Binding var toast: LKToast?
    let choose: (String?) async throws -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var speaker = ReplySpeaker()
    @State private var voices: [LKPhoneVoice]
    @State private var allLanguages: Bool
    /// The tick, and the voice that's saved (it goes back there when a choice couldn't be saved).
    @State private var current: String?
    @State private var saved: String?
    @State private var personalVoice = AVSpeechSynthesizer.personalVoiceAuthorizationStatus

    init(selected: String?, rate: Double, toast: Binding<LKToast?> = .constant(nil), choose: @escaping (String?) async throws -> Void) {
        self.rate = rate
        self.choose = choose
        _toast = toast
        let voices = LKPhoneVoice.installed()
        // One that isn't on this iPhone (chosen on another) sounds like the default here.
        let voice = voices.first { $0.id == selected }
        _voices = State(initialValue: voices)
        _current = State(initialValue: voice?.id)
        _saved = State(initialValue: voice?.id)
        _allLanguages = State(initialValue: voice.map { !$0.language.hasPrefix(Self.language) } ?? false)
    }

    private static var language: String { String(AVSpeechSynthesisVoice.currentLanguageCode().prefix(2)) }

    var body: some View {
        LKPage {
            LKSectionNote("Tap a voice to choose it and hear it.")
            LKRowsCard {
                row("iPhone Default", "The voice your iPhone reads with", id: nil)
            }
            if personalVoice == .notDetermined {
                VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                    Text("Have a Personal Voice on this iPhone? Your agents can speak with it.").font(LK.Typography.subheadline)
                    LKPillButton("Use My Personal Voice…", systemImage: "person.wave.2") {
                        AVSpeechSynthesizer.requestPersonalVoiceAuthorization { status in
                            Task { @MainActor in
                                personalVoice = status
                                voices = LKPhoneVoice.installed()
                            }
                        }
                    }
                }
                .lkSoftCard()
            }
            LKFlow(spacing: 8, lineSpacing: 0) {
                LKChip(title: Locale.current.localizedString(forLanguageCode: Self.language) ?? "My Language", selected: !allLanguages) { allLanguages = false }
                LKChip(title: "All Languages", selected: allLanguages) { allLanguages = true }
            }
            ForEach(LKPhoneVoice.groups(voices, language: allLanguages ? nil : Self.language), id: \.title) { group in
                LKSectionTitle(group.title)
                LKRowsCard {
                    ForEach(group.voices) { voice in
                        row(voice.name, Locale.current.localizedString(forIdentifier: voice.language) ?? voice.language, id: voice.id)
                    }
                }
            }
            LKSectionNote("Download better voices in the iPhone's Settings › Accessibility › Read & Speak › Voices.")
        }
        .navigationTitle("iPhone Voice")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.selection, trigger: current)
        .lkToast($toast)
        .onReceive(NotificationCenter.default.publisher(for: AVSpeechSynthesizer.availableVoicesDidChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in voices = LKPhoneVoice.installed() }
        .onDisappear { speaker.stop() }
    }

    private func row(_ name: String, _ detail: String, id: String?) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: LK.Spacing.xs))
        return layout {
            VoiceChoiceRow(name, words: detail, chosen: current == id) {
                hear(name, id)
                pick(id)
            }
            Button { hear(name, id) } label: {
                Image(systemName: "play.circle").font(.title2).foregroundStyle(LK.Palette.accent)
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Hear \(name)")
        }
    }

    private func hear(_ name: String, _ id: String?) {
        speaker.preview(voice: id, rate: rate, text: "Hi, I'm \(name). This is how I'll sound.")
    }

    private func pick(_ id: String?) {
        guard id != current else { return }
        current = id
        Task {
            do {
                try await choose(id)
                saved = id
            } catch {
                if current == id { current = saved }
            }
        }
    }
}
