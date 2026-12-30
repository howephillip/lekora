import Foundation

// MARK: - Generic Protocol Envelope
public struct Envelope<T: Codable>: Codable {
    public let v: Int
    public let id: String
    public let type: String
    public let instance_id: String
    public let profile_id: String?
    /// Which of the agent's chats; absent: its main one (protocol.md §37).
    public let chat_id: String?
    public let ts: String
    public let data: T

    public init(
        v: Int = 1,
        id: String = UUID().uuidString,
        type: String,
        instance_id: String,
        profile_id: String? = nil,
        chat_id: String? = nil,
        ts: String = ISO8601DateFormatter().string(from: Date()),
        data: T
    ) {
        self.v = v
        self.id = id
        self.type = type
        self.instance_id = instance_id
        self.profile_id = profile_id
        self.chat_id = chat_id
        self.ts = ts
        self.data = data
    }
}

/// Just enough of an envelope to decide how to decode the rest.
public struct EnvelopeHeader: Codable {
    public let type: String
    public let id: String
    public let profile_id: String?
    public var chat_id: String? = nil
    /// The computer it came from; a message for another computer is ignored.
    public let instance_id: String?
}

// MARK: - Pairing Payloads
public struct PairRequestData: Codable, Equatable {
    public let pairing_token: String
    public let device_name: String
    public let client_version: String
    public let supported_proto_versions: [Int]

    public init(
        pairing_token: String,
        device_name: String,
        client_version: String = "1.0.0",
        supported_proto_versions: [Int] = [1]
    ) {
        self.pairing_token = pairing_token
        self.device_name = device_name
        self.client_version = client_version
        self.supported_proto_versions = supported_proto_versions
    }
}

public struct PairResponseData: Codable, Equatable {
    public let status: String
    public let proto_version: Int
    public let device_id: String
    public let device_token: String
    public let instance_name: String
    public let endpoints: [String]

    public init(
        status: String = "ok",
        proto_version: Int = 1,
        device_id: String,
        device_token: String,
        instance_name: String,
        endpoints: [String]
    ) {
        self.status = status
        self.proto_version = proto_version
        self.device_id = device_id
        self.device_token = device_token
        self.instance_name = instance_name
        self.endpoints = endpoints
    }
}

// MARK: - Session Handshake Payloads
public struct HelloData: Codable, Equatable {
    public let device_id: String
    public let device_token: String
    public let last_seq: Int
    /// Highest change number this phone has (0 = no cache); the host replays changes since
    /// it (docs/chat-history.md). Absent from apps before chat history.
    public let since_rev: Int?
    public let client_version: String
    public let proto_version: Int
    /// This app keeps several chats per agent (protocol.md §37). Without it, only main chats are sent.
    public var multi_chat: Bool? = nil

    public init(
        device_id: String,
        device_token: String,
        last_seq: Int = 0,
        since_rev: Int? = nil,
        client_version: String = "1.0.0",
        proto_version: Int = 1
    ) {
        self.device_id = device_id
        self.device_token = device_token
        self.last_seq = last_seq
        self.since_rev = since_rev
        self.client_version = client_version
        self.proto_version = proto_version
    }
}

public struct ProfileData: Codable, Identifiable, Equatable {
    public var id: String { profile_id }
    public let profile_id: String
    public let name: String
    public let avatar: String
    /// What this agent is for, from the Hermes profile's `profile.yaml` (optional).
    public let description: String?

    public init(profile_id: String, name: String, avatar: String, description: String? = nil) {
        self.profile_id = profile_id
        self.name = name
        self.avatar = avatar
        self.description = description
    }
}

/// `hello.ack.private`: that it's there is what matters (the PIN is asked about when Private is opened).
public struct PrivateSupport: Codable, Equatable {
    public var pin_set: Bool? = nil
}

public struct HelloAckData: Codable, Equatable {
    public let status: String
    public let current_seq: Int
    public let instance_name: String
    public let profiles: [ProfileData]
    /// The host's current change number (hosts with chat history).
    public let rev: Int?
    /// "changes" (only what changed since `since_rev` follows) or "recent" (each agent's
    /// newest messages follow; drop cached ones). Absent from older hosts.
    public let replay: String?
    /// Each agent's read marker: highest seq read on any of the user's phones.
    public let read: [String: Int]?
    /// True when messages carry the time they were saved (`at`).
    public let message_times: Bool?
    /// What this instance's agents call you ("" not chosen yet; absent from older plugins).
    public let user_name: String?
    /// The instance's addresses right now (docs/tailscale.md); the phone saves them.
    public var endpoints: [String]? = nil
    /// Each chat's Status Updates setting: "minimal" | "all" (docs/status-updates.md).
    public var status_updates: [String: String]? = nil
    /// Lekora may continue chats from other apps (docs/continuity.md; absent from older plugins).
    public var continuity_allowed: Bool? = nil
    /// An agent is being created or deleted right now, so the list is about to change; `profiles.changed`
    /// follows when it's over (docs/agent-lifecycle.md; absent from older plugins).
    public var profile_op_running: Bool? = nil
    /// The plugin remembers every message id for good, so sending one again is harmless, and says
    /// `replay.done` after the missed messages (docs/message-delivery.md; absent from older plugins).
    public var resend_safe: Bool? = nil
    /// This Hermes has a credential vault (docs/vault.md); absent from older plugins.
    public var vault: Bool? = nil
    /// The plugin can manage API keys (docs/keys.md); absent from older plugins.
    public var keys: Bool? = nil
    /// The plugin can check and set up the AI model (docs/setup-wizard.md); absent from older plugins.
    public var setup: Bool? = nil
    /// The plugin keeps private projects (docs/private-chats-wire.md); absent from older plugins.
    public var `private`: PrivateSupport? = nil
    /// Hermes can be restarted from the app (docs/restart.md). `boot` names this run of it: another one after a
    /// reconnect means it restarted. `restarting`: a restart is waiting.
    public var restart: Bool? = nil
    public var boot: String? = nil
    public var restarting: Bool? = nil
    /// The live chats, when the plugin keeps several per agent (protocol.md §37); absent from older plugins.
    public var chats: [LiveChat]? = nil

    public init(
        status: String = "ok",
        current_seq: Int,
        instance_name: String,
        profiles: [ProfileData],
        rev: Int? = nil,
        replay: String? = nil,
        read: [String: Int]? = nil,
        message_times: Bool? = nil,
        user_name: String? = nil
    ) {
        self.status = status
        self.current_seq = current_seq
        self.instance_name = instance_name
        self.profiles = profiles
        self.rev = rev
        self.replay = replay
        self.read = read
        self.message_times = message_times
        self.user_name = user_name
    }
}

// MARK: - Walking Skeleton Chat Payloads
/// `replay.done`: every missed message has been sent (docs/message-delivery.md).
struct ReplayDoneData: Codable { let rev: Int }
/// `chat.received`: the instance had this message, and it has been deleted since.
struct ChatReceivedData: Codable { let client_id: String }

public struct ChatSendData: Codable, Equatable {
    public let text: String
    /// Uploaded files sent with the message (docs/files.md).
    public let files: [String]?
    /// Set for a voice note (its one file is the recording; docs/voice.md).
    public let voice: VoiceDetails?
    /// Sent from a hands-free conversation: the reply is spoken (docs/voice.md §3).
    public let hands_free: Bool?
    /// "Ask to change" an artifact: which one (docs/artifacts.md).
    public let about: ArtifactRef?
    /// With `about`: comments on its lines, sent together.
    public let review: [ReviewComment]?
    /// In a call, cutting in: what of the agent's reply was actually heard, "" for nothing (docs/voice.md §3).
    public var heard: String? = nil
    /// A new chat's first message: the project it starts in (protocol.md §37).
    public var project_id: String? = nil

    public init(text: String, files: [String]? = nil, voice: VoiceDetails? = nil, hands_free: Bool? = nil,
                about: ArtifactRef? = nil, review: [ReviewComment]? = nil, heard: String? = nil) {
        self.heard = heard
        self.about = about
        self.review = review
        self.text = text
        self.files = files
        self.voice = voice
        self.hands_free = hands_free
    }
}

/// A voice note's length (seconds) and waveform (levels 0…1), for its bubble.
public struct VoiceDetails: Codable, Equatable, Hashable, Sendable {
    public let duration: Double
    public let waveform: [Double]

    public init(duration: Double, waveform: [Double]) {
        self.duration = duration
        self.waveform = waveform
    }
}

// MARK: - Files (docs/files.md)

/// A photo or file in a message, kept on the Hermes instance.
public struct ChatFile: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let file_id: String
    public let name: String
    public let mime: String
    public let size: Int
    /// image | video | audio | document
    public let kind: String

    public var id: String { file_id }
    public var isImage: Bool { kind == "image" }

    public init(file_id: String, name: String, mime: String, size: Int, kind: String) {
        self.file_id = file_id
        self.name = name
        self.mime = mime
        self.size = size
        self.kind = kind
    }
}

/// `copy_of`: the document this file is a copy of; nil is left out.
struct FileUploadBeginData: Codable { let name: String; let mime: String; let size: Int; var copy_of: String? = nil }
struct FileUploadBeginResult: Codable { let file_id: String; let chunk_size: Int }
struct FileUploadChunkData: Codable { let file_id: String; let offset: Int; let data: String }
struct FileUploadChunkResult: Codable { let file_id: String; let received: Int }
struct FileIdData: Codable { let file_id: String }
struct FileUploadEndResult: Codable { let file: ChatFile }
struct FileReadData: Codable { let file_id: String; let offset: Int }
struct FileReadResult: Codable { let file_id: String; let offset: Int; let data: String; let size: Int; let done: Bool }

// MARK: - Hearing replies (docs/voice.md §2)

/// An agent's voice settings, kept on the Hermes instance.
public struct AgentVoiceSettings: Codable, Equatable, Sendable {
    /// Voice replies: off | voice_notes | always
    public var speak: String
    /// Listen button: iphone | hermes
    public var engine: String
    /// An iPhone voice identifier; nil = the iPhone's default for its language.
    public var voice: String?
    /// 0…1 (0.5 = normal speed).
    public var rate: Double
    /// Voice replies: tts (the reply as written) | personality (rewritten as a voice script).
    public var style: String
    /// Personality voice: hermes (the agent's own Hermes persona) | preset (one of Hermes'
    /// personalities, `style_preset`) | custom (the user's words).
    public var style_source: String
    public var style_preset: String?
    /// Personality voice: the user's own personality, when `style_source` is custom.
    public var style_instructions: String?
    /// Personality voice cadence, each 0…2: filler words, pauses, pace.
    public var fillers: Int
    public var pauses: Int
    public var pace: Int

    public init(speak: String = "off", engine: String = "iphone", voice: String? = nil, rate: Double = 0.5,
                style: String = "tts", style_source: String = "hermes", style_preset: String? = nil,
                style_instructions: String? = nil, fillers: Int = 1, pauses: Int = 1, pace: Int = 1) {
        self.style_source = style_source
        self.style_preset = style_preset
        self.fillers = fillers
        self.pauses = pauses
        self.pace = pace
        self.speak = speak
        self.engine = engine
        self.voice = voice
        self.rate = rate
        self.style = style
        self.style_instructions = style_instructions
    }

    /// Hosts from before voice styles don't send them.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        speak = try c.decodeIfPresent(String.self, forKey: .speak) ?? "off"
        engine = try c.decodeIfPresent(String.self, forKey: .engine) ?? "iphone"
        voice = try c.decodeIfPresent(String.self, forKey: .voice)
        rate = try c.decodeIfPresent(Double.self, forKey: .rate) ?? 0.5
        style = try c.decodeIfPresent(String.self, forKey: .style) ?? "tts"
        style_instructions = try c.decodeIfPresent(String.self, forKey: .style_instructions)
        style_source = try c.decodeIfPresent(String.self, forKey: .style_source) ?? "hermes"
        style_preset = try c.decodeIfPresent(String.self, forKey: .style_preset)
        fillers = try c.decodeIfPresent(Int.self, forKey: .fillers) ?? 1
        pauses = try c.decodeIfPresent(Int.self, forKey: .pauses) ?? 1
        pace = try c.decodeIfPresent(Int.self, forKey: .pace) ?? 1
    }

    public static let standard = AgentVoiceSettings()
}

/// Whether the agent has a cloud voice set up in Hermes (and which).
public struct HermesVoiceInfo: Codable, Equatable, Sendable {
    public let available: Bool
    public let provider: String?
}

struct VoiceSettingsGetResult: Codable {
    let settings: AgentVoiceSettings
    let hermes_voice: HermesVoiceInfo
    let default_style_instructions: String?
}
/// Voice mode: this reply is a voice note (tts | personality), from its first word; or why its
/// audio can't be played.
struct VoiceReplyData: Codable {
    let message_id: String; let style: String; let problem: String?
    /// Its sound also comes as `voice.stream` while it's made (direct voice, docs/voice.md §4).
    let streaming: Bool?
}

/// Direct voice: sound for one part of a reply as it's made (base64: 16-bit mono PCM, or Opus packets when `codec` says so).
public struct VoiceStreamData: Codable, Sendable {
    public let message_id: String
    public let index: Int
    public let chunk: Int
    public let rate: Int
    public let data: String
    public let last: Bool?
    /// With the last chunk: the words of this part (the phone knows what was heard).
    public var text: String? = nil
    /// "opus": each packet follows its length (2 bytes, big-endian). nil: PCM.
    public var codec: String? = nil
    /// Opus, with a part's first chunk: samples to drop from the start of its sound.
    public var skip: Int? = nil
    /// The whole reply has been sent (nothing in `data`).
    public var end: Bool? = nil

    public init(message_id: String, index: Int, chunk: Int = 0, rate: Int = 24_000, data: String = "", last: Bool? = nil,
                text: String? = nil, codec: String? = nil, skip: Int? = nil, end: Bool? = nil) {
        self.message_id = message_id
        self.index = index
        self.chunk = chunk
        self.rate = rate
        self.data = data
        self.last = last
        self.text = text
        self.codec = codec
        self.skip = skip
        self.end = end
    }

    /// The end of a reply comes without sound.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        message_id = try c.decode(String.self, forKey: .message_id)
        index = try c.decodeIfPresent(Int.self, forKey: .index) ?? 0
        chunk = try c.decodeIfPresent(Int.self, forKey: .chunk) ?? 0
        rate = try c.decodeIfPresent(Int.self, forKey: .rate) ?? 24_000
        data = try c.decodeIfPresent(String.self, forKey: .data) ?? ""
        last = try c.decodeIfPresent(Bool.self, forKey: .last)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        codec = try c.decodeIfPresent(String.self, forKey: .codec)
        skip = try c.decodeIfPresent(Int.self, forKey: .skip)
        end = try c.decodeIfPresent(Bool.self, forKey: .end)
    }
}

/// `call.state`: whether this phone is in a hands-free call, and the compressed sound it can play.
struct CallStateData: Codable {
    let on: Bool
    var codecs = ["opus"]
}

// MARK: - Direct voice (docs/voice.md §4)

public struct DirectVoiceSettings: Codable, Equatable, Sendable {
    public struct Fish: Codable, Equatable, Sendable { public var voice_id: String; public var model: String; public var speed: Double }
    public struct ElevenLabs: Codable, Equatable, Sendable { public var voice_id: String; public var model_id: String }
    public struct OpenAI: Codable, Equatable, Sendable { public var base_url: String; public var model: String; public var voice: String }
    /// auto | fish | elevenlabs | openai | off
    public var source: String
    public var fish: Fish
    public var elevenlabs: ElevenLabs
    public var openai: OpenAI
}

public struct DirectVoiceInfo: Codable, Equatable, Sendable {
    public let settings: DirectVoiceSettings
    /// Where each service's key comes from: "app", a Hermes .env name (e.g. "FISH_API_KEY"), or "".
    public let keys: [String: String]
    /// Hermes' own streaming voice for this agent ("Hermes (elevenlabs)"), or nil when it can't stream it.
    public let hermes_streaming: String?
}

struct DirectVoiceKey: Codable { let provider: String; let value: String }
struct DirectVoiceSetData: Codable { let settings: DirectVoiceSettings; let key: DirectVoiceKey? }
struct DirectVoiceTestResult: Codable { let file: ChatFile }

// MARK: - An agent's tools in Lekora chats (docs/agent-tools.md)

public struct AgentToolset: Codable, Equatable, Identifiable, Sendable {
    public let key: String
    public let label: String
    public let description: String?
    public var enabled: Bool
    public var id: String { key }
}

public struct AgentToolsData: Codable, Equatable, Sendable {
    public var toolsets: [AgentToolset]
    /// The lists saved for the agent's other chat platforms (e.g. telegram), to copy from.
    public let elsewhere: [String: [String]]?
    public let problem: String?
    /// Lekora's own tools (artifacts, sending files) reach the agent through its lekora-tools skill
    /// (docs/agent-command.md): "on", "off" or "missing".
    public var lekora_skill: String?
}

struct AgentToolsChange: Codable { let changes: [String: Bool] }
struct VoiceSettingsData: Codable { let settings: AgentVoiceSettings }
/// A chat's Status Updates setting (docs/status-updates.md).
struct StatusUpdatesData: Codable { let value: String }
struct VoiceSpeakData: Codable { let seq: Int }
struct VoiceSpeakResult: Codable { let seq: Int; let file: ChatFile; let files: [ChatFile]? }
/// A spoken part of a reply in voice mode, to play at once.
struct VoiceSegmentData: Codable {
    let message_id: String; let index: Int; let file: ChatFile; let script: String?
    /// A small part's audio itself (base64), so it plays without fetching.
    let data: String?
}

struct VoiceLogData: Codable { let line: String }

/// How long a hands-free turn took on the phone, for the instance's log (docs/voice.md §3).
struct VoiceTimingData: Codable {
    let silence_wait: Double; let recognize: Double; let audio_received: Double; let playing: Double; let total: Double
    /// The sounds the iPhone noticed in the turn and how sure it was (for tuning).
    var sounds: String? = nil
}

/// Space the files take on a Hermes instance.
public struct FilesUsage: Codable, Equatable, Sendable {
    public let bytes: Int
    public let count: Int
}

public struct ChatMessageData: Codable, Equatable {
    public let seq: Int
    public let role: String
    public let text: String
    /// Set when this saved message replaces a live reply (`chat.draft`) on the phone.
    public let draft_id: String?
    /// Change number: new when saved, new again when corrected (docs/chat-history.md).
    public let rev: Int?
    /// On user messages: the `chat.send` id, so the sending phone matches its own bubble.
    public let client_id: String?
    /// When the host saved it, UTC ISO 8601 (docs/agents-home.md).
    public let at: String?
    /// An approval or question card (docs/prompts.md).
    public let card: PromptCard?
    /// Photos and files with the message (docs/files.md).
    public let files: [ChatFile]?
    /// A voice note, and what Hermes heard (docs/voice.md).
    public let voice: VoiceDetails?
    public let transcript: String?
    /// Voice mode: the reply in the agent's Hermes voice, in parts (docs/voice.md §2).
    public let spoken: [ChatFile]?
    /// Voice mode: this reply is a voice note (tts | personality), and why its audio couldn't be made.
    public let voicing: String?
    public let voice_problem: String?
    /// The id its spoken parts arrive under, when it wasn't streamed.
    public let voice_key: String?
    /// Personality voice: what was said (the reply rewritten as speech); `text` is what was written.
    public let spoken_text: String?
    /// An artifact made or changed (a card), or the one a request is about (docs/artifacts.md).
    public let artifact: ArtifactCard?
    public let about: ArtifactCard?
    /// Comments on the artifact's lines, sent together (docs/artifacts.md, "Comments").
    public let review: [ReviewComment]?
    /// The Hermes conversation it belongs to (docs/chats.md).
    public let session: String?
    /// A Delegated card: the agent's delegated work as a tree (docs/delegation.md).
    public let delegation: HelpersTree?
    /// In a group chat: which agent said it (its profile id; docs/group-chats.md).
    public let speaker: String?
    /// One of Hermes' own notices (role "system"), by group: board | memory | busy | lifecycle |
    /// background | progress | important (docs/status-updates.md).
    public let notice: String?
    /// A turn taken in another app ("Desktop", "Terminal", …; docs/continuity.md).
    public var from_app: String? = nil

    public init(seq: Int, role: String, text: String, draft_id: String? = nil,
                rev: Int? = nil, client_id: String? = nil, at: String? = nil, card: PromptCard? = nil,
                files: [ChatFile]? = nil, voice: VoiceDetails? = nil, transcript: String? = nil,
                spoken: [ChatFile]? = nil, voicing: String? = nil, voice_problem: String? = nil,
                voice_key: String? = nil, spoken_text: String? = nil,
                artifact: ArtifactCard? = nil, about: ArtifactCard? = nil, review: [ReviewComment]? = nil,
                session: String? = nil, delegation: HelpersTree? = nil, speaker: String? = nil,
                notice: String? = nil) {
        self.notice = notice
        self.speaker = speaker
        self.delegation = delegation
        self.session = session
        self.review = review
        self.artifact = artifact
        self.about = about
        self.voice_key = voice_key
        self.spoken_text = spoken_text
        self.spoken = spoken
        self.voicing = voicing
        self.voice_problem = voice_problem
        self.files = files
        self.voice = voice
        self.transcript = transcript
        self.seq = seq
        self.role = role
        self.text = text
        self.draft_id = draft_id
        self.rev = rev
        self.client_id = client_id
        self.at = at
        self.card = card
    }

    /// `at` as a date (nil if absent or unreadable).
    public var date: Date? {
        at.flatMap { try? Date($0, strategy: .iso8601) }
    }
}

// MARK: - Delegation (docs/delegation.md)
/// Work an agent delegated (board handoffs to other agents, and sub-agents), as a tree.
public struct HelpersTree: Codable, Equatable, Hashable, Sendable {
    /// working | done
    public var status: String
    public var helpers: [Helper]

    public init(status: String, helpers: [Helper]) {
        self.status = status
        self.helpers = helpers
    }

    public var isWorking: Bool { status == "working" }
    /// Still waiting, working or blocked.
    public var openCount: Int { helpers.filter(\.isOpen).count }

    /// One piece of delegated work: a board task given to an agent, or a sub-agent copy.
    public struct Helper: Codable, Equatable, Hashable, Identifiable, Sendable {
        public let id: String
        /// The work that delegated this one (nil: the agent itself did).
        public let parent: String?
        public let goal: String
        /// Who does it (profile id); nil for a sub-agent copy of the agent.
        public let agent: String?
        /// The board task (board handoffs), and its board.
        public let task: String?
        public let board: String?
        /// waiting | working | finishing | blocked | done | failed | stopped | timed_out
        public var status: String
        /// What it's doing now ("Web search").
        public var doing: String?
        public var steps: Int
        public let started_at: String?
        public var ended_at: String?
        /// What it reported back.
        public var summary: String?

        public init(id: String, parent: String? = nil, goal: String, agent: String? = nil, task: String? = nil,
                    board: String? = nil, status: String, doing: String? = nil, steps: Int = 0,
                    started_at: String? = nil, ended_at: String? = nil, summary: String? = nil) {
            self.task = task
            self.board = board
            self.id = id
            self.parent = parent
            self.goal = goal
            self.agent = agent
            self.status = status
            self.doing = doing
            self.steps = steps
            self.started_at = started_at
            self.ended_at = ended_at
            self.summary = summary
        }

        public var isOpen: Bool { !["done", "failed", "stopped", "timed_out"].contains(status) }
        /// Something to stop: a sub-agent at work, or a board task whose worker is running.
        public var canStop: Bool { task == nil ? (status == "working" || status == "finishing") : status == "working" }
        public var startedDate: Date? { started_at.flatMap { try? Date($0, strategy: .iso8601) } }
        public var endedDate: Date? { ended_at.flatMap { try? Date($0, strategy: .iso8601) } }
    }

    /// One row of the tree: a helper and how deep it sits (0 = started by the agent itself).
    public struct Row: Identifiable, Equatable, Sendable {
        public let helper: Helper
        public let depth: Int
        public var id: String { helper.id }
    }

    /// Helpers in tree order: each followed by the helpers it started.
    public var rows: [Row] {
        let ids = Set(helpers.map(\.id))
        var out: [Row] = []
        func add(_ parent: String?, _ depth: Int) {
            for helper in helpers where helper.parent.flatMap({ ids.contains($0) ? $0 : nil }) == parent {
                out.append(Row(helper: helper, depth: depth))
                add(helper.id, depth + 1)
            }
        }
        add(nil, 0)
        return out
    }
}

public struct DelegationStopRequest: Codable, Equatable, Sendable {
    public let seq: Int
    public let helper_id: String?
}

public struct DelegationStopData: Codable, Equatable, Sendable {
    public let stopped: [String]
}

// MARK: - Analytics (docs/analytics.md)
/// Usage and spend for a period, across every agent (or one), from Hermes; and what providers report.
public struct AnalyticsReport: Codable, Equatable, Sendable {
    public struct Totals: Codable, Equatable, Sendable {
        public let cost_usd: Double
        public let tokens: Int
        public let sessions: Int
    }
    public struct Day: Codable, Equatable, Sendable, Identifiable {
        public let day: String
        public let cost_usd: Double
        public let tokens: Int
        public var id: String { day }
        /// The day at midnight on this phone's clock (not UTC, which can fall on the evening before).
        public var date: Date? {
            let parts = day.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3 else { return nil }
            return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        }
    }
    public struct Agent: Codable, Equatable, Sendable, Identifiable {
        public let profile_id: String
        public let cost_usd: Double
        public let tokens: Int
        public let sessions: Int
        public var id: String { profile_id }
    }
    public struct Model: Codable, Equatable, Sendable, Identifiable {
        public let model: String
        public let cost_usd: Double
        public let tokens: Int
        public var id: String { model }
    }
    public struct Source: Codable, Equatable, Sendable, Identifiable {
        public let source: String
        public let cost_usd: Double
        public let tokens: Int
        public var id: String { source }
    }
    public struct Account: Codable, Equatable, Sendable, Identifiable {
        public struct Window: Codable, Equatable, Sendable, Hashable {
            public let label: String
            public let used_percent: Double?
            public let detail: String?
            public let reset_at: String?
        }
        public let provider: String
        public let title: String?
        public let plan: String?
        public let windows: [Window]?
        public let details: [String]?
        public let unavailable_reason: String?
        public let agents: [String]?
        public var id: String { provider + (agents ?? []).joined(separator: ",") }
    }

    public let days: Int
    public let since: String
    public let totals: Totals
    public let daily: [Day]
    public let by_agent: [Agent]
    public let by_model: [Model]
    public let by_source: [Source]
    public let estimated: Bool?
    public let accounts: [Account]
}

struct AnalyticsRequest: Codable { let days: Int; let profile_id: String? }

// MARK: - Skills (docs/skills.md)
public struct SkillInfo: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let name: String
    public let description: String
    public let category: String?
    /// builtin | hub | local | external
    public let source: String
    public var enabled: Bool
    public let essential: Bool?
    public let trust: String?
    public var id: String { name }
}

public struct SkillDetail: Codable, Equatable, Sendable {
    public let skill: SkillInfo
    public let content: String
}

public struct CatalogSkill: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let name: String
    public let identifier: String
    public let source: String
    public let trust_level: String
    public let description: String
    public var id: String { identifier }
}

public struct SkillScan: Codable, Equatable, Sendable {
    public struct Finding: Codable, Equatable, Hashable, Sendable {
        public let severity: String
        public let category: String?
        public let file: String?
        public let line: Int?
        public let description: String
    }
    public let name: String?
    public let source: String?
    public let trust_level: String?
    /// safe | caution | dangerous
    public let verdict: String?
    public let summary: String?
    /// allow | ask | block
    public let policy: String
    public let policy_reason: String?
    public let findings: [Finding]
}

public struct SkillDraft: Codable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let category: String?
    public let content: String
}

struct SkillsListData: Codable { let skills: [SkillInfo] }

/// A skill across every agent (one Skills page; docs/skills.md).
public struct SharedSkill: Codable, Equatable, Hashable, Identifiable, Sendable {
    public struct Agent: Codable, Equatable, Hashable, Sendable {
        public let profile_id: String
        public let source: String
        public var enabled: Bool
        public let essential: Bool?
        public let trust: String?
    }
    public let name: String
    public let description: String
    public let category: String?
    public var agents: [Agent]
    public var id: String { name }
}
struct SharedSkillsData: Codable { let skills: [SharedSkill] }
struct SkillCopyRequest: Codable { let name: String; let to: [String] }
public struct SkillCopyResult: Codable, Equatable, Sendable {
    public struct Failure: Codable, Equatable, Sendable { public let profile_id: String; public let reason: String }
    public let name: String
    public let added: [String]
    public let failed: [Failure]
}
struct SkillResult: Codable { let skill: SkillInfo }
struct SkillNameRequest: Codable { let name: String }
struct SkillEnableRequest: Codable { let name: String; let enabled: Bool }
struct SkillSearchRequest: Codable { let query: String }
struct SkillSearchResult: Codable { let results: [CatalogSkill] }
struct SkillIdentifierRequest: Codable { let identifier: String }
struct SkillRemoveResult: Codable { let name: String; let backup: String? }
struct SkillDraftRequest: Codable { let description: String }
/// `base`: the fingerprint of the version an edit started from; the plugin refuses it when the file has changed since.
struct SkillSaveRequest: Codable { let name: String?; let content: String; let category: String?; let create: Bool; var base: String? }

// MARK: - Live calls (docs/live-calls.md)
/// The call engines an agent can use, and the one chosen (kept until changed).
public struct LiveEngines: Codable, Equatable, Sendable {
    public struct Engine: Codable, Equatable, Hashable, Identifiable, Sendable {
        public let id: String
        public let name: String
        public let available: Bool
        public let reason: String?
    }
    public let engine: String
    public let engines: [Engine]
}
public struct LiveStartResult: Codable, Equatable, Sendable {
    public let engine: String
    public let session_id: String?
    public let livekit_url: String?
    public let token: String?
}
public struct LiveAudioData: Codable, Sendable { public let data: String }
public struct LiveEventData: Codable, Sendable {
    /// transcript | working | done | error | closed
    public let kind: String
    public let who: String?
    public let text: String?
}
struct LiveEngineRequest: Codable { let engine: String }
struct LiveAskRequest: Codable { let text: String }
struct LiveAskResult: Codable { let text: String }
struct LiveMuteRequest: Codable { let muted: Bool }
struct LiveMuteResult: Codable { let muted: Bool }
struct LiveStopResult: Codable { let stopped: Bool }

// MARK: - Call model (docs/voice.md §3)
public struct CallModelData: Codable, Equatable, Sendable {
    public var model: String?
    public var provider: String?
    /// The agent has AIML API, so its models can answer calls too (absent from older plugins).
    public var aimlapi: Bool?
    public init(model: String? = nil, provider: String? = nil, aimlapi: Bool? = nil) {
        self.model = model
        self.provider = provider
        self.aimlapi = aimlapi
    }
}

// MARK: - Backup models (docs/backup-models.md, protocol.md §32)
/// The models an agent tries, in order, when its main model fails.
public struct BackupModelsData: Codable, Equatable, Sendable {
    public struct Main: Codable, Equatable, Sendable {
        public let provider: String
        public let model: String
    }
    public struct Backup: Codable, Equatable, Sendable {
        /// The saved entry's own id, to keep it with whatever else it holds.
        public let ref: String
        public let provider: String
        public let model: String
    }
    public let main: Main?
    public let backups: [Backup]
    /// Every agent has this same list.
    public let same_for_all: Bool
    /// How many agents there are.
    public let agents: Int
    /// After `set` with `all`: the agents it couldn't be written for.
    public var failed: [String]?
}
/// One entry of the new list: a saved one by its `ref`, or a new one.
public struct BackupEntry: Codable, Equatable, Sendable {
    public var ref: String?
    public var provider: String?
    public var model: String?
}
struct BackupModelsRequest: Codable { let backups: [BackupEntry]; let all: Bool }

// MARK: - Vault (docs/vault.md, protocol.md §31)

/// Where one agent keeps one saved item. Not secret: the password isn't in it.
struct VaultRef: Codable, Equatable, Hashable, Sendable {
    let profile_id: String
    let handle: String
}

/// A saved login, card or address, without anything secret.
struct VaultItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    let kind: String  // "login" | "payment" | "address"
    let label: String
    var website: String?  // origin, "https://host[:port]"
    var username: String?
    let refs: [VaultRef]
    let agents: [String]
    /// What Hermes found when it looked up the sign-in page (docs/vault.md).
    var check: VaultCheck? = nil

    var id: String { refs.map { "\($0.profile_id)/\($0.handle)" }.sorted().joined(separator: " ") }
    var isLogin: Bool { kind == "login" }
}

/// `status`: checking | found | confirmed | ask | not_found; any other shows nothing.
struct VaultCheck: Codable, Equatable, Hashable, Sendable {
    let status: String
    /// With `ask`: the other site it found.
    var website: String?
    /// With `found`: what had been typed.
    var entered: String?

    init(status: String, website: String? = nil, entered: String? = nil) {
        self.status = status
        self.website = website
        self.entered = entered
    }

    /// Never stops the list loading, whatever a newer plugin sends.
    init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        status = (try? c?.decode(String.self, forKey: .status)) ?? ""
        website = try? c?.decode(String.self, forKey: .website)
        entered = try? c?.decode(String.self, forKey: .entered)
    }
}

struct VaultListData: Codable, Equatable, Sendable {
    let items: [VaultItem]
    /// Agents whose vault couldn't be read.
    let unreadable: [String]
}

/// `vault.reveal` and `vault.remove`.
struct VaultRefsRequest: Codable, Sendable { let refs: [VaultRef] }
struct VaultRemoveResult: Codable, Sendable { let removed: Int }

/// A password on its way to the screen or the pasteboard. Printing one never shows it.
struct VaultSecret: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let password: String
    /// The agents hold different passwords; this is the first ref's.
    let differs: Bool

    var description: String { "VaultSecret(hidden)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// `vault.save`. `refs`: the entry being changed. No `password`: the saved one is kept.
struct VaultSaveRequest: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var refs: [VaultRef]?
    var website: String
    var username: String
    var password: String?
    var label: String?
    var agents: [String]

    var description: String { "VaultSaveRequest(hidden)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

struct VaultSaveResult: Codable, Sendable { let item: VaultItem }

// MARK: - MCP servers (docs/mcp.md)
/// A server across every agent that has it.
public struct McpServer: Codable, Equatable, Hashable, Identifiable, Sendable {
    public struct Agent: Codable, Equatable, Hashable, Sendable {
        public let profile_id: String
        public var enabled: Bool
        public let tools: String
        /// Account sign-in servers only.
        public let signed_in: Bool?
    }
    public let name: String
    public let description: String
    /// catalog | registry | custom | plugin
    public let source: String
    /// url | command
    public let kind: String
    public let url: String?
    public let command: String?
    /// none | key | oauth
    public let auth: String
    public var agents: [Agent]
    public var id: String { name }
}
/// A setting a server needs (an address, an API key…).
public struct McpNeed: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let prompt: String
    public let secret: Bool
    public let required: Bool
    public let `default`: String?
}
public struct McpCatalogEntry: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let name: String
    public let description: String
    /// none | api_key | oauth
    public let auth: String
    public let needs: [McpNeed]
    public let preregistered: Bool?
    public let url: String?
    public let installed_for: [String]
    public var id: String { name }
}
public struct McpRegistryResult: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let title: String
    public let description: String
    public let version: String
    /// url | command | nil (can't run here)
    public let kind: String?
    public let needs: [McpNeed]
    public let runnable: Bool
    public let reason: String?
    public let website: String?
    public let repository: String?
}
public struct McpTestResult: Codable, Equatable, Sendable {
    public struct Tool: Codable, Equatable, Hashable, Sendable { public let name: String; public let description: String }
    public let ok: Bool
    public let tools: [Tool]?
    public let failure: String?
    public let error: String?
    public let sign_in: Bool?
}
public struct McpAddRequest: Codable, Equatable, Sendable {
    public var source: String
    public var name: String?
    public var id: String?
    public var to: [String]
    public var values: [String: String]?
    public var url: String?
    public var bearer: String?
    public var oauth: Bool?
    public var command: String?
    public var args: [String]?
    public var env: [String: String]?
    public var description: String?
    public init(source: String, name: String? = nil, id: String? = nil, to: [String], values: [String: String]? = nil,
                url: String? = nil, bearer: String? = nil, oauth: Bool? = nil, command: String? = nil, args: [String]? = nil,
                env: [String: String]? = nil, description: String? = nil) {
        self.source = source; self.name = name; self.id = id; self.to = to; self.values = values; self.url = url
        self.bearer = bearer; self.oauth = oauth; self.command = command; self.args = args; self.env = env
        self.description = description
    }
}
public struct McpChangeResult: Codable, Equatable, Sendable {
    public struct Failure: Codable, Equatable, Sendable { public let profile_id: String; public let reason: String }
    public let name: String
    public let added: [String]
    public let failed: [Failure]
    public let test: McpTestResult?
}
public struct McpSignIn: Codable, Equatable, Sendable {
    public let flow_id: String?
    /// starting | authorization_required | approved | error
    public let status: String
    public let authorization_url: String?
    public let error: String?
    public let tools: [McpTestResult.Tool]?
}
struct McpServersData: Codable { let servers: [McpServer] }
struct McpCatalogData: Codable { let entries: [McpCatalogEntry] }
struct McpRegistryData: Codable { let results: [McpRegistryResult] }
struct McpQuery: Codable { let query: String }
struct McpNameRequest: Codable { let name: String }
struct McpEnableRequest: Codable { let name: String; let enabled: Bool }
struct McpEnableResult: Codable { let name: String; let enabled: Bool }
struct McpCopyRequest: Codable { let name: String; let to: [String] }
struct McpSignInStart: Codable { let name: String; let redirect_uri: String; let share_with: [String]? }
struct McpSignInFinish: Codable { let flow_id: String; let callback_url: String }
struct McpFlowRequest: Codable { let flow_id: String }
struct McpCancelResult: Codable { let cancelled: Bool }

// MARK: - Slash commands (docs/slash-commands.md)
/// A command an agent can use, from Hermes' own lists.
public struct SlashCommand: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let description: String
    /// e.g. "[manual|smart|off]" or "<prompt>"
    public let args: String
    /// Fixed options for the first argument, e.g. ["manual", "smart", "off"].
    public let choices: [String]
    public let aliases: [String]
    /// "hermes", "plugin", "skill" or "quick"
    public let group: String
    public let category: String

    public init(name: String, description: String, args: String = "", choices: [String] = [],
                aliases: [String] = [], group: String = "hermes", category: String = "") {
        self.name = name
        self.description = description
        self.args = args
        self.choices = choices
        self.aliases = aliases
        self.group = group
        self.category = category
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        args = try c.decodeIfPresent(String.self, forKey: .args) ?? ""
        choices = try c.decodeIfPresent([String].self, forKey: .choices) ?? []
        aliases = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? "hermes"
        category = try c.decodeIfPresent(String.self, forKey: .category) ?? ""
    }

    /// Takes something after the name (an argument or an option).
    public var takesArguments: Bool { !args.isEmpty || !choices.isEmpty }
}

public struct CommandsListResult: Codable, Equatable {
    public let commands: [SlashCommand]
    public let fingerprint: String
}

public struct EmptyData: Codable, Equatable {
    public init() {}
}

// MARK: - Chat settings (docs/chat-settings.md)
/// A chat's current settings, as Hermes has them. Any part can be nil (couldn't be read).
public struct ChatSettingsData: Codable, Equatable, Sendable {
    public struct Model: Codable, Equatable, Sendable {
        public let model: String
        public let provider: String?
        /// Set for this chat only (else the agent's default).
        public let this_chat: Bool?
    }
    public struct Reasoning: Codable, Equatable, Sendable {
        public var effort: String
        public let this_chat: Bool?
    }
    public struct Personality: Codable, Equatable, Sendable {
        public struct Option: Codable, Equatable, Hashable, Sendable {
            public let name: String
            public let description: String?
        }
        public var current: String
        public let options: [Option]
    }
    public struct Usage: Codable, Equatable, Sendable {
        public let input_tokens: Int?
        public let output_tokens: Int?
        public let total_tokens: Int?
        public let context_tokens: Int?
        public let context_length: Int?
        public let cost_usd: Double?
    }

    public var model: Model?
    public var reasoning: Reasoning?
    public var show_reasoning: Bool?
    public var fast: String?
    public var yolo: Bool?
    public var personality: Personality?
    public var approvals: String?
    public var title: String?
    public var usage: Usage?

    public init(model: Model? = nil, reasoning: Reasoning? = nil, show_reasoning: Bool? = nil, fast: String? = nil,
                yolo: Bool? = nil, personality: Personality? = nil, approvals: String? = nil, title: String? = nil,
                usage: Usage? = nil) {
        self.model = model
        self.reasoning = reasoning
        self.show_reasoning = show_reasoning
        self.fast = fast
        self.yolo = yolo
        self.personality = personality
        self.approvals = approvals
        self.title = title
        self.usage = usage
    }

    /// The agent runs risky commands without asking: auto-approve in this chat, or approvals off.
    public var runsWithoutAsking: Bool { yolo == true || approvals == "off" }

    /// Only what every chat with the agent has in common.
    public var agentsOnly: ChatSettingsData {
        ChatSettingsData(show_reasoning: show_reasoning, personality: personality, approvals: approvals)
    }
}

/// A setting's new value: text or on/off.
public enum SettingValue: Codable, Equatable, Sendable {
    case text(String)
    case flag(Bool)

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let value): try container.encode(value)
        case .flag(let value): try container.encode(value)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let flag = try? container.decode(Bool.self) { self = .flag(flag) } else { self = .text(try container.decode(String.self)) }
    }
}

struct SettingChangeData: Codable { let key: String; let value: SettingValue }
struct SettingActionData: Codable { let action: String }
public struct SettingCommandResult: Codable, Equatable { public let command: String? }

// MARK: - Model picker details (docs/model-picker.md)
/// A model with its prices (USD per million tokens) and abilities, where known.
public struct CatalogModel: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String?
    public let maker: String?
    public let maker_name: String?
    public let created: Int?
    public let context: Int?
    public let input: Double?
    public let output: Double?
    public let cache_read: Double?
    public let free: Bool?
    public let reasoning: Bool?
    public let vision: Bool?
    // What AIML API says on top (absent for other providers and from older plugins).
    public let files: Bool?
    public let web_search: Bool?
    public let audio: Bool?
    /// The provider says it doesn't keep what's sent ("zero data retention").
    public let zdr: Bool?
    /// A fraction: 0.55 is 55% off.
    public let discount: Double?
    /// Its rank by popularity, 1 the most.
    public let popular: Int?
    public let description: String?
    public let max_output: Int?

    public init(id: String, name: String? = nil, maker: String? = nil, maker_name: String? = nil, created: Int? = nil,
                context: Int? = nil, input: Double? = nil, output: Double? = nil, cache_read: Double? = nil,
                free: Bool? = nil, reasoning: Bool? = nil, vision: Bool? = nil, files: Bool? = nil,
                web_search: Bool? = nil, audio: Bool? = nil, zdr: Bool? = nil, discount: Double? = nil,
                popular: Int? = nil, description: String? = nil, max_output: Int? = nil) {
        self.id = id
        self.name = name
        self.maker = maker
        self.maker_name = maker_name
        self.created = created
        self.context = context
        self.input = input
        self.output = output
        self.cache_read = cache_read
        self.free = free
        self.reasoning = reasoning
        self.vision = vision
        self.files = files
        self.web_search = web_search
        self.audio = audio
        self.zdr = zdr
        self.discount = discount
        self.popular = popular
        self.description = description
        self.max_output = max_output
    }
}

public struct CatalogResult: Codable, Equatable {
    public let provider: String
    public let models: [CatalogModel]
    public let complete: Bool
}

/// A company running a model (an OpenRouter host, or one of AIML API's companies).
public struct ModelHost: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { tag }
    public let name: String
    public let tag: String
    public let input: Double?
    public let output: Double?
    public let cache_read: Double?
    public let discount: Double?
    public let context: Int?
    public let max_output: Int?
    public let quantization: String?
    public let uptime: Double?
    /// Where the company is based (ISO country code), and its policies.
    public var country: String? = nil
    public var privacy_url: String? = nil
    public var terms_url: String? = nil
    /// AIML API's usual company for the model.
    public var `default`: Bool? = nil
}

public struct RoutingChoice: Codable, Equatable, Sendable {
    /// balanced, cheapest, fastest, one, prefer, only (or custom: set by hand in Hermes' config)
    public let mode: String
    public let hosts: [String]
    /// OpenRouter only uses hosts that don't store or train on your prompts.
    public let no_training: Bool?
    public let backup: String?
    /// How AIML's "opentree" picks among its own suppliers: price, throughput, or nil (its default).
    public let sort: String?

    public init(mode: String, hosts: [String] = [], no_training: Bool? = nil, backup: String? = nil, sort: String? = nil) {
        self.sort = sort
        self.mode = mode
        self.hosts = hosts
        self.no_training = no_training
        self.backup = backup
    }
}

public struct HostsResult: Codable, Equatable {
    public let model: String
    public let hosts: [ModelHost]
    public let routing: RoutingChoice
    /// Whose hosts these are ("aimlapi"; absent from older plugins).
    public var provider: String? = nil
}

struct CatalogRequestData: Codable { let provider: String; let models: [String] }
/// `provider` nil: OpenRouter (nothing is sent, as before AIML API).
struct ModelRequestData: Codable { let model: String; var provider: String? = nil }
struct RoutingRequestData: Codable {
    let model: String
    var provider: String? = nil
    let mode: String
    let hosts: [String]
    let no_training: Bool
    var sort: String? = nil
}

// MARK: - Approval and question cards (docs/prompts.md)
/// An agent asking for permission to do something risky, or asking you a question.
public struct PromptCard: Codable, Equatable, Sendable {
    /// `confirm`: a slash command such as /new asking to be confirmed. `model`: Hermes' model
    /// picker (/model). `choice`: Hermes' choice picker (/reasoning, /fast…). `login`: the agent is on a
    /// sign-in page with no saved login (docs/vault.md).
    public enum Kind: Codable, Equatable, Hashable, Sendable {
        case approval, question, confirm, model, choice, login
        /// A kind a newer Lekora added: kept as it came, shown as the message's one-line summary.
        case other(String)

        private static let known: [String: Kind] = ["approval": .approval, "question": .question, "confirm": .confirm,
                                                    "model": .model, "choice": .choice, "login": .login]

        public var name: String {
            if case .other(let name) = self { return name }
            return Self.known.first { $0.value == self }?.key ?? ""
        }

        public var isKnown: Bool {
            if case .other = self { return false }
            return true
        }

        public init(from decoder: Decoder) throws {
            let name = try decoder.singleValueContainer().decode(String.self)
            self = Self.known[name] ?? .other(name)
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(name)
        }
    }

    /// One provider in the model picker, with the models Hermes can switch to.
    public struct ModelProvider: Codable, Equatable, Hashable, Sendable {
        public let slug: String
        public let name: String
        public let models: [String]
        public let isCurrent: Bool
        public let totalModels: Int
        public let modelLabels: [String: String]?

        enum CodingKeys: String, CodingKey {
            case slug, name, models
            case isCurrent = "is_current", totalModels = "total_models", modelLabels = "model_labels"
        }

        public init(slug: String, name: String, models: [String], isCurrent: Bool = false,
                    totalModels: Int? = nil, modelLabels: [String: String]? = nil) {
            self.slug = slug
            self.name = name
            self.models = models
            self.isCurrent = isCurrent
            self.totalModels = totalModels ?? models.count
            self.modelLabels = modelLabels
        }
    }

    /// One option in a choice picker.
    public struct Option: Codable, Equatable, Hashable, Sendable {
        public let value: String
        public let label: String
        public let isCurrent: Bool

        enum CodingKeys: String, CodingKey {
            case value, label
            case isCurrent = "is_current"
        }

        public init(value: String, label: String, isCurrent: Bool = false) {
            self.value = value
            self.label = label
            self.isCurrent = isCurrent
        }
    }

    public struct ChosenModel: Codable, Equatable, Sendable {
        public let model: String
        public let provider: String
        public let providerName: String?
        /// "session" or "global" when chosen explicitly.
        public let scope: String?

        enum CodingKeys: String, CodingKey {
            case model, provider, scope
            case providerName = "provider_name"
        }
    }

    public let kind: Kind
    public let id: String
    public var status: String
    /// Confirm: e.g. "Confirm /new".
    public let title: String?
    // Approval (and what a confirmation will do, in `description`)
    public let command: String?
    public let description: String?
    public let smartDenied: Bool?
    public let expiresAt: String?
    public var reason: String?
    // Question
    public let question: String?
    public let multiSelect: Bool?
    public var answer: String?
    /// Approval: the choices Hermes allows (once / session / always / deny). Question: its options.
    public let choices: [String]
    // Model picker
    public let currentModel: String?
    public let currentProvider: String?
    public let providers: [ModelProvider]?
    public var chosen: ChosenModel?
    // Choice picker (title in `title`)
    public let options: [Option]?
    // Login: the website (an origin), the same without its scheme, and whose Vault gets the login. Never
    // the user name or the password.
    public var site: String? = nil
    public var website: String? = nil
    public var agent: String? = nil

    enum CodingKeys: String, CodingKey {
        case kind, id, status, title, command, description, reason, question, answer, choices
        case smartDenied = "smart_denied", expiresAt = "expires_at", multiSelect = "multi_select"
        case currentModel = "current_model", currentProvider = "current_provider", providers, chosen, options
        case site, website, agent
    }

    public init(kind: Kind, id: String, status: String = "pending", title: String? = nil, command: String? = nil,
                description: String? = nil, smartDenied: Bool? = nil, expiresAt: String? = nil,
                reason: String? = nil, question: String? = nil, multiSelect: Bool? = nil,
                answer: String? = nil, choices: [String] = [], currentModel: String? = nil,
                currentProvider: String? = nil, providers: [ModelProvider]? = nil, chosen: ChosenModel? = nil,
                options: [Option]? = nil, site: String? = nil, website: String? = nil, agent: String? = nil) {
        self.site = site
        self.website = website
        self.agent = agent
        self.currentModel = currentModel
        self.currentProvider = currentProvider
        self.providers = providers
        self.chosen = chosen
        self.options = options
        self.kind = kind
        self.id = id
        self.status = status
        self.title = title
        self.command = command
        self.description = description
        self.smartDenied = smartDenied
        self.expiresAt = expiresAt
        self.reason = reason
        self.question = question
        self.multiSelect = multiSelect
        self.answer = answer
        self.choices = choices
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        // A kind from a newer Lekora may use these names for other things: nothing else of it is read, so it
        // can't stop a chat loading.
        guard kind.isKnown else {
            id = (try? c.decode(String.self, forKey: .id)) ?? ""
            status = (try? c.decode(String.self, forKey: .status)) ?? "pending"
            title = nil; command = nil; description = nil; smartDenied = nil; expiresAt = nil; reason = nil
            question = nil; multiSelect = nil; answer = nil; choices = []
            currentModel = nil; currentProvider = nil; providers = nil; chosen = nil; options = nil
            return
        }
        id = try c.decode(String.self, forKey: .id)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "pending"
        site = try c.decodeIfPresent(String.self, forKey: .site)
        website = try c.decodeIfPresent(String.self, forKey: .website)
        agent = try c.decodeIfPresent(String.self, forKey: .agent)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        command = try c.decodeIfPresent(String.self, forKey: .command)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        smartDenied = try c.decodeIfPresent(Bool.self, forKey: .smartDenied)
        expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        question = try c.decodeIfPresent(String.self, forKey: .question)
        multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect)
        answer = try c.decodeIfPresent(String.self, forKey: .answer)
        choices = try c.decodeIfPresent([String].self, forKey: .choices) ?? []
        currentModel = try c.decodeIfPresent(String.self, forKey: .currentModel)
        currentProvider = try c.decodeIfPresent(String.self, forKey: .currentProvider)
        providers = try c.decodeIfPresent([ModelProvider].self, forKey: .providers)
        chosen = try c.decodeIfPresent(ChosenModel.self, forKey: .chosen)
        options = try c.decodeIfPresent([Option].self, forKey: .options)
    }

    /// Something only you can unblock (the agent is waiting): approvals, questions, confirmations and
    /// logins. Pickers you opened yourself don't count.
    public var needsAttention: Bool { kind == .approval || kind == .question || kind == .confirm || kind == .login }

    public var isPending: Bool { status == "pending" }

    /// When Hermes stops waiting (approvals).
    public var expiryDate: Date? { expiresAt.flatMap { try? Date($0, strategy: .iso8601) } }

    /// Pending and not past its deadline.
    public func isOpen(now: Date = Date()) -> Bool {
        guard isPending else { return false }
        if let expiry = expiryDate, expiry <= now { return false }
        return true
    }
}

public struct PromptRespondData: Codable, Equatable {
    public let card_id: String
    public let choice: String?
    public let reason: String?
    public let answers: [String]?
    public let text: String?
    public let model: String?
    public let provider: String?
    public let confirmed: Bool?
    /// Model picker: "session" (this chat only) or "global" (the agent's default).
    public let scope: String?
    /// A picker put away without choosing (the Model button's list).
    public let cancel: Bool?

    public init(card_id: String, choice: String? = nil, reason: String? = nil,
                answers: [String]? = nil, text: String? = nil, model: String? = nil,
                provider: String? = nil, confirmed: Bool? = nil, scope: String? = nil, cancel: Bool? = nil) {
        self.scope = scope
        self.cancel = cancel
        self.card_id = card_id
        self.choice = choice
        self.reason = reason
        self.answers = answers
        self.text = text
        self.model = model
        self.provider = provider
        self.confirmed = confirmed
    }
}

/// `prompt.respond` for a login card: what was typed, to the host only, and never printed.
struct LoginAnswerData: Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let card_id: String
    let username: String
    let password: String

    var description: String { "LoginAnswerData" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// `model.picker.result`: the Model button's list, for this phone only (never in the chat).
public struct ModelPickerResult: Codable, Equatable {
    public let card: PromptCard
}

public struct PromptRespondAckData: Codable, Equatable {
    public let card_id: String
    public let status: String
    /// With `needs_confirmation`: why Hermes wants you to confirm (e.g. an expensive model).
    public let message: String?
    /// With `chosen` on a model card: Hermes said it switched (older plugins don't say).
    public var switched: Bool?
}

// MARK: - Chat history and read state (docs/chat-history.md)
/// A page of one agent's messages older than `before_seq` (all, when nil).
public struct HistoryFetchData: Codable, Equatable {
    public let before_seq: Int?
    public let limit: Int
}

public struct HistoryPageData: Codable, Equatable {
    public let messages: [ChatMessageData]
    public let has_more: Bool
}

/// Both directions: "read up to `seq`" for the envelope's agent.
public struct ChatReadData: Codable, Equatable {
    public let seq: Int
}

// MARK: - Streaming (docs/streaming.md); neither is stored or replayed by the host
/// A reply being written: the full text so far. Empty text = drop the live bubble.
public struct ChatDraftData: Codable, Equatable {
    public let draft_id: String
    public let text: String
    /// In a group chat: which agent is writing it.
    public let speaker: String?
}

/// Whether an agent is working, and on what ("Searching the web…") when Hermes knows.
public struct ChatTypingData: Codable, Equatable {
    public let active: Bool
    public let status: String?
    /// In a group chat: which agent is working.
    public let speaker: String?
}

// MARK: - Group chats (docs/group-chats.md)
/// A group chat: a name and member agents. Its chat is `group:<group_id>`.
public struct GroupData: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let group_id: String
    public let name: String
    public let members: [String]
    public let created_at: String?

    public init(group_id: String, name: String, members: [String], created_at: String? = nil) {
        self.group_id = group_id
        self.name = name
        self.members = members
        self.created_at = created_at
    }

    public var id: String { group_id }
    /// The group's chat: used where an agent's id would be.
    public var key: String { GroupData.keyPrefix + group_id }
    public static let keyPrefix = "group:"
    public static func isKey(_ id: String) -> Bool { id.hasPrefix(keyPrefix) }
}

struct GroupsListData: Codable { let groups: [GroupData] }
struct GroupResult: Codable { let group: GroupData }
struct GroupIdResult: Codable { let group_id: String }
struct GroupCreateRequest: Codable { let name: String; let members: [String] }
struct GroupUpdateRequest: Codable { let group_id: String; let name: String?; let members: [String]? }
struct GroupDeleteRequest: Codable { let group_id: String }
struct GroupStartRequest: Codable { let from: String; let members: [String] }
struct GroupIdRequest: Codable { let group_id: String }

/// A group's members' sides as Hermes sees them: model, its title, context, tokens and cost.
public struct GroupDetails: Codable, Equatable, Sendable {
    public struct Member: Codable, Equatable, Sendable, Identifiable {
        public let profile_id: String
        public let model: String?
        public let title: String?
        public let usage: ChatSettingsData.Usage?
        public var id: String { profile_id }
    }
    public struct Totals: Codable, Equatable, Sendable {
        public let cost_usd: Double?
        public let input_tokens: Int?
        public let output_tokens: Int?
    }
    public let members: [Member]
    public let totals: Totals
}
struct GroupStartResult: Codable { let group: GroupData; let created: Bool }

// MARK: - Unpairing ("Forget Host")
/// Sent on a fresh socket without `hello`: carries its own credentials.
public struct DeviceUnpairData: Codable, Equatable {
    public let device_id: String
    public let device_token: String

    public init(device_id: String, device_token: String) {
        self.device_id = device_id
        self.device_token = device_token
    }
}

public struct DeviceUnpairAckData: Codable, Equatable {
    public let status: String
    public let device_id: String
}

// MARK: - Standard Error Envelope Payload
public struct ErrorData: Codable, Equatable {
    public let code: String
    public let reason: String
    public let recoverable: Bool?

    public init(code: String, reason: String, recoverable: Bool? = nil) {
        self.code = code
        self.reason = reason
        self.recoverable = recoverable
    }
}

// MARK: - Agent lifecycle (docs/agent-lifecycle.md)
public struct ProfileCreateData: Codable, Equatable {
    public let name: String
    public let description: String?
}

public struct ProfileCreateAckData: Codable, Equatable {
    public let status: String
    public let profile: ProfileData
}

/// `confirm` must equal `profile_id`: the host refuses a delete without it.
public struct ProfileDeleteData: Codable, Equatable {
    public let profile_id: String
    public let confirm: String
}

public struct ProfileDeleteAckData: Codable, Equatable {
    public let status: String
    public let profile_id: String
    /// Where the host saved the backup, relative to the Hermes folder.
    public let backup: String
}

/// Broadcast to every phone when agents are created or deleted.
/// `instance.rename` (Client -> Host) and its result / `instance.changed` (Host -> Client)
/// (docs/multiple-instances.md).
struct InstanceRenameData: Codable { let name: String }
public struct InstanceNameData: Codable, Equatable {
    public let instance_name: String
    /// What the agents call you (docs/your-name.md); absent from older plugins.
    public let user_name: String?
}
struct UserNameSetData: Codable { let name: String }
struct UserNameData: Codable { let user_name: String }

public struct ProfilesChangedData: Codable, Equatable {
    public let profiles: [ProfileData]
    /// As in `hello.ack`: another agent is still being created or deleted (absent from older plugins).
    public var profile_op_running: Bool? = nil
}

/// Mirrors the host's rule ('Research Assistant' -> 'research-assistant'), so the phone can
/// show the id an agent will get. The host decides.
public enum ProfileNaming {
    public static func id(for name: String) -> String {
        var slug = ""
        var pendingDash = false
        for scalar in name.lowercased().unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
                if pendingDash && !slug.isEmpty { slug.append("-") }
                slug.unicodeScalars.append(scalar)
                pendingDash = false
            } else {
                pendingDash = true
            }
        }
        var trimmed = String(slug.prefix(64))
        while trimmed.hasSuffix("-") { trimmed.removeLast() }
        return trimmed
    }
}


// MARK: - Artifacts (docs/artifacts.md)

/// An artifact as a chat card or a list row.
public struct ArtifactCard: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let artifact_id: String
    public let title: String
    /// html | markdown | code | svg | text
    public let kind: String
    public let language: String?
    public let version: Int
    /// On cards: created | updated | edited
    public let action: String?
    public let updated_at: String?
    /// On cards of code, documents, text and diagrams: their first lines (the card's preview).
    public let excerpt: String?
    public var id: String { artifact_id }

    public init(artifact_id: String, title: String, kind: String, language: String? = nil, version: Int,
                action: String? = nil, updated_at: String? = nil, excerpt: String? = nil) {
        self.excerpt = excerpt
        self.artifact_id = artifact_id
        self.title = title
        self.kind = kind
        self.language = language
        self.version = version
        self.action = action
        self.updated_at = updated_at
    }
}

public struct ArtifactRef: Codable, Equatable, Sendable { public let artifact_id: String }

public struct ArtifactVersionInfo: Codable, Equatable, Identifiable, Sendable {
    public let version: Int
    /// agent | user
    public let author: String
    public let note: String?
    public let created_at: String?
    public let size: Int?
    public var id: Int { version }
}

/// An artifact opened: one version's content, and every version.
public struct ArtifactDetail: Codable, Equatable, Sendable {
    public let artifact_id: String
    public let title: String
    public let kind: String
    public let language: String?
    public let version: Int
    public let shown_version: Int
    public let content: String
    public let versions: [ArtifactVersionInfo]
    /// What the artifact's page remembers (its localStorage), kept on the Hermes instance between openings.
    public var page_state: [String: String]?

    public var card: ArtifactCard {
        ArtifactCard(artifact_id: artifact_id, title: title, kind: kind, language: language, version: version)
    }
}

struct ArtifactsListResult: Codable { let artifacts: [ArtifactCard] }
struct ArtifactGetData: Codable { let artifact_id: String; let version: Int? }
struct ArtifactSaveData: Codable { let artifact_id: String; let content: String; let base_version: Int; let note: String? }
struct ArtifactSaveResult: Codable { let artifact: ArtifactCard }
struct ArtifactPageStateData: Codable { let artifact_id: String; let state: [String: String] }
struct ArtifactPageStateResult: Codable { let artifact_id: String; let saved: Bool }
struct ArtifactChangedData: Codable { let artifact: ArtifactCard }


/// A comment on one or more lines of an artifact (docs/artifacts.md, "Comments").
public struct ReviewComment: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var line_start: Int
    public var line_end: Int
    /// The lines it's about, as they read when it was written.
    public var quote: String
    public var comment: String
    /// Only on the phone, while it's a draft (not sent).
    public var id: String

    enum CodingKeys: String, CodingKey { case line_start, line_end, quote, comment }

    public init(lineStart: Int, lineEnd: Int, quote: String, comment: String, id: String = UUID().uuidString) {
        line_start = lineStart
        line_end = lineEnd
        self.quote = quote
        self.comment = comment
        self.id = id
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        line_start = try c.decode(Int.self, forKey: .line_start)
        line_end = try c.decodeIfPresent(Int.self, forKey: .line_end) ?? line_start
        quote = try c.decodeIfPresent(String.self, forKey: .quote) ?? ""
        comment = try c.decode(String.self, forKey: .comment)
        id = UUID().uuidString
    }

    /// "Line 12" or "Lines 12–14".
    public var lines: String { line_start == line_end ? "Line \(line_start)" : "Lines \(line_start)–\(line_end)" }
}

/// Draft comments, kept on this phone until they're sent (with their own ids).
struct ReviewDraft: Codable {
    var comments: [StoredComment]
    struct StoredComment: Codable { let id: String; let start: Int; let end: Int; let quote: String; let comment: String }

    init(_ comments: [ReviewComment]) {
        self.comments = comments.map { StoredComment(id: $0.id, start: $0.line_start, end: $0.line_end, quote: $0.quote, comment: $0.comment) }
    }

    var reviewComments: [ReviewComment] {
        comments.map { ReviewComment(lineStart: $0.start, lineEnd: $0.end, quote: $0.quote, comment: $0.comment, id: $0.id) }
    }
}


// MARK: - Past chats (docs/chats.md)

/// One of an agent's conversations, as Hermes keeps them: a chat summary (protocol.md §19, §30).
/// Since §30 it can be a conversation from any app (Lekora, Desktop, Terminal, Telegram, …).
public struct ChatSessionInfo: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// Which Hermes instance and agent it belongs to (§30; absent from older plugins).
    public var instance_id: String?
    public var profile_id: String?
    public let session_id: String
    public var title: String?
    /// The last user or agent words (up to 160 characters).
    public let preview: String?
    /// Where Hermes says it happened (`sessions.source`: lekora, desktop, tui, cron, …).
    public let source: String?
    /// The same, for people: "Lekora", "Desktop", "Terminal", "Telegram", …
    public let source_label: String?
    /// A run without a person (cron, Board work, helpers, one-off runs).
    public let automated: Bool?
    public let started_at: Double?
    public let last_at: Double?
    public let messages: Int
    /// This agent's Lekora chat is on it.
    public let current: Bool
    /// A turn is running, or it's open in another app right now (when Hermes knows).
    public let active: Bool?
    /// Searching: the words that matched.
    public let match: String?
    /// What it cost in USD, as Hermes counts it (absent when Hermes has no figure, or from older plugins).
    public let cost: Double?
    /// The key of the live chat on this conversation (protocol.md §37).
    public var chat_id: String? = nil
    public var id: String { (instance_id ?? "") + "/" + (profile_id ?? "") + "/" + session_id }

    public init(instance_id: String? = nil, profile_id: String? = nil, session_id: String, title: String? = nil,
                preview: String? = nil, source: String? = nil, source_label: String? = nil, automated: Bool? = nil,
                started_at: Double? = nil, last_at: Double? = nil, messages: Int = 0, current: Bool = false,
                active: Bool? = nil, match: String? = nil, cost: Double? = nil) {
        self.instance_id = instance_id
        self.profile_id = profile_id
        self.session_id = session_id
        self.title = title
        self.preview = preview
        self.source = source
        self.source_label = source_label
        self.automated = automated
        self.started_at = started_at
        self.last_at = last_at
        self.messages = messages
        self.current = current
        self.active = active
        self.match = match
        self.cost = cost
    }

    public var name: String { title ?? preview ?? "Untitled chat" }
    /// Its name in search results: a chat without a title isn't named by its last words there, since the
    /// matching words shown underneath are often the same ones.
    public var nameInResults: String { match == nil ? name : title ?? "Untitled chat" }
    /// The cost as shown: "$0.42" (under a cent: "<$0.01"); nil without a figure.
    public var costLabel: String? {
        guard let cost else { return nil }
        if cost > 0 && cost < 0.01 { return "<$0.01" }
        return String(format: "$%.2f", cost)
    }
    public var lastDate: Date? { (last_at ?? started_at).map { Date(timeIntervalSince1970: $0) } }
    /// Started in another app (Desktop, Terminal, Telegram, …), not in Lekora.
    public var isFromOtherApp: Bool { source.map { $0 != "lekora" } ?? false }
    /// The tag shown with it: "Desktop", "Lekora", … (nil from older plugins).
    public var sourceTag: String? {
        if let source_label, !source_label.isEmpty { return source_label }
        return source.map { $0.prefix(1).uppercased() + $0.dropFirst() }
    }
}

public struct ChatSessionsData: Codable, Equatable, Sendable {
    public let current: String?
    public let chats: [ChatSessionInfo]
    /// Older ones are left: page back with `before` (§30; absent from older plugins).
    public let more: Bool?

    public init(current: String?, chats: [ChatSessionInfo], more: Bool? = nil) {
        self.current = current
        self.chats = chats
        self.more = more
    }
}

struct ChatSessionRef: Codable { let session_id: String }
/// `chat.rename` (§30, 2026-12-24); also `chat.rename.result` and `chat.renamed`: the name as Hermes stored it.
struct ChatRename: Codable { let session_id: String; let title: String }
/// `chats.list` (§19, §30): nil fields are left out, so older plugins see what they know.
struct ChatsQuery: Codable {
    var query: String?
    var include_automated: Bool? = nil
    var before: Double? = nil
    var limit: Int? = nil
    /// "recent" (default), "messages" or "cost" (§30, 2026-12-23); the last two page with `offset`.
    var sort: String? = nil
    var offset: Int? = nil
}

/// All Chats' order (owner, 2026-12-23): newest, most messages, highest cost.
public enum ChatSort: String, CaseIterable, Identifiable, Sendable {
    case recent, messages, cost
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .recent: return "Newest"
        case .messages: return "Most Messages"
        case .cost: return "Highest Cost"
        }
    }
    public var systemImage: String {
        switch self {
        case .recent: return "clock"
        case .messages: return "bubble.left.and.bubble.right"
        case .cost: return "dollarsign.circle"
        }
    }
}
struct ChatHistoryResult: Codable { let session_id: String; let messages: [ChatMessageData] }

// MARK: - Chats everywhere (docs/continuity.md, protocol.md §30)

/// One agent on Home: its latest chat from any app, and the next few.
public struct AgentChatsOverview: Codable, Equatable, Sendable {
    public let profile_id: String
    public let latest: ChatSessionInfo?
    public let recent: [ChatSessionInfo]

    public init(profile_id: String, latest: ChatSessionInfo?, recent: [ChatSessionInfo]) {
        self.profile_id = profile_id
        self.latest = latest
        self.recent = recent
    }
}

struct ChatsOverviewQuery: Codable { var include_automated: Bool? = nil }
struct ChatsOverviewData: Codable { let agents: [AgentChatsOverview] }
struct ChatsSearchQuery: Codable {
    let query: String
    var include_automated: Bool? = nil
    var limit: Int? = nil
}
struct ChatsSearchData: Codable { let results: [ChatSessionInfo] }
public struct ContinuityAllowResult: Codable, Equatable, Sendable {
    public let allowed: Bool
    /// What was written, and the backup's path, in plain words.
    public let changed: String?
}

// MARK: - Projects (docs/projects.md, protocol.md §33)

/// A chat that's in a project: what the phone marks chat rows by.
public struct ProjectChatRef: Codable, Equatable, Hashable, Sendable {
    public let profile_id: String
    public let session_id: String
}

/// A project as lists show it.
public struct ProjectSummary: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var instance_id: String?
    /// The agent it was started from.
    public var profile_id: String?
    public let project_id: String
    public var name: String
    /// One emoji ("📁" if none).
    public var icon: String
    public var goal: String
    public var created_at: Double?
    public var updated_at: Double?
    public var agents: [String]
    public var chats: [ProjectChatRef]
    public var tasks_done: Int
    public var tasks_total: Int
    /// Waiting cards and blocked tasks.
    public var needs_you: Int
    /// Busy chats and running tasks.
    public var working: Int
    public var id: String { project_id }

    public func contains(profileId: String, sessionId: String) -> Bool {
        chats.contains { $0.profile_id == profileId && $0.session_id == sessionId }
    }

    /// The one line on its card: what needs you, else what's being worked on, else how far it is.
    public var statusLine: String {
        if needs_you > 0 { return "\(needs_you) need\(needs_you == 1 ? "s" : "") you" }
        if working > 0 { return "\(working) working" }
        if tasks_total > 0 { return "\(tasks_done) of \(tasks_total) done" }
        return "No tasks yet"
    }

    /// How much of the bar is filled.
    public var progress: Double { tasks_total > 0 ? min(1, max(0, Double(tasks_done) / Double(tasks_total))) : 0 }
}

/// A Board task in a project: added by you, or a hand-off made in one of its chats.
public struct ProjectTask: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let board: String
    public let task_id: String
    public let title: String
    public let profile_id: String?
    /// waiting | working | blocked | done
    public let status: String
    public let detail: String?
    /// board | handoff
    public let added: String
    public var id: String { board + "/" + task_id }
    /// A hand-off is part of its chat: it can't be taken out.
    public var removable: Bool { added == "board" }
}

/// A file sent in one of the project's chats.
public struct ProjectFile: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let file_id: String
    public let name: String
    public let mime: String
    public let size: Int
    public let kind: String?
    public let profile_id: String?
    public let session_id: String?
    public let at: Double?
    /// True: the user added it to the project; else it was sent in one of its chats.
    public var added: Bool?
    /// True: the user sent it in a chat (`profile_id` is that chat's agent, not who it's from).
    public var by_user: Bool?
    public var id: String { file_id }
    public var isAdded: Bool { added == true }
    /// A text or Markdown file the user added, small enough to edit on the phone.
    public var isEditableText: Bool {
        guard isAdded, size <= 512 * 1024 else { return false }
        return mime.lowercased().hasPrefix("text/")
            || ["md", "markdown", "txt"].contains((name as NSString).pathExtension.lowercased())
    }

    /// As the chat's files are (for the viewer and the phone's copy).
    public var file: ChatFile {
        let fromMime = ["image", "video", "audio"].first { mime.hasPrefix($0 + "/") } ?? "document"
        return ChatFile(file_id: file_id, name: name, mime: mime, size: size, kind: kind ?? fromMime)
    }
}

/// Something in a project that waits for you: a card in one of its chats, or a blocked task.
public struct ProjectNeed: Codable, Equatable, Hashable, Sendable {
    /// card | task
    public let kind: String
    public let profile_id: String?
    public let session_id: String?
    public let board: String?
    public let task_id: String?
    public let title: String
    public let detail: String?
}

/// `projects.get.result`: everything on a project's page.
public struct ProjectDetail: Codable, Equatable, Sendable {
    public var project: ProjectSummary
    public var chats: [ChatSessionInfo]
    public var tasks: [ProjectTask]
    public var files: [ProjectFile]
    public var needs: [ProjectNeed]
    /// True: this plugin lets the user add files (an older one leaves it out).
    public var can_add_files: Bool?
    /// The artifacts whose cards are in the project's chats, the one changed last first (an older plugin leaves it out).
    public var documents: [ProjectDocument]?
}

/// An artifact from one of the project's chats. `profile_id` is the agent that made it: it's opened under that one.
public struct ProjectDocument: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let artifact_id: String
    public let title: String
    /// As `ArtifactCard.kind`.
    public let kind: String
    public var language: String?
    public let version: Int
    public var updated_at: String?
    public var excerpt: String?
    public let profile_id: String
    public var session_id: String?
    public var id: String { artifact_id }

    public var card: ArtifactCard {
        ArtifactCard(artifact_id: artifact_id, title: title, kind: kind, language: language, version: version,
                     updated_at: updated_at, excerpt: excerpt)
    }
}

struct ProjectsListResult: Codable { let projects: [ProjectSummary] }
struct ProjectResult: Codable { let project: ProjectSummary }
struct ProjectRef: Codable { let project_id: String }
/// `projects.files.add`; `replaces`: an added file swapped out for this one. Nil is left out.
struct ProjectFileAddData: Codable {
    let project_id: String
    let file_id: String
    var replaces: String? = nil
}
struct ProjectFileAddResult: Codable { let project_id: String; let file: ProjectFile }
/// `projects.files.remove` and its result.
struct ProjectFileRef: Codable { let project_id: String; let file_id: String }
/// Nil fields are left out.
struct ProjectCreateData: Codable {
    let name: String
    var icon: String? = nil
    var goal: String? = nil
    var chat: ProjectChatRef? = nil
}
struct ProjectUpdateData: Codable {
    let project_id: String
    var name: String? = nil
    var icon: String? = nil
    var goal: String? = nil
}
/// `projects.assign` and its result. `project_id` nil takes the chat out, and is said as `null`.
struct ProjectAssignData: Codable, Equatable {
    let profile_id: String
    let session_id: String
    let project_id: String?

    enum CodingKeys: String, CodingKey { case profile_id, session_id, project_id }

    func encode(to encoder: Encoder) throws {
        var into = encoder.container(keyedBy: CodingKeys.self)
        try into.encode(profile_id, forKey: .profile_id)
        try into.encode(session_id, forKey: .session_id)
        try into.encode(project_id, forKey: .project_id)
    }
}
struct ProjectTaskData: Codable {
    let project_id: String
    let board: String
    let task_id: String
    let on: Bool
}

// MARK: - Board (docs/kanban.md, protocol.md §20)

/// A task on Hermes' board, as a card (with more filled in when opened).
public struct KanbanCard: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var title: String
    public var status: String
    public var assignee: String?
    public var priority: Int
    public let created_at: Double?
    public var started_at: Double?
    public var completed_at: Double?
    /// While running: when this run started.
    public var running_since: Double?
    public var summary: String?
    /// Unfinished tasks it waits on.
    public var waits_on: Int
    public var comments: Int
    public var due_at: Double?
    /// Blocked: what it needs from a person, in the words of whoever blocked it.
    public var needs: String?
    /// needs_input | capability | dependency | transient (why it's blocked), when known.
    public var block_kind: String?
    public var attachments: Int?
    /// Of the tasks it's made of (waits on): how many are done.
    public var steps: KanbanSteps?
    /// Its own model, when it doesn't use the agent's.
    public var model: String?
    /// Searching: the words around what matched, when it isn't in the title.
    public var match: String?
    // Opened only:
    public var body: String?
    public var result: String?
    public var failures: Int?
    public var last_error: String?
    public var provider: String?
    public var effort: String?
    public var skills: [String]?
    public var goal: Bool?
    public var max_minutes: Int?
    public var created_by: String?

    public init(id: String, title: String, status: String, assignee: String? = nil, priority: Int = 0,
                created_at: Double? = nil, started_at: Double? = nil, completed_at: Double? = nil,
                running_since: Double? = nil, summary: String? = nil, waits_on: Int = 0, comments: Int = 0,
                due_at: Double? = nil, needs: String? = nil, attachments: Int? = nil, steps: KanbanSteps? = nil) {
        self.due_at = due_at
        self.needs = needs
        self.attachments = attachments
        self.steps = steps
        self.id = id
        self.title = title
        self.status = status
        self.assignee = assignee
        self.priority = priority
        self.created_at = created_at
        self.started_at = started_at
        self.completed_at = completed_at
        self.running_since = running_since
        self.summary = summary
        self.waits_on = waits_on
        self.comments = comments
    }
}

public struct KanbanSteps: Codable, Equatable, Sendable {
    public let done: Int
    public let total: Int
}

public struct KanbanBoardInfo: Codable, Equatable, Identifiable, Sendable {
    public let slug: String
    public let name: String
    public let icon: String?
    public let current: Bool
    public var color: String?
    public var description: String?
    /// Tasks not finished yet.
    public var open: Int?
    public var id: String { slug }
}

public struct KanbanColumn: Codable, Equatable, Sendable {
    public let key: String
    public let label: String
}

public struct KanbanBoardResult: Codable, Equatable, Sendable {
    public let board: String
    public let boards: [KanbanBoardInfo]
    public let columns: [KanbanColumn]
    /// Where a task may be moved from each status (Hermes' rules).
    public let moves: [String: [String]]
    /// Every task by status (`tasks` holds only the newest finished ones). nil: an older plugin.
    public var counts: [String: Int]?
    public var tasks: [KanbanCard]
}

public struct KanbanSearchResult: Codable, Equatable, Sendable {
    public let board: String
    public let tasks: [KanbanCard]
    public let more: Bool
}

/// A file on a task, kept by Hermes with it.
public struct KanbanFile: Codable, Equatable, Identifiable, Sendable {
    public let id: Int
    public let name: String
    public let size: Int
    public let mime: String
    public let by: String?
    public let created_at: Double?
}

/// Hermes' own diagnosis of a task in trouble.
public struct KanbanWarning: Codable, Equatable, Sendable {
    public let title: String
    public let detail: String?
    /// warning | error | critical
    public let severity: String
}

public struct KanbanLogResult: Codable, Equatable, Sendable {
    public let text: String
    public let truncated: Bool
}

public struct KanbanModelProvider: Codable, Equatable, Identifiable, Sendable {
    public let slug: String
    public let name: String
    public let models: [String]
    public var id: String { slug }
}

/// What Hermes' helper did (or guessed) for a task.
public struct KanbanAssistResult: Codable, Equatable, Sendable {
    public let ok: Bool
    public let reason: String?
    public let made: Int?
    public let tokens: Int?
    public let size: String?
    public let why: String?
}

public struct KanbanBulkResult: Codable, Equatable, Sendable {
    public struct One: Codable, Equatable, Sendable {
        public let task_id: String
        public let ok: Bool
        public let reason: String?
    }
    public let results: [One]
}

public struct KanbanBoardsResult: Codable, Equatable, Sendable {
    public let board: String
    public let boards: [KanbanBoardInfo]
}

public struct KanbanComment: Codable, Equatable, Identifiable, Sendable {
    public let id: Int
    public let author: String
    public let body: String
    public let created_at: Double
}

public struct KanbanRun: Codable, Equatable, Identifiable, Sendable {
    public let id: Int
    public let profile: String?
    public let status: String
    public let outcome: String?
    public let started_at: Double?
    public let ended_at: Double?
    public let summary: String?
    public let error: String?
}

public struct KanbanLinked: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let status: String
}

public struct KanbanEvent: Codable, Equatable, Identifiable, Sendable {
    public let id: Int
    public let kind: String
    public let created_at: Double
    public let summary: String
}

public struct KanbanTaskResult: Codable, Equatable, Sendable {
    public let board: String
    public let task: KanbanCard
    public let comments: [KanbanComment]
    public let runs: [KanbanRun]
    public let parents: [KanbanLinked]
    public let children: [KanbanLinked]
    public let events: [KanbanEvent]
    public var attachments: [KanbanFile]?
    public var warnings: [KanbanWarning]?
    public var has_log: Bool?
}

public struct KanbanChangeResult: Codable, Equatable, Sendable {
    public let board: String
    public let task: KanbanCard
}

public struct KanbanChangedData: Codable, Equatable, Sendable {
    public let board: String
    public let task_ids: [String]
}

struct KanbanBoardRequest: Codable { let board: String?; let archived: Bool }
struct KanbanTaskRequest: Codable { let board: String?; let task_id: String }
struct KanbanCreateData: Codable {
    let board: String?; let title: String; let body: String?; let assignee: String?
    let priority: Int; let parents: [String]; let triage: Bool
    var due_at: Double?; var model: String?; var provider: String?; var effort: String?
    var goal: Bool?; var max_minutes: Int?; var skills: [String]?
    /// The same on every try of one form: the plugin adds it once (docs/protocol.md, "Trying again").
    var request_id: String?
}

/// What to change about a task: only what's set is sent; `.some(nil)` clears it.
public struct KanbanEdit: Equatable {
    public var title: String?
    public var body: String?
    public var priority: Int?
    public var due: Double??
    public var model: String??
    public var provider: String?
    public var effort: String??

    public init(title: String? = nil, body: String? = nil, priority: Int? = nil, due: Double?? = nil,
                model: String?? = nil, provider: String? = nil, effort: String?? = nil) {
        self.title = title
        self.body = body
        self.priority = priority
        self.due = due
        self.model = model
        self.provider = provider
        self.effort = effort
    }
}

/// Sent only, never read back (the envelope wants both).
protocol KanbanSendOnly: Codable {}
extension KanbanSendOnly {
    init(from decoder: Decoder) throws {
        throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Only sent"))
    }
}

struct KanbanEditData: KanbanSendOnly {
    let board: String?; let task_id: String; let edit: KanbanEdit
    enum CodingKeys: String, CodingKey { case board, task_id, title, body, priority, due_at, model, provider, effort }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(board, forKey: .board)
        try c.encode(task_id, forKey: .task_id)
        try c.encodeIfPresent(edit.title, forKey: .title)
        try c.encodeIfPresent(edit.body, forKey: .body)
        try c.encodeIfPresent(edit.priority, forKey: .priority)
        if let due = edit.due { try c.encode(due, forKey: .due_at) }
        if let model = edit.model {
            try c.encode(model, forKey: .model)
            try c.encodeIfPresent(edit.provider, forKey: .provider)
        }
        if let effort = edit.effort { try c.encode(effort, forKey: .effort) }
    }
}

struct KanbanSearchData: KanbanSendOnly {
    let board: String?; let query: String; let status: String?; let assignee: String??; let offset: Int; let limit: Int
    enum CodingKeys: String, CodingKey { case board, query, status, assignee, offset, limit }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(board, forKey: .board)
        try c.encode(query, forKey: .query)
        try c.encodeIfPresent(status, forKey: .status)
        if let assignee { try c.encode(assignee, forKey: .assignee) }  // null: nobody's
        try c.encode(offset, forKey: .offset)
        try c.encode(limit, forKey: .limit)
    }
}
struct KanbanAnswerData: Codable { let board: String?; let task_id: String; let text: String; var request_id: String? }
struct KanbanAttachData: Codable { let board: String?; let task_id: String; let file_id: String; var request_id: String? }
struct KanbanFileData: Codable { let board: String?; let task_id: String; let attachment_id: Int; var offset: Int? }
struct KanbanFilePiece: Codable { let data: String; let size: Int; let done: Bool }
struct KanbanAssistData: Codable { let board: String?; let task_id: String; let action: String }
struct KanbanModelsResult: Codable { let providers: [KanbanModelProvider] }
struct KanbanDeleted: Codable { let task_id: String }
struct KanbanBulkFields: KanbanSendOnly {
    var status: String?; var priority: Int?; var assignee: String??; var stop: Bool?
    enum CodingKeys: String, CodingKey { case status, priority, assignee, stop }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encodeIfPresent(priority, forKey: .priority)
        if let assignee { try c.encode(assignee, forKey: .assignee) }
        try c.encodeIfPresent(stop, forKey: .stop)
    }
}
struct KanbanBulkData: KanbanSendOnly { let board: String?; let task_ids: [String]; let change: String; let fields: KanbanBulkFields }
struct KanbanBoardEditData: Codable {
    var board: String?; var name: String?; var description: String?; var icon: String?; var color: String?
}
struct KanbanMoveData: Codable { let board: String?; let task_id: String; let status: String; let note: String? }
struct KanbanAssignData: Codable {
    let board: String?; let task_id: String; let assignee: String?
    /// Running now: stop it first.
    var stop: Bool?
    // `assignee: null` means nobody: sent even when empty.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(board, forKey: .board)
        try c.encode(task_id, forKey: .task_id)
        try c.encode(assignee, forKey: .assignee)
        try c.encodeIfPresent(stop, forKey: .stop)
    }
}
struct KanbanCommentData: Codable { let board: String?; let task_id: String; let body: String; var request_id: String? }
struct KanbanLinkData: Codable { let board: String?; let task_id: String; let parent_id: String; let remove: Bool }

// MARK: - Schedules (docs/scheduler.md, protocol.md §21)

/// When a Hermes cron job runs, as Hermes keeps it.
public struct ScheduleWhen: Codable, Equatable, Sendable {
    /// cron, interval or once.
    public let kind: String?
    public let display: String
    public let expr: String?
    public let minutes: Int?
    public let run_at: String?

    public init(kind: String?, display: String, expr: String? = nil, minutes: Int? = nil, run_at: String? = nil) {
        self.kind = kind
        self.display = display
        self.expr = expr
        self.minutes = minutes
        self.run_at = run_at
    }
}

public struct ScheduleRepeat: Codable, Equatable, Sendable {
    public let times: Int?
    public let completed: Int
}

/// One agent's scheduled job (a Hermes cron job).
public struct ScheduleJob: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let profile_id: String
    public let name: String?
    public let prompt: String
    public let schedule: ScheduleWhen
    public let state: String
    public let enabled: Bool
    public let next_run_at: String?
    public let last_run_at: String?
    public let last_status: String?
    public let last_error: String?
    public let deliver: String
    public let `repeat`: ScheduleRepeat
    public let model: String?
    public let skills: [String]
    /// Runs a script rather than (or before) the agent: shown, not editable here.
    public let script: Bool
    /// Who runs its model, when that was chosen too (nil from an older plugin).
    public var provider: String?

    public var isPaused: Bool { state == "paused" || !enabled }
    public var title: String {
        if let name, !name.isEmpty { return name }
        let first = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? prompt
        return first.isEmpty ? "Untitled schedule" : String(first.prefix(80))
    }
}

public struct SchedulesListResult: Codable, Equatable, Sendable { public let jobs: [ScheduleJob] }
public struct ScheduleJobResult: Codable, Equatable, Sendable { public let job: ScheduleJob }

public struct SchedulePreview: Codable, Equatable, Sendable {
    public let kind: String?
    public let display: String
    public let expr: String?
    public let minutes: Int?
    public let run_at: String?
    public let next: [String]

    public var when: ScheduleWhen { ScheduleWhen(kind: kind, display: display, expr: expr, minutes: minutes, run_at: run_at) }
}

public struct ScheduleRun: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let started_at: Double?
    public let ended_at: Double?
    /// ok, failed or running.
    public let status: String
    public let title: String?
}

public struct ScheduleRunsResult: Codable, Equatable, Sendable { public let runs: [ScheduleRun] }
public struct ScheduleOutputResult: Codable, Equatable, Sendable { public let text: String }
struct ScheduleDeleteResult: Codable { let job_id: String }

struct SchedulePreviewData: Codable { let schedule: String }
struct ScheduleDraftData: Codable { let description: String }

/// A cron job drafted from the user's words by Hermes' model; nothing is created until they confirm.
public struct ScheduleDraft: Codable, Equatable, Sendable {
    public let name: String?
    public let prompt: String
    public let schedule: String
    public let preview: SchedulePreview
}
struct ScheduleJobRef: Codable { let job_id: String }
struct ScheduleOutputData: Codable { let job_id: String; let run_id: String }
public struct ScheduleCreateData: Codable, Equatable {
    public var name: String?
    public var prompt: String
    public var schedule: String
    public var deliver: String?
    public var `repeat`: Int?
    public var model: String?
    public var skills: [String]?
    public var provider: String?
    /// The same on every try of one form: the plugin adds it once (docs/protocol.md, "Trying again").
    public var request_id: String?
}

/// What to change; a field left nil is kept. `repeat`/`model` can be cleared on purpose.
public struct ScheduleChanges: Codable, Equatable {
    public var name: String?
    public var prompt: String?
    public var schedule: String?
    public var deliver: String?
    public var skills: [String]?
    /// Set: change it (nil inside = forever / the agent's own model).
    public var repeatTimes: Int??
    public var model: String??
    /// With `model`: who runs it ("" when only its ID is known). Sent beside the changes: an older plugin
    /// refuses a change it doesn't know.
    public var provider: String?

    public init(name: String? = nil, prompt: String? = nil, schedule: String? = nil, deliver: String? = nil,
                skills: [String]? = nil, repeatTimes: Int?? = nil, model: String?? = nil) {
        self.name = name
        self.prompt = prompt
        self.schedule = schedule
        self.deliver = deliver
        self.skills = skills
        self.repeatTimes = repeatTimes
        self.model = model
    }

    enum CodingKeys: String, CodingKey { case name, prompt, schedule, deliver, skills, repeatTimes = "repeat", model }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(prompt, forKey: .prompt)
        try c.encodeIfPresent(schedule, forKey: .schedule)
        try c.encodeIfPresent(deliver, forKey: .deliver)
        try c.encodeIfPresent(skills, forKey: .skills)
        if let repeatTimes { try c.encode(repeatTimes, forKey: .repeatTimes) }
        if let model { try c.encode(model, forKey: .model) }
    }

    public var isEmpty: Bool {
        name == nil && prompt == nil && schedule == nil && deliver == nil && skills == nil && repeatTimes == nil && model == nil
    }
}

struct ScheduleUpdateData: Codable { let job_id: String; let changes: ScheduleChanges; var provider: String? }

/// `hermes.restart` (docs/restart.md): `boot` is the run of Hermes to restart, so asking twice restarts it once.
/// `now`: don't wait for what's running (left out: wait).
struct HermesRestartData: Codable {
    var boot: String
    var now: Bool? = nil
}

/// The answer to `hermes.restart` and `hermes.restart.status`. `busy`: agents and jobs working now;
/// `background`: tasks running in the background.
struct HermesRestartReply: Codable {
    var restarting: Bool
    var busy: Int
    var background: Int? = nil
}

// MARK: - Several chats per agent (docs/multiple-chats.md, protocol.md §37)

/// One string names a chat, everywhere in the app: the agent's profile id for its main chat,
/// "<agent>.c-<32 hex>" for any other, "group:<id>" for a group. Split only where a message is built or read.
public struct ChatKey: Hashable, Sendable {
    public let raw: String

    public init(_ raw: String) { self.raw = raw }

    /// From an envelope's `profile_id` and `chat_id`.
    public init(profileId: String, chatId: String?) {
        if let chatId, !chatId.isEmpty { raw = chatId } else { raw = profileId }
    }

    /// A chat that doesn't exist yet; its first message makes it.
    public static func new(for agent: String) -> ChatKey {
        ChatKey(agent + mark + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
    }

    private static let mark = ".c-"

    /// The agent; for a group, the group's key.
    public var agent: String {
        guard let found = raw.range(of: Self.mark, options: .backwards) else { return raw }
        let agent = raw[..<found.lowerBound], uid = raw[found.upperBound...]
        guard !agent.isEmpty, !agent.contains("."), !agent.contains(":"), (8...32).contains(uid.utf8.count),
              uid.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return raw }
        return String(agent)
    }

    /// A chat beside the agent's main one.
    public var isExtra: Bool { agent != raw }
    /// The envelope's `profile_id`.
    public var profileId: String { agent }
    /// The envelope's `chat_id`; nil for a main chat or a group.
    public var chatId: String? { isExtra ? raw : nil }

    public static func agent(of key: String) -> String { ChatKey(key).agent }
}

/// A chat the instance keeps live (`hello.ack.chats`, `chat.updated`).
public struct LiveChat: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let profile_id: String
    /// Nil: the main chat.
    public var chat_id: String? = nil
    public var session_id: String? = nil
    public var title: String? = nil
    public var preview: String? = nil
    /// Unix seconds.
    public var last_at: Double? = nil
    /// Its read marker.
    public var read: Int? = nil
    public var working: Bool? = nil
    public var needs_you: Bool? = nil
    public var project_id: String? = nil
    /// In `chat.updated`: it's gone.
    public var removed: Bool? = nil

    public var key: String { ChatKey(profileId: profile_id, chatId: chat_id).raw }
    public var id: String { key }
    public var lastDate: Date? { last_at.map { Date(timeIntervalSince1970: $0) } }

    public init(profile_id: String, chat_id: String? = nil, session_id: String? = nil, title: String? = nil,
                preview: String? = nil, last_at: Double? = nil, read: Int? = nil, working: Bool? = nil,
                needs_you: Bool? = nil, project_id: String? = nil, removed: Bool? = nil) {
        self.profile_id = profile_id
        self.chat_id = chat_id
        self.session_id = session_id
        self.title = title
        self.preview = preview
        self.last_at = last_at
        self.read = read
        self.working = working
        self.needs_you = needs_you
        self.project_id = project_id
        self.removed = removed
    }
}

/// `chat.open`.
struct ChatOpenData: Codable { let session_id: String }

/// `chat.open.result`.
public struct ChatOpenResult: Codable, Equatable, Sendable {
    /// Nil: the main chat.
    public var chat_id: String? = nil
    public let session_id: String
    public let created: Bool
}
