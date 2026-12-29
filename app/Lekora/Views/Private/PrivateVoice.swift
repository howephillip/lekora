import SwiftUI
import AVFoundation
import Combine
#if canImport(UIKit)
import UIKit
#endif

// Voice in a private chat (docs/private-voice.md): a voice memo, replies read aloud, or a hands-free call, looking
// and working like an ordinary chat's. The iPhone turns speech into text and text into speech by itself. A memo's
// recording is held in memory, never written to a file here: `PrivateClient` keeps it with the chat, encrypted,
// on the Hermes computer. What leaves this file is text, through `send` and `onText`, and the memo, to be sent as
// its words (and that recording). It never touches the gateway, and it logs nothing you say.

// MARK: - The rules

/// What voice is doing and what comes next. No audio and no clocks of its own, so it can be tested.
struct PrivateVoiceMachine: Equatable {
    enum Kind: Equatable {
        /// A voice memo: recorded, then played back, added to or sent.
        case memo
        /// Hands-free: you talk, it's sent, the reply is read, and it listens again.
        case conversation
        /// One reply read aloud.
        case reading
    }

    enum Phase: Equatable {
        case off
        /// Asking for the microphone, setting up recognition.
        case starting
        case recording
        /// The recording is over and its last words are being worked out.
        case finishing
        case listening
        case hearing
        case deciding
        case sending
        case waiting
        case speaking
    }

    /// What to tell the user once something ended or went wrong.
    enum Notice: Equatable {
        case noMicrophone, noRecognition, notReady, microphoneFailed, busy, noVoice
        case notSent, noReply, nothingHeard, quiet, interrupted

        var words: String {
            switch self {
            case .noMicrophone: return "Lekora needs the microphone. You can allow it in Settings › Lekora."
            case .noRecognition: return "Talking isn’t available on this iPhone for your language. You can type instead."
            case .notReady: return "Voice took too long to get ready. Try again."
            case .microphoneFailed: return "The microphone couldn’t start."
            case .busy: return "End your call first."
            case .noVoice: return "This iPhone has no voice for your language."
            case .notSent: return "That didn’t send. Your words are in the message box."
            case .noReply: return "No reply yet. It will show in the chat when it comes."
            case .nothingHeard: return "I didn’t catch anything."
            case .quiet: return "Stopped listening after a quiet spell."
            case .interrupted: return "Voice stopped."
            }
        }
    }

    struct Reply: Equatable {
        let id: String
        let text: String
    }

    enum Stop: Equatable {
        /// You ended it: what wasn't sent is thrown away.
        case user
        /// The phone or Private locked: everything is dropped, and nothing is shown.
        case locked
        /// Something else took over (a call, headphones taken out): unsent words go to the message box.
        case interrupted
    }

    enum Event: Equatable {
        case record, converse
        case read(Reply)
        /// The microphone and recognition are on.
        case ready
        case failed(Notice)
        /// What has been recognised so far, in this turn.
        case words(String)
        /// Turn detection: you started talking, stopped, or it was only a noise.
        case talking, quiet, noise
        /// You tapped Done.
        case done
        /// The final words of a turn (or of the recording).
        case heard(String)
        case sent(Bool)
        case reply(Reply)
        case replyFailed
        /// Finished reading that reply.
        case spoke(String)
        case skip
        case tick(TimeInterval)
        case stop(Stop)
    }

    enum Effect: Equatable {
        /// Microphone permission, recognition, microphone. Answered with `ready` or `failed`.
        case start
        case openTurn
        /// Answered with `heard`.
        case closeTurn
        /// Answered with `sent`.
        case send(String)
        /// Answered with `spoke`.
        case speak(Reply)
        case hush
        /// Into the message box.
        case offer(String)
        /// The recording is done, and these are its words: it waits to be sent.
        case keep(String)
        /// Microphone, recognition and audio off.
        case release
    }

    /// Nothing said while listening: the conversation ends (an unattended phone doesn't go on listening).
    static let quietLimit: TimeInterval = 90
    /// A voice memo is never longer, as in an ordinary chat.
    static let memoLimit: TimeInterval = VoiceRecorder.maxDuration
    /// Recognition that doesn't answer: the words so far are taken.
    static let decideLimit: TimeInterval = 6
    static let replyLimit: TimeInterval = 300
    /// The first time, the iPhone may have to download its speech model.
    static let startLimit: TimeInterval = 300
    /// Longer than any reply takes to read: only for a voice that never says it finished.
    static let speakingLimit: TimeInterval = 1200
    /// The turn detector ends a turn at a minute; this is for when it hears nothing more at all.
    static let hearingLimit: TimeInterval = 75

    private(set) var phase: Phase = .off
    private(set) var kind: Kind?
    private(set) var notice: Notice?
    /// Recognised and not yet sent or offered.
    private(set) var words = ""
    private(set) var speakingId: String?
    /// Counts every start and stop: an answer from before is dropped.
    private(set) var run = 0
    /// Counts every turn being worked out.
    private(set) var turn = 0
    private var queue: [Reply] = []
    /// In this phase, or since the last new word.
    private var idle: TimeInterval = 0
    private var length: TimeInterval = 0

    var isActive: Bool { phase != .off }
    /// The phases that need the microphone to be running.
    var usesMicrophone: Bool { kind != .reading && phase != .off && phase != .starting }

    mutating func handle(_ event: Event) -> [Effect] {
        switch event {
        case .record: return begin(.memo)
        case .converse: return begin(.conversation)

        case .read(let reply):
            if kind == .reading {
                if speakingId == reply.id { return end(nil) }
                speakingId = reply.id
                return [.hush, .speak(reply)]
            }
            guard phase == .off else { return [] }
            run += 1
            notice = nil
            kind = .reading
            return read(reply)

        case .ready:
            guard phase == .starting else { return [] }
            move(to: kind == .memo ? .recording : .listening)
            return []

        case .failed(let problem):
            guard isActive else {
                notice = problem
                return []
            }
            let salvaged = salvage
            return salvaged + end(problem)

        case .words(let said):
            guard [.recording, .finishing, .hearing, .deciding].contains(phase), said != words, !said.isEmpty else { return [] }
            words = said
            return []

        case .talking:
            guard phase == .listening else { return [] }
            words = ""
            move(to: .hearing)
            return [.openTurn]

        case .quiet:
            guard phase == .hearing else { return [] }
            return close(.deciding)

        case .noise:
            guard phase == .hearing else { return [] }
            words = ""
            return listen()

        case .done:
            if phase == .recording { return close(.finishing) }
            if phase == .hearing { return close(.deciding) }
            return []

        case .heard(let said):
            let text = said.trimmingCharacters(in: .whitespacesAndNewlines)
            if phase == .finishing {
                return [.keep(text)] + end(text.isEmpty ? .nothingHeard : nil)
            }
            guard phase == .deciding else { return [] }
            guard !text.isEmpty else {
                words = ""
                return listen()
            }
            words = text
            move(to: .sending)
            return [.send(text)]

        case .sent(let ok):
            guard phase == .sending else { return [] }
            guard ok else { return [.offer(words)] + end(.notSent) }
            words = ""
            if let next = dequeue() { return read(next) }
            move(to: .waiting)
            return []

        case .reply(let reply):
            guard kind == .conversation, phase != .off, phase != .starting else { return [] }
            if phase == .listening || phase == .waiting { return read(reply) }
            queue.append(reply)
            if queue.count > 5 { queue.removeFirst() }
            return []

        case .replyFailed:
            // The chat itself says what went wrong; it's your turn again.
            guard phase == .waiting else { return [] }
            return listen()

        case .spoke(let id):
            guard phase == .speaking, speakingId == id else { return [] }
            if kind == .reading { return end(nil) }
            speakingId = nil
            return listen()

        case .skip:
            guard phase == .speaking else { return [] }
            if kind == .reading { return end(nil) }
            queue = []
            speakingId = nil
            move(to: .listening)
            return [.hush]

        case .tick(let seconds):
            return passed(seconds)

        case .stop(let why):
            guard isActive else {
                if why == .locked { notice = nil }
                return []
            }
            let salvaged = why == .interrupted ? salvage : []
            return salvaged + end(why == .interrupted ? .interrupted : nil)
        }
    }

    /// What to do with words heard and not on their way yet, when voice has to stop.
    private var salvage: [Effect] {
        switch phase {
        case .recording, .finishing: return [.keep(words)]
        case .hearing, .deciding: return words.isEmpty ? [] : [.offer(words)]
        default: return []
        }
    }

    private mutating func begin(_ new: Kind) -> [Effect] {
        guard phase == .off || kind == .reading else { return [] }
        let wasReading = kind == .reading
        run += 1
        notice = nil
        words = ""
        speakingId = nil
        queue = []
        length = 0
        kind = new
        move(to: .starting)
        return wasReading ? [.hush, .start] : [.start]
    }

    private mutating func end(_ why: Notice?) -> [Effect] {
        run += 1
        phase = .off
        kind = nil
        notice = why
        words = ""
        speakingId = nil
        queue = []
        idle = 0
        length = 0
        return [.hush, .release]
    }

    private mutating func move(to new: Phase) {
        phase = new
        idle = 0
    }

    private mutating func close(_ next: Phase) -> [Effect] {
        turn += 1
        move(to: next)
        return [.closeTurn]
    }

    private mutating func read(_ reply: Reply) -> [Effect] {
        speakingId = reply.id
        move(to: .speaking)
        return [.speak(reply)]
    }

    private mutating func dequeue() -> Reply? {
        queue.isEmpty ? nil : queue.removeFirst()
    }

    /// Your turn again, unless a reply is waiting to be read.
    private mutating func listen() -> [Effect] {
        if let next = dequeue() { return read(next) }
        move(to: .listening)
        return []
    }

    private mutating func passed(_ seconds: TimeInterval) -> [Effect] {
        idle += seconds
        length += seconds
        switch phase {
        case .recording:
            if length >= Self.memoLimit { return close(.finishing) }
        case .finishing, .deciding:
            if idle >= Self.decideLimit { return handle(.heard(words)) }
        case .listening:
            if idle >= Self.quietLimit { return end(.quiet) }
        case .sending:
            if idle >= Self.replyLimit { return end(.noReply) }
        case .waiting:
            if idle >= Self.replyLimit {
                notice = .noReply
                return listen()
            }
        case .starting:
            if idle >= Self.startLimit { return end(.notReady) }
        case .hearing:
            if idle >= Self.hearingLimit { return close(.deciding) }
        case .speaking:
            if idle >= Self.speakingLimit { return end(nil) }
        case .off:
            break
        }
        return []
    }
}

// MARK: - The voice that reads

/// Only Apple's own voices read a private reply (never another company's speech add-on).
enum PrivateVoiceChoice {
    struct Voice: Equatable {
        let identifier: String
        let language: String
    }

    /// The agent's chosen voice if it's Apple's; else the iPhone's own for its language; else another Apple one
    /// in that language. nil: none, so nothing is read.
    static func apple(preferred: String?, usual: String?, language: String, from voices: [Voice]) -> String? {
        let apple = voices.filter { $0.identifier.hasPrefix("com.apple.") }
        for wanted in [preferred, usual] {
            if let wanted, apple.contains(where: { $0.identifier == wanted }) { return wanted }
        }
        let base = language.prefix { $0 != "-" }
        return (apple.first { $0.language == language }
            ?? apple.first { $0.language.prefix { $0 != "-" } == base })?.identifier
    }
}

// MARK: - The iPhone's ears and mouth

@MainActor
protocol PrivateVoiceEars: AnyObject {
    /// The microphone, asked for the first time.
    func allowed() async -> Bool
    /// On-device recognition; false when this iPhone can't do it.
    func prepare() async -> Bool
    /// Level (dB) and the time it covers, many times a second.
    func start(onLevel: @escaping (Float, TimeInterval) -> Void) throws
    var isRunning: Bool { get }
    func restart() throws
    /// Whether what the microphone picks up is recognised (not while a reply is read).
    var listens: Bool { get set }
    /// Every piece of sound, for a voice memo (which keeps it in memory). Set before `start`.
    func record(_ sink: @escaping (AVAudioPCMBuffer) -> Void)
    func beginTurn()
    var words: String { get }
    func finishTurn() async -> String
    func stop()
}

extension PrivateVoiceEars {
    func record(_ sink: @escaping (AVAudioPCMBuffer) -> Void) {}
}

@MainActor
protocol PrivateVoiceMouth: AnyObject {
    /// Reads `text`, then calls `finished` once (never after `stop`). `alone`: the microphone isn't on.
    /// False when it can't.
    func speak(id: String, text: String, settings: AgentVoiceSettings, alone: Bool,
               finished: @escaping @MainActor () -> Void) -> Bool
    func stop()
}

/// The call's microphone and recognizer (Services/HandsFree.swift). `beginTurn` is never asked of the
/// microphone, so it keeps only the last moment in memory and writes no file (a voice memo takes its sound from
/// `record`). The recognizer is
/// `SpeechAnalyzer`, which works on the iPhone; with none, voice is off (no recording is sent instead).
@MainActor
final class PrivateVoicePhoneEars: PrivateVoiceEars {
    private let microphone = HandsFreeMicrophone()
    private let transcriber = LiveTranscriber()
    private var started = false
    private var sink: ((AVAudioPCMBuffer) -> Void)?
    var listens = true

    func record(_ sink: @escaping (AVAudioPCMBuffer) -> Void) { self.sink = sink }

    func allowed() async -> Bool { await AVAudioApplication.requestRecordPermission() }
    func prepare() async -> Bool { await transcriber.prepare() }

    func start(onLevel: @escaping (Float, TimeInterval) -> Void) throws {
        microphone.onLevel = onLevel
        microphone.onBuffer = { [weak self] buffer in
            guard let self else { return }
            self.sink?(buffer)
            guard self.listens else { return }
            self.transcriber.feed(buffer)
        }
        started = true
        try microphone.start()
    }

    var isRunning: Bool { microphone.isRunning }
    func restart() throws { try microphone.restart() }
    func beginTurn() { transcriber.beginTurn() }
    var words: String { transcriber.wordsSoFar }

    func finishTurn() async -> String {
        await transcriber.endTurn().map(\.text).joined(separator: " ")
    }

    func stop() {
        transcriber.stop()
        sink = nil
        microphone.onLevel = nil
        microphone.onBuffer = nil
        guard started else { return }
        started = false
        microphone.stop()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

/// An Apple voice on this iPhone, sentence by sentence (Services/ReplySpeaker.swift).
@MainActor
final class PrivateVoicePhoneMouth: PrivateVoiceMouth {
    private let speaker = ReplySpeaker()
    private var watching: AnyCancellable?
    /// It set the audio up itself (reading with the microphone off).
    private var owns = false

    init() {
        speaker.belongsToCall = true  // private voice holds the sound; every other player is quiet
    }

    func speak(id: String, text: String, settings: AgentVoiceSettings, alone: Bool,
               finished: @escaping @MainActor () -> Void) -> Bool {
        quiet()
        let language = AVSpeechSynthesisVoice.currentLanguageCode()
        let voices = AVSpeechSynthesisVoice.speechVoices()
            .filter { !$0.voiceTraits.contains(.isNoveltyVoice) }
            .map { PrivateVoiceChoice.Voice(identifier: $0.identifier, language: $0.language) }
        guard let voice = PrivateVoiceChoice.apple(preferred: settings.voice,
                                                   usual: AVSpeechSynthesisVoice(language: language)?.identifier,
                                                   language: language, from: voices) else { return false }
        #if os(iOS)
        if alone {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try? AVAudioSession.sharedInstance().setActive(true)
            owns = true
        }
        #endif
        var chosen = settings
        chosen.voice = voice
        speaker.speak(id: id, text: text, settings: chosen)
        guard speaker.speakingId != nil else {  // nothing to say in it (only code, say)
            Task { @MainActor in finished() }
            return true
        }
        watching = speaker.$speakingId.dropFirst().first { $0 == nil }.sink { _ in
            Task { @MainActor in finished() }
        }
        return true
    }

    private func quiet() {
        watching = nil
        speaker.stop()  // also forgets what was said
    }

    func stop() {
        quiet()
        #if os(iOS)
        if owns { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        #endif
        owns = false
    }
}

// MARK: - A voice memo

/// A private voice memo: its sound and its words, in memory only. The agent is sent the words; the sound is kept
/// with the chat, encrypted, to be played back.
struct PrivateMemo: Equatable, Sendable, PrivateValue {
    /// 16-bit, one channel.
    private(set) var samples = Data()
    let rate: Double
    /// 20 a second, for the waveform.
    private(set) var levels: [Double] = []
    var words = ""
    /// Sound since the last level.
    private var sum: Float = 0
    private var counted = 0

    init(rate: Double) { self.rate = rate }

    var duration: TimeInterval { Double(samples.count / 2) / rate }
    var waveform: [Double] { VoiceWaveform.bars(levels) }
    var details: VoiceDetails { VoiceDetails(duration: duration, waveform: waveform) }

    /// The memo a microphone's sound makes: half its rate is plenty for a voice, and half the memory.
    init(for format: AVAudioFormat) { self.init(rate: format.sampleRate / Double(Self.step(format.sampleRate))) }

    /// Always under 40 kHz, so the longest memo stays within a private file's size.
    private static func step(_ rate: Double) -> Int { max(Int(rate / 20_000), 1) }

    mutating func add(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let step = Self.step(buffer.format.sampleRate)
        let window = max(Int(rate / 20), 1)
        var kept: [Int16] = []
        kept.reserveCapacity(Int(buffer.frameLength) / step + 1)
        var at = 0
        while at + step <= Int(buffer.frameLength) {
            var value: Float = 0
            for i in at..<at + step { value += channel[i * buffer.stride] }
            value = max(-1, min(1, value / Float(step)))
            kept.append(Int16(value * 32_767).littleEndian)
            sum += value * value
            counted += 1
            if counted >= window {
                levels.append(VoiceWaveform.level(fromDecibels: 20 * log10(max(sqrt(sum / Float(counted)), 0.000_001))))
                sum = 0
                counted = 0
            }
            at += step
        }
        kept.withUnsafeBytes { samples.append(contentsOf: $0) }
    }

    /// "+": `more` after what's here. A new microphone can run at another rate; then only its words are added.
    mutating func append(_ more: PrivateMemo) {
        if more.rate == rate {
            samples.append(more.samples)
            levels += more.levels
        }
        words = [words, more.words].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// As a sound file in memory, for the player.
    func wav() -> Data {
        var file = Data("RIFF".utf8)
        func put<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) }
        }
        put(UInt32(36 + samples.count))
        file.append(Data("WAVEfmt ".utf8))
        put(UInt32(16))
        put(UInt16(1))  // plain samples
        put(UInt16(1))  // one channel
        put(UInt32(rate))
        put(UInt32(rate) * 2)
        put(UInt16(2))
        put(UInt16(16))
        file.append(Data("data".utf8))
        put(UInt32(samples.count))
        file.append(samples)
        return file
    }
}

// MARK: - Putting them together

/// One private chat's voice. The chat screen sets `send` and `onText`, hands it replies as they arrive, and
/// calls `lock()` when Private locks.
@MainActor
final class PrivateVoice: ObservableObject {
    @Published private(set) var machine = PrivateVoiceMachine()
    /// A recorded memo waiting to be sent or thrown away.
    @Published private(set) var memo: PrivateMemo?
    /// In a call: the microphone is left unheard.
    @Published private(set) var muted = false
    /// The recording bar's length and levels, and how loud you are in a call: only what shows them follows them.
    let meter = RecordingMeter()
    let level = CallLevel()
    /// Plays memos, from memory.
    let player = VoicePlayer()
    /// The memo being recorded.
    private var take: PrivateMemo?
    private var capturing = false

    /// Text for the message box: words from a call that didn't send.
    var onText: (String) -> Void = { _ in }
    /// Sends the words as a private message; false if they didn't go.
    var send: (String) async -> Bool = { _ in false }
    /// The agent's voice and speed.
    var settings = AgentVoiceSettings.standard

    private let makeEars: @MainActor () -> PrivateVoiceEars
    private let mouth: PrivateVoiceMouth
    private let center: NotificationCenter
    private var ears: PrivateVoiceEars?
    private var detector = SpeechDetector()
    /// Time left in which the microphone only measures the room.
    private var settling: TimeInterval = 0
    private var restarts = 0
    private var locks = 0
    /// It holds the sound (`AudioSessionOwner`), so nothing else in Lekora plays.
    private var claimed = false
    private var claiming = false
    /// The microphone question is up: the app isn't "active" then, and that's not leaving.
    private var asking = false
    /// Lekora isn't in front: nothing starts reading by itself.
    private var away = false
    private var ticker: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    /// The newest piece of waiting work (tests wait for it).
    private(set) var work: Task<Void, Never>?

    init(ears: @escaping @MainActor () -> PrivateVoiceEars = { PrivateVoicePhoneEars() }, mouth: PrivateVoiceMouth? = nil,
         center: NotificationCenter = .default) {
        makeEars = ears
        self.mouth = mouth ?? PrivateVoicePhoneMouth()
        self.center = center
        detector.endAfter = 1.0
        detector.minimumTurn = 0.2  // a short "yes" counts: the words, not the length, tell it from a noise
        watch()
    }

    deinit {
        observers.forEach(center.removeObserver)
        ticker?.cancel()
        guard claimed else { return }  // gone without `end()`: the sound is given back
        Task { @MainActor in
            AudioSessionOwner.handsFree = false
            #if os(iOS)
            UIApplication.shared.isIdleTimerDisabled = false
            #endif
        }
    }

    // MARK: What the screen asks

    /// The mic, and "+" on a recorded memo.
    func record() {
        guard (memo?.duration ?? 0) < PrivateVoiceMachine.memoLimit - 1, free() else { return }
        player.stop()
        handle(.record)
    }

    func converse() { if free() { handle(.converse) } }

    /// Voice replies are on: a reply that just arrived is read, unless voice is busy with something else.
    func speakReply(id: String, text: String) {
        guard !away, machine.phase == .off || (machine.kind == .reading && machine.speakingId != id) else { return }
        if free() { handle(.read(.init(id: id, text: text))) }
    }

    /// Stops reading (voice replies were switched off).
    func hush() { if machine.kind == .reading { end() } }

    func toggleMute() {
        muted.toggle()
        if muted {
            if machine.phase == .hearing { handle(.noise) }
            level.quiet()
        }
        detector.reset()
        ears?.listens = !muted && machine.phase != .speaking
    }

    /// The × on a recorded memo.
    func discardMemo() {
        player.stop()
        memo = nil
        meter.show(elapsed: 0, levels: [])
    }

    /// Send: the recorded memo, handed over.
    func takeMemo() -> PrivateMemo? {
        defer { discardMemo() }
        return memo
    }

    /// Reads one reply aloud; the same one again stops it.
    func toggleRead(id: String, text: String) {
        if free() { handle(.read(.init(id: id, text: text))) }
    }

    func done() {
        detector.reset()
        if machine.phase == .recording || machine.phase == .hearing { push(words: ears?.words) }
        handle(.done)
    }

    func skip() { handle(.skip) }
    func end() { handle(.stop(.user)) }

    /// The phone or Private locked: stop at once and drop what was heard.
    func lock() {
        locks += 1
        handle(.stop(.locked))
        discardMemo()
    }

    /// The chat's screen is going: off, and nothing of the screen is kept (its closures hold what was typed and
    /// picked there, and the screen holds this).
    func leave() {
        lock()
        onText = { _ in }
        send = { _ in false }
    }

    /// A finished reply from the agent, as it arrives (not ones from history).
    func replyArrived(id: String, text: String) { handle(.reply(.init(id: id, text: text))) }
    func replyFailed() { handle(.replyFailed) }

    /// Never alongside a call, and never from the background.
    private func free() -> Bool {
        #if os(iOS)
        if UIApplication.shared.applicationState == .background { return false }
        #endif
        guard claimed || !AudioSessionOwner.handsFree else {
            handle(.failed(.busy))
            return false
        }
        return true
    }

    // MARK: Doing what the rules say

    private func handle(_ event: PrivateVoiceMachine.Event) {
        var next = machine
        let before = next.phase
        let effects = next.handle(event)
        if next != machine { machine = next }
        // The reply was read, or skipped: the room, not its last sound.
        if before == .speaking, next.phase == .listening {
            detector.reset()
            settling = 0.4
        }
        ears?.listens = !muted && next.phase != .speaking
        effects.forEach(perform)
    }

    private func perform(_ effect: PrivateVoiceMachine.Effect) {
        let run = machine.run
        switch effect {
        case .start:
            claim()
            startListening(run: run)
        case .openTurn:
            ears?.beginTurn()
        case .closeTurn:
            capturing = false  // the recording ends here, whatever the recognizer still has to do
            let turn = machine.turn
            guard let ears else { return }
            work = Task { [weak self] in
                let said = await ears.finishTurn()
                guard let self, self.machine.run == run, self.machine.turn == turn else { return }
                self.handle(.heard(said))
            }
        case .send(let text):
            let send = send, before = locks
            work = Task { [weak self] in
                let ok = await send(text)
                guard let self else { return }
                if self.machine.run == run {
                    self.handle(.sent(ok))
                } else if !ok, before == self.locks {
                    self.onText(text)  // you ended it while it was failing: the words aren't lost
                }
            }
        case .speak(let reply):
            claim()
            let began = mouth.speak(id: reply.id, text: reply.text, settings: settings,
                                    alone: machine.kind == .reading) { [weak self] in
                guard let self, self.machine.run == run else { return }
                self.handle(.spoke(reply.id))
            }
            if !began {
                work = Task { [weak self] in
                    guard let self, self.machine.run == run else { return }
                    self.handle(.failed(.noVoice))
                }
            }
        case .hush:
            mouth.stop()
        case .offer(let text):
            onText(text)
        case .keep(let text):
            keep(text)
        case .release:
            release()
        }
    }

    private func claim() {
        keepAwake(true)
        guard !claimed else { return }
        claimed = true
        claiming = true
        AudioSessionOwner.handsFree = true  // voice notes and other chats' replies stop
        claiming = false
    }

    /// A memo with no words can't be sent (Private sends text), so it isn't kept.
    private func keep(_ text: String) {
        capturing = false
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var new = take, !words.isEmpty else { return }
        take = nil
        new.words = words
        if memo == nil { memo = new } else { memo?.append(new) }
    }

    private func capture(_ buffer: AVAudioPCMBuffer) {
        guard capturing else { return }
        var now = take ?? PrivateMemo(for: buffer.format)
        take = nil  // one copy while it grows
        let before = now.levels.count
        now.add(buffer)
        take = now
        let elapsed = (memo?.duration ?? 0) + now.duration
        if now.levels.count != before {
            meter.show(elapsed: elapsed, levels: Array(((memo?.levels.suffix(60) ?? []) + now.levels.suffix(60)).suffix(60)))
        }
        if elapsed >= PrivateVoiceMachine.memoLimit { done() }
    }

    private func release() {
        capturing = false
        take = nil
        muted = false
        level.quiet()
        ticker?.cancel()
        ticker = nil
        ears?.stop()
        ears = nil
        mouth.stop()
        keepAwake(false)
        guard claimed else { return }
        claimed = false
        AudioSessionOwner.handsFree = false
    }

    /// While voice is on, the screen doesn't lock by itself (which would stop it). Every way of being on has
    /// its own limit, so it can't stay on unattended.
    private func keepAwake(_ on: Bool) {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = on
        #endif
        if on, ticker == nil {
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.tick(0.5)
                }
            }
        }
    }

    private func startListening(run: Int) {
        let ears = makeEars()
        self.ears = ears
        let memo = machine.kind == .memo
        if memo {
            ears.record { [weak self] buffer in self?.capture(buffer) }
            meter.show(elapsed: self.memo?.duration ?? 0, levels: Array(self.memo?.levels.suffix(60) ?? []))
        }
        detector.remeasure()
        settling = memo ? 0 : 0.5
        restarts = 0
        work = Task { [weak self] in
            self?.asking = true
            let allowed = await ears.allowed()
            self?.asking = false
            guard let self, self.machine.run == run else { return }
            guard allowed else { return self.handle(.failed(.noMicrophone)) }
            let can = await ears.prepare()
            // Stopped or locked meanwhile: the microphone never starts.
            guard self.machine.run == run else { return ears.stop() }
            guard can else { return self.handle(.failed(.noRecognition)) }
            self.capturing = memo
            do {
                try ears.start { [weak self] level, duration in self?.heard(level: level, duration: duration) }
            } catch {
                return self.handle(.failed(.microphoneFailed))
            }
            self.handle(.ready)
        }
    }

    private func heard(level: Float, duration: TimeInterval) {
        if settling > 0 {
            settling -= duration
            _ = detector.feed(level: level, duration: duration)
            detector.reset()
            return
        }
        switch machine.phase {
        case .listening, .hearing:
            guard !muted else { return self.level.quiet() }
            self.level.heard(VoiceWaveform.level(fromDecibels: level))
            let was = detector.talking
            switch detector.feed(level: level, duration: duration) {
            case .started: handle(.talking)
            case .ended:
                push(words: ears?.words)
                handle(.quiet)
            case nil:
                if was, !detector.talking { handle(.noise) }
            }
            if machine.phase == .hearing { push(words: ears?.words) }
        case .recording:
            push(words: ears?.words)
        default:
            self.level.quiet()
        }
    }

    private func push(words: String?) {
        guard let words, words != machine.words else { return }
        handle(.words(words))
    }

    func tick(_ seconds: TimeInterval) {
        if machine.usesMicrophone, let ears, !ears.isRunning {
            restarts += 1
            if restarts > 3 { return handle(.failed(.microphoneFailed)) }
            try? ears.restart()
            detector.remeasure()
        }
        // Words can arrive after the last of the sound.
        if [.recording, .finishing, .deciding].contains(machine.phase) { push(words: ears?.words) }
        handle(.tick(seconds))
    }

    // MARK: Stopping

    private func watch() {
        // The app's and Lekora's own come on the main thread and are handled there and then; the audio ones
        // can come from anywhere.
        func on(_ name: Notification.Name, queue: OperationQueue? = nil,
                _ work: @escaping @MainActor (PrivateVoice, Notification) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: queue) { [weak self] note in
                nonisolated(unsafe) let note = note
                MainActor.assumeIsolated { if let self { work(self, note) } }
            })
        }
        // A real call took the sound.
        on(AudioSessionOwner.callStarted) { voice, _ in
            if !voice.claiming { voice.handle(.stop(.interrupted)) }
        }
        #if os(iOS)
        on(UIApplication.didEnterBackgroundNotification) { voice, _ in voice.lock() }
        on(UIApplication.protectedDataWillBecomeUnavailableNotification) { voice, _ in voice.lock() }
        on(UIApplication.didBecomeActiveNotification) { voice, _ in voice.away = false }
        // A phone call's banner, Siri, the app switcher.
        on(UIApplication.willResignActiveNotification) { voice, _ in
            if voice.asking { return }
            voice.away = true
            voice.player.pause()
            voice.handle(.stop(.interrupted))
        }
        on(AVAudioSession.interruptionNotification, queue: .main) { voice, note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            if type == .began {
                voice.player.pause()
                voice.handle(.stop(.interrupted))
            }
        }
        // Headphones taken out, or a car connecting: a private reply doesn't come out of the speaker.
        on(AVAudioSession.routeChangeNotification, queue: .main) { voice, note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            let car = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .carAudio }
            if reason == .oldDeviceUnavailable || (reason == .newDeviceAvailable && car) {
                voice.player.pause()
                voice.handle(.stop(.interrupted))
            }
        }
        #endif
    }
}

// MARK: - Views

/// Above the message box, when voice has something to say: why it stopped, or why it can't.
struct PrivateVoiceNotice: View {
    @ObservedObject var voice: PrivateVoice

    var body: some View {
        VStack(alignment: .leading) {
            if let notice = voice.machine.notice, !voice.machine.isActive {
                Text(notice.words)
                    .font(LK.Typography.footnote)
                    .foregroundStyle(LK.Palette.quietText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, LK.Spacing.lg)
            }
        }
        .onChange(of: voice.machine.notice) { _, notice in
            if let notice { LKSpoken.now(notice.words) }
        }
    }
}

extension PrivateVoiceMachine {
    /// The call as the ordinary call screen shows one.
    var callPhase: HandsFreeSession.Phase {
        switch phase {
        case .starting: return .starting
        case .listening: return .listening
        case .hearing: return .hearing
        case .finishing, .deciding, .sending, .waiting: return .thinking
        case .speaking: return .speaking
        case .off, .recording: return .failed(callOver)
        }
    }

    /// Why the call isn't on. "The call ended…" shows as Call Ended, anything else as Call Didn't Start.
    var callOver: String {
        switch notice {
        case nil: return "The call ended."
        case .quiet: return "The call ended after a quiet spell."
        case .interrupted: return "The call ended: something else needed the sound."
        case .notSent: return "The call ended: that didn’t send. Your words are in the message box."
        case .noReply: return "The call ended: no reply yet. It will show in the chat when it comes."
        case let other?: return other.words
        }
    }
}

/// The ordinary call screen (`LKCallScreen`), driven by the iPhone's own ears and voice. There's no choice of
/// live voice here: those send the sound away.
struct PrivateCallView: View {
    @ObservedObject var voice: PrivateVoice
    let agentId: String
    let agentName: String
    let palette: Int?
    @State private var started = false
    @Environment(\.dismiss) private var dismiss

    static let words = "Your words become text on this iPhone, and replies are read by the iPhone’s voice."

    private var state: LKCallState {
        let phase = started ? voice.machine.callPhase : .starting
        // `liveVoice`: you can't talk over a reply here, so it isn't offered.
        return LKCallState(phase: phase, muted: voice.muted, connected: true, agentName: agentName, liveVoice: true,
                           microphoneOff: voice.machine.notice == .noMicrophone)
    }

    var body: some View {
        LKCallScreen(agentId: agentId, agentName: agentName, palette: palette, state: state, level: voice.level,
                     muted: voice.muted, mute: { voice.toggleMute() },
                     end: {
                         voice.end()
                         dismiss()
                     },
                     callAgain: { voice.converse() }) {
            VStack(spacing: LK.Spacing.sm) {
                if voice.machine.phase == .hearing {
                    LKPillButton("Send Now", filled: true) { voice.done() }
                } else if voice.machine.phase == .speaking {
                    LKPillButton("Skip", systemImage: "forward.fill") { voice.skip() }
                }
                Text(Self.words)
                    .font(LK.Typography.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, LK.Spacing.xl)
        }
        .sensoryFeedback(.impact(weight: .light), trigger: voice.machine.phase)
        .onAppear {
            voice.converse()
            started = true
        }
        .onDisappear { voice.end() }
    }
}
