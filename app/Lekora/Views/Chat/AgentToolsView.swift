import SwiftUI

/// An agent's tools in plain words (docs/agent-tools.md): Hermes' own names are for developers
/// ("Web Search & Scraping", "web_search, web_extract").
enum AgentToolsList {
    enum Group: String, CaseIterable, Identifiable {
        case know = "Find Things Out", organise = "Stay on Top of Things", make = "Make and Speak"
        case computer = "Use Your Hermes Instance", more = "More"
        var id: String { rawValue }
    }

    struct Tool: Equatable, Identifiable {
        let key: String
        let title: String
        let words: String?
        let symbol: String
        let group: Group
        let on: Bool
        var id: String { key }
    }

    private static let known: [String: (title: String, words: String, symbol: String, group: Group)] = [
        "web": ("Web Search", "Looks things up online", "globe", .know),
        "x_search": ("X Search", "Reads posts on X. Needs an xAI account", "text.magnifyingglass", .know),
        "session_search": ("Past Chats", "Looks back through earlier chats", "clock.arrow.circlepath", .know),
        "vision": ("Look at Pictures", "Sees photos you send", "photo", .know),
        "video": ("Watch Videos", "Needs a model that can watch video", "film", .know),
        "kanban": ("Board", "Adds and works on tasks on the Board", "rectangle.split.3x1", .organise),
        "todo": ("To-Do List", "Plans the steps of a longer job", "checklist", .organise),
        "cronjob": ("Cron Jobs", "Sets up jobs that run on a schedule", "calendar.badge.clock", .organise),
        "memory": ("Memory", "Remembers things between chats", "brain", .organise),
        "delegation": ("Helpers", "Hands parts of a job to helpers", "person.2", .organise),
        "clarify": ("Questions", "Asks you when something isn't clear", "questionmark.bubble", .organise),
        "skills": ("Skills", "Uses its skills and writes new ones", "sparkles", .organise),
        "image_gen": ("Make Pictures", "Creates images", "paintbrush", .make),
        "video_gen": ("Make Videos", "Creates short videos", "video.badge.plus", .make),
        "tts": ("Speak", "Turns text into speech", "speaker.wave.2", .make),
        "file": ("Files", "Reads and changes files", "folder", .computer),
        "terminal": ("Terminal", "Runs commands", "terminal", .computer),
        "code_execution": ("Run Code", "Writes small programs and runs them", "chevron.left.forwardslash.chevron.right", .computer),
        "browser": ("Browser", "Opens websites, clicks and types", "macwindow", .computer),
        "computer_use": ("Use the Screen", "Works with the mouse and keyboard", "cursorarrow.rays", .computer),
        "connections": ("Connections", "Uses accounts you've connected", "link", .more),
        "context_engine": ("Context Engine", "Extra tools for long chats", "puzzlepiece.extension", .more),
        "yuanbao": ("Yuanbao", "Groups and messages on Yuanbao", "message", .more),
        "spotify": ("Spotify", "Finds and plays music", "music.note", .more),
    ]

    /// Not a switch for Lekora chats: Discord's own tools only work in Discord, and Listen (`stt`) is one
    /// setting for all of Hermes. Newer plugins leave them out themselves.
    private static let notHere: Set<String> = ["stt", "discord", "discord_admin"]

    static func switches(_ toolsets: [AgentToolset]) -> [AgentToolset] {
        toolsets.filter { !notHere.contains($0.key) }
    }

    static func name(_ set: AgentToolset) -> String { known[set.key]?.title ?? withoutEmoji(set.label) }

    /// What Hermes did of `changes`, and the names of the tools it left as they were.
    static func outcome(_ changes: [String: Bool], now toolsets: [AgentToolset]) -> (done: [String: Bool], left: [String]) {
        let left = toolsets.filter { set in changes[set.key].map { $0 != set.enabled } ?? false }
        let keys = Set(left.map(\.key))
        return (changes.filter { !keys.contains($0.key) }, left.map(name))
    }

    /// "Hermes didn't change Board, Files and 3 more."
    static func leftWords(_ names: [String]) -> String {
        let shown = names.count > 3 ? Array(names.prefix(2)) + ["\(names.count - 2) more"] : names
        let all = shown.count > 1 ? shown.dropLast().joined(separator: ", ") + " and " + shown[shown.count - 1] : shown.first ?? ""
        return "Hermes didn't change \(all)."
    }

    /// Hermes' tools by what they're for, in Hermes' order; ones Lekora doesn't know keep Hermes' own words.
    static func groups(_ toolsets: [AgentToolset], pending: [String: Bool] = [:]) -> [(group: Group, tools: [Tool])] {
        let tools = toolsets.map { set in
            let on = pending[set.key] ?? set.enabled
            if let plain = known[set.key] {
                return Tool(key: set.key, title: plain.title, words: plain.words, symbol: plain.symbol, group: plain.group, on: on)
            }
            return Tool(key: set.key, title: withoutEmoji(set.label), words: set.description.flatMap { $0.isEmpty ? nil : $0 },
                        symbol: "puzzlepiece.extension", group: .more, on: on)
        }
        return Group.allCases.compactMap { group in
            let own = tools.filter { $0.group == group }
            return own.isEmpty ? nil : (group, own)
        }
    }

    /// "🔌 Weather" -> "Weather".
    static func withoutEmoji(_ label: String) -> String {
        let parts = label.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard parts.count == 2, !parts[0].contains(where: { $0.isLetter || ($0.isASCII && $0.isNumber) }) else { return label }
        return parts[1].trimmingCharacters(in: .whitespaces)
    }

    /// What has to change to have exactly the tools in `keys`.
    static func changes(toMatch keys: [String], from toolsets: [AgentToolset]) -> [String: Bool] {
        let wanted = Set(keys)
        return Dictionary(uniqueKeysWithValues: toolsets.filter { $0.enabled != wanted.contains($0.key) }.map { ($0.key, !$0.enabled) })
    }

    /// Hermes' name for an app, for people ("cli" -> "Terminal").
    static func appName(_ platform: String) -> String {
        switch platform.lowercased() {
        case "cli", "tui", "local": return "Terminal"
        case "api_server": return "Other Hermes Apps"
        case "whatsapp": return "WhatsApp"
        case "imessage": return "iMessage"
        case "sms": return "SMS"
        default: return platform.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        }
    }
}

/// The tools an agent has in Lekora chats (docs/agent-tools.md). Lekora chats are their own
/// Hermes platform, so an agent's tools for Telegram or the terminal don't carry over by
/// themselves; here they can be switched on, or copied from another platform.
struct AgentToolsView: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    let agentName: String
    @State private var tools: AgentToolsData?
    @State private var failure: String?
    /// Switched, and Hermes hasn't answered yet: shown straight away.
    @State private var pending: [String: Bool] = [:]
    @State private var pendingSkill: Bool?
    @State private var toast: LKToast?
    @State private var copied = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var connected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }
    /// The tools as shown: with what's been switched just now.
    private var toolsets: [AgentToolset] {
        AgentToolsList.switches(tools?.toolsets ?? []).map { set in
            var set = set
            set.enabled = pending[set.key] ?? set.enabled
            return set
        }
    }

    var body: some View {
        LKPage {
            if let tools {
                summary
                if let state = tools.lekora_skill { lekoraTools(state) }
                ForEach(AgentToolsList.groups(toolsets), id: \.group) { part in
                    LKSectionTitle(part.group.rawValue)
                    LKRowsCard {
                        ForEach(part.tools) { tool in
                            LKToggleRow(tool.title, tool.symbol, words: tool.words,
                                        isOn: Binding(get: { tool.on }, set: { on in change([tool.key: on]) }))
                        }
                    }
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // beside an icon and a switch, bigger splits words
                }
                LKSectionNote("Changes count from the next message. Lekora backs up \(agentName)'s settings first.")
            } else if !connected {
                LKEmpty.notConnected("\(agentName)'s list of tools is", gateway.savedHost?.instanceName)
            } else if let failure {
                LKEmpty.failed("Couldn't Load the Tools", failure) {
                    self.failure = nil
                    Task { await load() }
                }
            } else {
                LKLoading()
            }
        }
        .navigationTitle("Tools")
        .navigationSubtitle(agentName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .refreshable { await load() }
        .task(id: connected) { await load() }
        .sensoryFeedback(.success, trigger: copied)
        .lkToast($toast)
    }

    // MARK: - The page

    /// How many are on, and another app's set to take over.
    private var summary: some View {
        let on = toolsets.filter(\.enabled).count
        let elsewhere = tools?.elsewhere ?? [:]
        return VStack(alignment: .leading, spacing: LK.Spacing.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(on) of \(toolsets.count) on")
                    .font(.system(.title, design: .rounded).weight(.bold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(LK.Motion.respecting(reduceMotion, LK.Motion.snap), value: on)
                Text("What \(agentName) can use in this app. Other apps keep their own.")
                    .font(LK.Typography.subheadline)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            if !elsewhere.isEmpty { copying(elsewhere) }
        }
        .lkSoftCard(padding: 16)
    }

    /// Another app's set: a button each for one or two, a menu for more.
    private func copying(_ elsewhere: [String: [String]]) -> some View {
        let apps = elsewhere.map { (platform: $0.key, name: AgentToolsList.appName($0.key), keys: $0.value,
                                    same: AgentToolsList.changes(toMatch: $0.value, from: toolsets).isEmpty) }
            .sorted { ($0.name, $0.platform) < ($1.name, $1.platform) }
        return Group {
            if apps.count > 2 {
                Menu {
                    ForEach(apps, id: \.platform) { app in
                        Button { copy(from: app.keys, named: app.name) } label: {
                            if app.same { Label(app.name, systemImage: "checkmark") } else { Text(app.name) }
                        }
                        .accessibilityAddTraits(app.same ? .isSelected : [])
                    }
                } label: {
                    LKPillLabel("Copy From…", systemImage: "square.on.square")
                }
                .accessibilityHint("Uses the same tools as another app")
            } else {
                LKFlow(spacing: 8, lineSpacing: 2) {
                    ForEach(apps, id: \.platform) { app in
                        LKPillButton("Same as \(app.name)", systemImage: app.same ? "checkmark" : "square.on.square") {
                            copy(from: app.keys, named: app.name)
                        }
                        .accessibilityAddTraits(app.same ? .isSelected : [])
                    }
                }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // one line, whole
        .disabled(!connected || !pending.isEmpty)
    }

    /// Lekora's own tools, through its lekora-tools skill, so they work for every agent.
    private func lekoraTools(_ state: String) -> some View {
        LKRowsCard {
            LKToggleRow("Artifacts and Files", "square.on.square",
                        words: state == "missing" ? "Comes when Hermes next starts \(agentName)" : "Makes artifacts and sends you files",
                        isOn: Binding(get: { pendingSkill ?? (state == "on") }, set: { on in setLekoraSkill(on) }))
                .disabled(state == "missing" || pendingSkill != nil)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    // MARK: - Changes

    private func setLekoraSkill(_ on: Bool) {
        pendingSkill = on
        Task {
            defer { pendingSkill = nil }
            do {
                try await gateway.setSkill("lekora-tools", enabled: on, for: profileId)
                tools?.lekora_skill = on ? "on" : "off"
            } catch {
                toast = LKToast(text: "Couldn't change that: \(error.localizedDescription)")
            }
        }
    }

    private func load() async {
        guard connected else { return }
        do {
            tools = try await gateway.agentTools(for: profileId)
            failure = nil
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            if tools == nil { failure = error.localizedDescription } else {
                toast = LKToast(text: "Couldn't refresh: \(error.localizedDescription)")
            }
        }
    }

    /// Shown at once; back to how it was if Hermes didn't do it. `app`: copied from it, so Undo is offered
    /// for whatever Hermes did change.
    private func change(_ changes: [String: Bool], copying app: String? = nil) {
        pending.merge(changes) { $1 }
        Task {
            // Switched again meanwhile: that one's answer counts.
            defer { for (key, on) in changes where pending[key] == on { pending[key] = nil } }
            do {
                let now = try await gateway.setAgentTools(changes, for: profileId)
                tools = now
                let (done, left) = AgentToolsList.outcome(changes, now: now.toolsets)
                var words = left.isEmpty ? [] : [AgentToolsList.leftWords(left)]
                var undo: (() -> Void)?
                if let app, !done.isEmpty {
                    copied += 1
                    words.insert(left.isEmpty ? "Now the same as \(app)" : "Mostly the same as \(app).", at: 0)
                    undo = {
                        toast = nil
                        change(done.mapValues { !$0 })
                    }
                }
                if !words.isEmpty { toast = LKToast(text: words.joined(separator: " "), undo: undo) }
            } catch {
                toast = LKToast(text: "Couldn't change that: \(error.localizedDescription)")
            }
        }
    }

    /// Harmless, so no question: Undo puts back what was on.
    private func copy(from keys: [String], named app: String) {
        let changes = AgentToolsList.changes(toMatch: keys, from: toolsets)
        guard !changes.isEmpty else { return toast = LKToast(text: "Already the same as \(app)") }
        change(changes, copying: app)
    }
}

/// Personality voice (docs/voice.md §2): who's speaking (the agent's own Hermes personality, or
/// the user's own words) and how they talk: filler words, pauses, pace.
struct PersonalityVoiceView: View {
    let agentName: String
    /// Hermes' personalities for this agent (catgirl, helpful, hype…), from its Hermes settings.
    let presets: [String]
    let save: (AgentVoiceSettings) -> Void
    @State private var settings: AgentVoiceSettings
    @State private var custom: String

    init(agentName: String, settings: AgentVoiceSettings, presets: [String], save: @escaping (AgentVoiceSettings) -> Void) {
        self.agentName = agentName
        self.presets = presets
        self.save = save
        _settings = State(initialValue: settings)
        _custom = State(initialValue: settings.style_instructions ?? "")
    }

    var body: some View {
        Form {
            Section {
                choice("\(agentName)'s Own", detail: "As set up in Hermes: its persona and personality", source: "hermes", preset: nil)
                choice("My Own", detail: "Write the personality yourself", source: "custom", preset: nil)
            } header: {
                Text("Who's Speaking")
            }
            if !presets.isEmpty {
                Section {
                    ForEach(presets, id: \.self) { name in
                        choice(name.capitalized, detail: nil, source: "preset", preset: name)
                    }
                } header: {
                    Text("Hermes Personalities")
                } footer: {
                    Text("Only changes how \(agentName) sounds, not how it writes.")
                }
            }
            if settings.style_source == "custom" {
                Section {
                    TextEditor(text: $custom)
                        .frame(minHeight: 160)
                        .overlay(alignment: .topLeading) {
                            if custom.isEmpty {
                                Text("e.g. A laid-back surfer who laughs easily and says \"dude\" a lot.")
                                    .foregroundStyle(.tertiary)
                                    .padding(.top, 8)
                                    .padding(.leading, 5)
                                    .allowsHitTesting(false)
                            }
                        }
                } header: {
                    Text("Your Personality")
                } footer: {
                    Text("Describe how \(agentName) should sound: character, attitude, accent, catchphrases, and any delivery tags your voice understands (like [laughs] or (whispers)). Be direct and specific (\"swears in most sentences\" works better than \"a bit edgy\"); this takes priority over \(agentName)'s usual tone in voice chats. The model and its provider may still hold some things back. Saved when you leave this screen.")
                }
            }
            Section {
                level("Filler Words", \.fillers, ["None", "Some", "Lots"])
                level("Pauses", \.pauses, ["Few", "Natural", "Lots"])
                level("Pace", \.pace, ["Calm", "Natural", "Lively"])
            } header: {
                Text("Cadence")
            } footer: {
                Text("Filler words are the \"uh\", \"um\", \"like\" and \"you know\" of real speech; pauses are the beats between thoughts.\n\nWhile Personality Voice is on, \(agentName) is told (through Hermes, for each message) to write its replies the way it talks, like this. Its Hermes voice then says exactly that, so what you hear, what you read and what \(agentName) remembers are the same.")
            }
        }
        .navigationTitle("Voice Personality")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onDisappear(perform: commit)
    }

    private func choice(_ title: String, detail: String?, source: String, preset: String?) -> some View {
        Button {
            settings.style_source = source
            settings.style_preset = preset
            commit()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).foregroundStyle(.primary)
                    if let detail { Text(detail).font(LK.Typography.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if settings.style_source == source && settings.style_preset == preset {
                    Image(systemName: "checkmark").foregroundStyle(LK.Palette.accent).fontWeight(.semibold)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func binding<T>(_ key: WritableKeyPath<AgentVoiceSettings, T>) -> Binding<T> {
        Binding(get: { settings[keyPath: key] }, set: { settings[keyPath: key] = $0; commit() })
    }

    private func level(_ title: String, _ key: WritableKeyPath<AgentVoiceSettings, Int>, _ names: [String]) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            Text(title)
            Picker(title, selection: binding(key)) {
                ForEach(names.indices, id: \.self) { Text(names[$0]).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    /// Saved when a choice changes, and the text when leaving.
    private func commit() {
        var updated = settings
        let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.style_instructions = trimmed.isEmpty ? nil : trimmed
        guard updated != lastSaved else { return }
        lastSaved = updated
        save(updated)
    }

    @State private var lastSaved: AgentVoiceSettings?
}
