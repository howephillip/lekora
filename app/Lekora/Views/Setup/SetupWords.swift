import Foundation

// What setup says (docs/setup-wizard.md): no views here, so it can be tested.

/// Why pairing didn't work, in plain words, and what helps.
struct SetupProblem: Equatable {
    enum Kind { case wrongCode, unreachable, oldPlugin, notSafe, pairAgain, other }
    let kind: Kind
    let title: String
    let words: String
    /// To run where Hermes runs.
    var command: String?
}

/// Why a test message wasn't answered, and what to do.
struct SetupTestProblem: Equatable {
    enum Next: Equatable { case newKey, anotherModel, tryAgain }
    let title: String
    let words: String
    let next: Next
}

/// What setup says. The app's connection code gives its reasons as sentences; these are the friendlier ones.
enum SetupWords {
    // MARK: Commands

    static let pairCommand = "hermes lekora pair"
    static let updateCommand = "hermes plugins update lekora-platform && hermes gateway restart"
    /// The one command of docs/install.md: `pair` does the backup, the switch-on and the start itself.
    static let installCommand = "hermes plugins install howephillip/lekora#plugin/lekora --enable && hermes lekora pair"
    /// What happens after it: it runs by itself, except for one question where Hermes is running already.
    static let installExpect = "It takes about 20 seconds, then shows a square code with a link under it. If it asks to restart Hermes, press Return."
    static let modelCommand = "hermes model"
    static let restartCommand = "hermes gateway restart"

    // MARK: Pairing

    static let localNetwork = "If iPhone asks about devices on your local network, tap Allow."

    static func progress(_ state: GatewayConnectionState) -> (title: String, words: String)? {
        switch state {
        case .probing: return ("Looking for Your Hermes Instance…", "Trying every address in the code. On slow \(InstanceWords.wifi) this can take a few seconds.")
        case .pairing: return ("Found It. Pairing…", "Introducing this iPhone to your Hermes instance.")
        case .connecting: return ("Paired. Connecting…", "Almost there.")
        case .connected, .disconnected, .error: return nil
        }
    }

    static func problem(_ reason: String) -> SetupProblem {
        func says(_ error: any LocalizedError) -> Bool { reason == error.errorDescription }

        if says(PairingLink.ParseError.notALekoraLink) {
            return SetupProblem(kind: .wrongCode, title: "That's Not a Lekora Code",
                                words: "Scan the square code Hermes shows, or paste the link under it.")
        }
        if says(PairingLink.ParseError.incomplete) {
            return SetupProblem(kind: .wrongCode, title: "Part of the Link Is Missing",
                                words: "Copy the whole link, from lekora-pair:// to its last letter, and paste it again.")
        }
        if says(PairingLink.ParseError.notEncrypted) {
            return SetupProblem(kind: .oldPlugin, title: "Hermes Needs a Newer Lekora Plugin",
                                words: "This code comes from an older plugin that doesn't encrypt the connection, so Lekora didn't use it. Update the plugin where Hermes runs, then make a new code:",
                                command: updateCommand)
        }
        if says(RouteProberError.certificateMismatch) {
            return SetupProblem(kind: .notSafe, title: "Lekora Didn't Connect, to Be Safe",
                                words: "What answered isn't the Hermes instance this code came from: its security certificate doesn't match. If you reinstalled Lekora there, make a new code and scan that one.",
                                command: pairCommand)
        }
        if says(RouteProberError.allEndpointsFailed) || says(RouteProberError.timeout) {
            return SetupProblem(kind: .unreachable, title: "Can't Reach Your Hermes Instance",
                                words: "Nothing answered. Check that the computer Hermes runs on is on, and that this iPhone can reach it:")
        }
        // The plugin's own words (plugin/lekora/gateway.py, pairing).
        if reason.hasPrefix("Pairing code expired") {
            return SetupProblem(kind: .wrongCode, title: "This Code Has Expired",
                                words: "Codes work for 30 minutes. Run this where Hermes runs, then scan the new one:",
                                command: pairCommand)
        }
        if reason.hasPrefix("Pairing code is invalid") {
            return SetupProblem(kind: .wrongCode, title: "This Code Can't Be Used",
                                words: "Each code works only once, and this one was used already or isn't right. Run this where Hermes runs, then scan the new one:",
                                command: pairCommand)
        }
        if reason == GatewayClient.pairingRefused {
            return SetupProblem(kind: .wrongCode, title: "Your Hermes Instance Said No",
                                words: "It didn't accept this code. Run this where Hermes runs, then scan the new one:",
                                command: pairCommand)
        }
        // Why setup is showing again.
        if let name = between("Lekora now encrypts the connection to ", ", so this", in: reason) {
            return SetupProblem(kind: .pairAgain, title: "Please Pair Again",
                                words: "Lekora now encrypts the connection to \(name), so this iPhone needs a new code.",
                                command: pairCommand)
        }
        if let name = between("This iPhone is no longer paired with ", ". Run the pair", in: reason) {
            return SetupProblem(kind: .pairAgain, title: "Please Pair Again",
                                words: "This iPhone is no longer paired with \(name). To connect again, scan a new code.",
                                command: pairCommand)
        }
        if let name = between("This iPhone forgot ", ", but couldn't reach it", in: reason) {
            return SetupProblem(kind: .other, title: "Forgotten on This iPhone Only",
                                words: "\(name) couldn't be reached, so this iPhone is still on its list. To remove it there, find its ID with this command, then run it again with --revoke and the ID:",
                                command: "hermes lekora devices")
        }
        return SetupProblem(kind: .other, title: "That Didn't Work", words: reason)
    }

    private static func between(_ start: String, _ end: String, in text: String) -> String? {
        guard text.hasPrefix(start), let stop = text.range(of: end, options: .backwards), stop.lowerBound > start.endIndex else { return nil }
        return String(text[start.endIndex..<stop.lowerBound])
    }

    static func address(_ problem: SetupOwnAddress.Problem) -> String {
        switch problem {
        case .empty: return "Type the address first."
        case .address: return "That doesn't look like an address. Try something like nas.example.com or 192.168.1.20."
        case .port: return "A port is a number from 1 to 65535."
        }
    }

    // MARK: Checking

    /// "Through Tailscale": how this iPhone reaches Hermes.
    static func connected(via: String?, own: String?) -> String {
        guard let via else { return "Encrypted link to Hermes" }
        if via == own { return "Through your own address" }
        if InstanceWords.isThisDevice(via) { return "On this device" }
        return "Through \(InstanceWords.route(LKRoute.of(via)))"
    }

    static func agents(_ names: [String]) -> String {
        names.count > 3 ? "\(names.count) agents" : names.formatted(.list(type: .and))
    }

    /// "Claude Sonnet 5.5" for "anthropic/claude-sonnet-5-5": a model's id the way people write its name. The
    /// provider's own name for it is used where it's known.
    static func model(_ id: String) -> String {
        let last = id.split(separator: "/").last.map(String.init) ?? id
        var words: [String] = []
        for part in last.split(whereSeparator: { "-_: ".contains($0) }).map(String.init) {
            let isNumber = part.count <= 2 && part.allSatisfy(\.isNumber)
            // "5-5" is 5.5.
            if isNumber, let before = words.last, before.count <= 2, before.allSatisfy(\.isNumber) {
                words[words.count - 1] = "\(before).\(part)"
            } else {
                words.append(part)
            }
        }
        let known = ["gpt": "GPT", "glm": "GLM", "ai": "AI", "deepseek": "DeepSeek", "chatgpt": "ChatGPT", "minimax": "MiniMax", "oss": "OSS"]
        let named = words.map { word -> String in
            if let known = known[word.lowercased()] { return known }
            // "70b" is a size.
            if word.count > 1, word.last?.lowercased() == "b", word.dropLast().allSatisfy({ $0.isNumber || $0 == "." }) { return word.uppercased() }
            return word.prefix(1).uppercased() + word.dropFirst()
        }
        return named.isEmpty ? id : named.joined(separator: " ").replacingOccurrences(of: "GPT ", with: "GPT\u{2011}")
    }

    static func from(_ agent: SetupAgent) -> String {
        if agent.provider == "custom" { return "\(model(agent.model)) on your own server" }
        return agent.provider_name.isEmpty ? model(agent.model) : "\(model(agent.model)) from \(agent.provider_name)"
    }

    static let noModel = "Your agents need an AI model to think with. Pick a provider."

    static func noModel(for names: [String]) -> String {
        names.count == 1 ? "\(names[0]) has no AI model yet." : "\(names.formatted(.list(type: .and))) have no AI model yet."
    }

    static func needsProvider(_ agent: SetupAgent) -> String {
        let provider = agent.provider_name.isEmpty ? "its provider" : agent.provider_name
        return "\(agent.name) is set to use \(model(agent.model)), but \(provider) isn't set up on Hermes."
    }

    // MARK: Providers

    static func how(_ provider: SetupProvider) -> String {
        switch provider.way {
        case .key: return "API key"
        case .signIn: return "Sign in"
        case .address: return "Ollama, LM Studio and others. No key needed"
        case .terminal: return "Set up in the terminal"
        }
    }

    /// What people may call a provider: usually by its models.
    private static let alsoKnownAs = ["custom": "ollama lm studio llama local", "anthropic": "claude", "openai-api": "gpt chatgpt",
                                      "openai-codex": "gpt codex", "xai": "grok", "xai-oauth": "grok", "gemini": "google",
                                      "nous": "hermes", "openrouter": "claude gpt gemini grok"]

    static func matching(_ providers: [SetupProvider], _ query: String) -> [SetupProvider] {
        providers.filter { LKModelText.matches(query, in: [$0.name, $0.id, alsoKnownAs[$0.id]]) }
    }

    static let keptOnHermes = "Saved on your Hermes, not on this iPhone."

    static func keyRefused(_ provider: String) -> String {
        "\(provider) didn't accept that key, so it wasn't saved. Copy the whole key and paste it again."
    }
    /// Many providers can't be asked about a key: nothing is wrong.
    static let keyUnchecked = "Saved. The test message will show if it works."
    static func notFor(_ names: [String]) -> String { "It couldn't be saved for \(names.formatted(.list(type: .and)))." }
    static let keyLost = "The connection dropped, so Lekora can't tell whether the key was saved. Paste it again."

    static func codeLasts(_ seconds: Double?) -> String {
        guard let seconds, seconds >= 60 else { return "This page moves on by itself once you've signed in." }
        let minutes = Int(seconds / 60)
        return "The code works for \(minutes) \(minutes == 1 ? "minute" : "minutes"). This page moves on by itself once you've signed in."
    }

    /// Plain words for a refusal. The plugin's reasons are Lekora's own sentences; anything else gets fixed words, as
    /// it could quote what was typed.
    static func failure(_ error: Error) -> String {
        guard let refusal = error as? HostError else { return "Your Hermes instance didn't answer as expected. Try again." }
        switch refusal.code {
        case "DISCONNECTED": return "The connection dropped. Try again once it's back."
        case "TIMEOUT": return "Hermes didn't answer in time. Try again."
        default: return refusal.reason.isEmpty ? "Hermes couldn't do that. Try again." : sentence(refusal.reason)
        }
    }

    // MARK: The test message

    static let testing = "Sending a short test message…"

    static func answered(_ seconds: Double?, by name: String? = nil) -> String {
        let who = name ?? "Your agent"
        guard let seconds, seconds >= 0.1 else { return "\(who) answered" }
        return "\(who) answered in \(seconds.formatted(.number.precision(.fractionLength(1)))) s"
    }

    /// The plugin's reason already says what to do; without one, these words do.
    static func test(_ problem: String?, reason: String?, provider: String) -> SetupTestProblem {
        let company = provider.isEmpty ? "The provider" : provider
        func made(_ title: String, _ words: String, _ next: SetupTestProblem.Next) -> SetupTestProblem {
            SetupTestProblem(title: title, words: reason.flatMap { $0.isEmpty ? nil : sentence($0) } ?? words, next: next)
        }
        switch problem {
        case "key": return made("The Key Didn't Work", "\(company) didn't accept the key Hermes has. Add a new one.", .newKey)
        case "credit": return made("No Credit Left", "Your \(company) account is out of credit. Add some on their website, then try again.", .tryAgain)
        case "model": return made("This Model Can't Be Used", "\(company) can't run it for you. Choose another one.", .anotherModel)
        case "busy": return made("Too Busy Right Now", "\(company) is getting too many requests. Try again in a minute.", .tryAgain)
        case "unreachable": return made("No Answer", "\(company) didn't answer. Check that Hermes can reach it, then try again.", .tryAgain)
        default: return made("Your Agent Didn't Answer", "Something went wrong with the test message. Try again, or choose another model.", .tryAgain)
        }
    }

    /// Ends like one.
    static func sentence(_ words: String) -> String { words.last.map { ".!?:".contains($0) } == false ? words + "." : words }

    // MARK: What you can do

    struct Extra: Equatable {
        /// A service that turns it on, and what Hermes may call its key.
        struct Service: Equatable, Identifiable {
            let name: String
            let keys: [String]
            var id: String { name }
        }

        let title: String
        let symbol: String
        /// What happens without it.
        let without: String
        let services: [Service]
    }

    private static let openAI = Extra.Service(name: "OpenAI", keys: ["OPENAI_API_KEY", "VOICE_TOOLS_OPENAI_KEY"])
    private static let fish = Extra.Service(name: "Fish Audio", keys: ["FISH_API_KEY", "FISH_AUDIO", "FISH_AUDIO_API_KEY"])

    static func extra(_ id: String) -> Extra? {
        switch id {
        case "voices":
            return Extra(title: "More Voices", symbol: "waveform",
                         without: "Replies are spoken with a free voice. It takes a little longer to start.",
                         services: [.init(name: "ElevenLabs", keys: ["ELEVENLABS_API_KEY"]), fish, openAI])
        case "live_calls":
            return Extra(title: "Live Voice Calls", symbol: "phone",
                         without: "Calls still work, a bit slower: you talk, it thinks, it answers.",
                         services: [openAI, fish])
        case "pictures":
            return Extra(title: "Pictures", symbol: "photo",
                         without: "Agents can't make pictures. They can still look at yours.",
                         services: [.init(name: "fal.ai", keys: ["FAL_KEY", "FAL_API_KEY"])])
        default: return nil
        }
    }

    static let keysPlace = "Keys in the side menu"
    static let finishWithout = "Your agents can't reply until you add one. You can do it any time from a chat."
}
