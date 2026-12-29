import SwiftUI
import AVFoundation
import Combine
#if canImport(UIKit)
import UIKit
#endif

// Voice in a private chat (docs/private-voice.md): dictate a message, have a reply read aloud, or talk back and
// forth hands-free. The iPhone turns speech into text and text into speech by itself. No audio is recorded to a
// file or sent anywhere: what leaves this file is text, through `send` and `onText`. It never touches the gateway,
// and it logs nothing you say.

// MARK: - The rules

/// What voice is doing and what comes next. No audio and no clocks of its own, so it can be tested.
struct PrivateVoiceMachine: Equatable {
    enum Kind: Equatable {
        /// Speaking one message into the message box.
        case dictation
        /// Hands-free: you talk, it's sent, the reply is read, and it listens again.
        case conversation
        /// One reply read aloud.
        case reading
    }

    enum Phase: Equatable {
        case off
        /// Asking for the microphone, setting up recognition.
        case starting
        case dictating
        /// Dictation is over and its last words are being worked out.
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
        case dictate, converse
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
        /// The final words of a turn (or of the dictation).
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
        /// Microphone, recognition and audio off.
        case release
    }

    /// Nothing said while listening: the conversation ends (an unattended phone doesn't go on listening).
    static let quietLimit: TimeInterval = 90
    /// Dictation: this long without a new word finishes it, and it's never longer than the second.
    static let dictationQuietLimit: TimeInterval = 45
    static let dictationLimit: TimeInterval = 300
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
        case .dictate: return begin(.dictation)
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
            move(to: kind == .dictation ? .dictating : .listening)
            return []

        case .failed(let problem):
            guard isActive else {
                notice = problem
                return []
            }
            let unsent = unsentWords
            return (unsent.isEmpty ? [] : [.offer(unsent)]) + end(problem)

        case .words(let said):
            guard [.dictating, .finishing, .hearing, .deciding].contains(phase), said != words, !said.isEmpty else { return [] }
            words = said
            if phase == .dictating { idle = 0 }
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
            if phase == .dictating { return close(.finishing) }
            if phase == .hearing { return close(.deciding) }
            return []

        case .heard(let said):
            let text = said.trimmingCharacters(in: .whitespacesAndNewlines)
            if phase == .finishing {
                return (text.isEmpty ? [] : [.offer(text)]) + end(text.isEmpty ? .nothingHeard : nil)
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
            let unsent = why == .interrupted ? unsentWords : ""
            let effects = end(why == .interrupted ? .interrupted : nil)
            return (unsent.isEmpty ? [] : [.offer(unsent)]) + effects
        }
    }

    /// Heard and not on its way yet.
    private var unsentWords: String {
        [.dictating, .finishing, .hearing, .deciding].contains(phase) ? words : ""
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
        case .dictating:
            if idle >= Self.dictationQuietLimit || length >= Self.dictationLimit { return close(.finishing) }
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
    func beginTurn()
    var words: String { get }
    func finishTurn() async -> String
    func stop()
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
/// microphone, so it keeps only the last moment in memory and writes no file. The recognizer is
/// `SpeechAnalyzer`, which works on the iPhone; with none, voice is off (no recording is sent instead).
@MainActor
final class PrivateVoicePhoneEars: PrivateVoiceEars {
    private let microphone = HandsFreeMicrophone()
    private let transcriber = LiveTranscriber()
    private var started = false
    var listens = true

    func allowed() async -> Bool { await AVAudioApplication.requestRecordPermission() }
    func prepare() async -> Bool { await transcriber.prepare() }

    func start(onLevel: @escaping (Float, TimeInterval) -> Void) throws {
        microphone.onLevel = onLevel
        microphone.onBuffer = { [weak self] buffer in
            guard let self, self.listens else { return }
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

// MARK: - Putting them together

/// One private chat's voice. The chat screen sets `send` and `onText`, hands it replies as they arrive, and
/// calls `lock()` when Private locks.
@MainActor
final class PrivateVoice: ObservableObject {
    @Published private(set) var machine = PrivateVoiceMachine()

    /// Text for the message box: what was dictated, or words that didn't send.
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

    func dictate() { if free() { handle(.dictate) } }
    func converse() { if free() { handle(.converse) } }

    /// Reads one reply aloud; the same one again stops it.
    func toggleRead(id: String, text: String) {
        if free() { handle(.read(.init(id: id, text: text))) }
    }

    func done() {
        detector.reset()
        if machine.phase == .dictating || machine.phase == .hearing { push(words: ears?.words) }
        handle(.done)
    }

    func skip() { handle(.skip) }
    func end() { handle(.stop(.user)) }

    /// The phone or Private locked: stop at once and drop what was heard.
    func lock() {
        locks += 1
        handle(.stop(.locked))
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
        ears?.listens = next.phase != .speaking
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

    private func release() {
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
        detector.remeasure()
        settling = 0.5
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
        case .dictating:
            push(words: ears?.words)
        default:
            break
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
        if [.dictating, .finishing, .deciding].contains(machine.phase) { push(words: ears?.words) }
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
        // A phone call's banner, Siri, the app switcher.
        on(UIApplication.willResignActiveNotification) { voice, _ in
            if !voice.asking { voice.handle(.stop(.interrupted)) }
        }
        on(AVAudioSession.interruptionNotification, queue: .main) { voice, note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            if type == .began { voice.handle(.stop(.interrupted)) }
        }
        // Headphones taken out, or a car connecting: a private reply doesn't come out of the speaker.
        on(AVAudioSession.routeChangeNotification, queue: .main) { voice, note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            let car = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .carAudio }
            if reason == .oldDeviceUnavailable || (reason == .newDeviceAvailable && car) {
                voice.handle(.stop(.interrupted))
            }
        }
        #endif
    }
}

// MARK: - Views

/// Above the message box, only while voice is on or has something to say: what it's doing. The message bar's mic
/// (dictation) and the phone button in the top bar (hands-free) start it.
struct PrivateVoiceBar: View {
    @ObservedObject var voice: PrivateVoice

    private var state: PrivateVoiceMachine { voice.machine }

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            if let notice = state.notice {
                Text(notice.words)
                    .font(LK.Typography.footnote)
                    .foregroundStyle(LK.Palette.quietText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if state.isActive { card }
        }
        .onChange(of: state.notice) { _, notice in
            if let notice { LKSpoken.now(notice.words) }
        }
        .onDisappear { voice.end() }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            HStack(spacing: LK.Spacing.sm) {
                Image(systemName: state.phase == .speaking ? "speaker.wave.2.fill" : "mic.fill")
                    .foregroundStyle(LK.Palette.accent)
                    .symbolEffect(.pulse, isActive: state.phase == .hearing || state.phase == .dictating)
                    .accessibilityHidden(true)
                Text(status).font(LK.Typography.headline)
                Spacer(minLength: 0)
            }
            if !state.words.isEmpty {
                Text(state.words)
                    .font(LK.Typography.callout)
                    .lineLimit(4)
                    .truncationMode(.head)
            }
            HStack(spacing: LK.Spacing.sm) {
                switch state.kind {
                case .dictation:
                    LKPillButton("Cancel") { voice.end() }
                    Spacer(minLength: 0)
                    if state.phase == .dictating {
                        LKPillButton("Done", systemImage: "checkmark", filled: true) { voice.done() }
                    }
                case .conversation:
                    LKPillButton("End", tint: LK.Palette.danger) { voice.end() }
                    Spacer(minLength: 0)
                    if state.phase == .hearing {
                        LKPillButton("Send Now", filled: true) { voice.done() }
                    } else if state.phase == .speaking {
                        LKPillButton("Skip", systemImage: "forward.fill") { voice.skip() }
                    }
                case .reading, nil:
                    Spacer(minLength: 0)
                    LKPillButton("Stop", systemImage: "stop.fill") { voice.end() }
                }
            }
        }
        .padding(LK.Spacing.md)
        .background(LK.Canvas.card, in: RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
    }

    private var status: String {
        switch state.phase {
        case .off: return ""
        case .starting: return "Getting ready…"
        case .dictating, .listening: return "Listening…"
        case .finishing: return "One moment…"
        case .hearing: return "Hearing you…"
        case .deciding, .sending: return "Sending…"
        case .waiting: return "Waiting for the reply…"
        case .speaking: return "Reading aloud"
        }
    }
}

#Preview("Private voice") {
    PrivateVoiceBar(voice: PrivateVoice())
        .padding(LK.Spacing.lg)
        .background(LK.Canvas.page)
}
