import Foundation
import AVFoundation
import Combine
import Speech
import os

enum HandsFreeLog {
    static let log = Logger(subsystem: "com.lekora.app", category: "HandsFree")
}

/// Hands-free conversation (docs/voice.md §3): the app listens, notices when you stop talking,
/// sends what you said as a voice note, plays the reply, and listens again. You can talk over
/// the agent to interrupt it. Runs with the screen locked (background audio).

/// When someone is talking, from microphone levels (dB). Adapts to the room's background noise.
public struct SpeechDetector {
    public enum Event: Equatable {
        case started
        case ended
    }

    /// Talking: this far above the background noise (and at least `minimumLevel`).
    public var margin: Float = 12
    public var minimumLevel: Float = -48
    /// Sustained sound before it counts as talking (a cough or a click doesn't).
    public var startAfter: TimeInterval = 0.15
    /// Quiet after talking before your turn ends.
    public var endAfter: TimeInterval = 1.2
    /// Shorter than this isn't a turn.
    public var minimumTurn: TimeInterval = 0.5
    /// One turn at most (also stops a steady noise from counting as talking forever).
    public var maximumTurn: TimeInterval = 60

    public private(set) var talking = false
    public private(set) var noiseFloor: Float = -60
    private var loudFor: TimeInterval = 0
    private var quietFor: TimeInterval = 0
    private var turnLength: TimeInterval = 0
    private var measured = false

    public init() {}

    public var threshold: Float { max(noiseFloor + margin, minimumLevel) }

    /// One level reading covering `duration` seconds. Returns an event when talking starts or ends.
    public mutating func feed(level: Float, duration: TimeInterval) -> Event? {
        if !measured {
            noiseFloor = level  // the room as it is when listening starts
            measured = true
            return nil
        }
        // Background noise: followed down at once (when nobody's talking), up slowly always, so a
        // steady noise (a fan, a car) stops counting as talking within a few seconds.
        if !talking, level < noiseFloor {
            noiseFloor = level
        } else {
            // Slower while talking, so a long stretch of speech never becomes "background".
            noiseFloor += (level - noiseFloor) * Float(min(duration * (talking ? 0.02 : 0.15), 1))
        }
        let loud = level > threshold
        if !talking {
            loudFor = loud ? loudFor + duration : 0
            if loudFor >= startAfter {
                talking = true
                quietFor = 0
                turnLength = loudFor
                return .started
            }
            return nil
        }
        turnLength += duration
        quietFor = loud ? 0 : quietFor + duration
        if quietFor >= endAfter || turnLength >= maximumTurn {
            talking = false
            loudFor = 0
            let spoke = turnLength - quietFor
            return spoke >= minimumTurn ? .ended : nil
        }
        return nil
    }

    /// Measure the room again (the microphone's sound just changed).
    public mutating func remeasure() {
        reset()
        measured = false
    }

    /// Start over (e.g. after the agent spoke).
    public mutating func reset() {
        talking = false
        loudFor = 0
        quietFor = 0
        turnLength = 0
    }
}

/// The microphone side: continuous listening with echo cancellation, recording each turn.
@MainActor
final class HandsFreeMicrophone {
    struct NoInput: LocalizedError {
        var errorDescription: String? { "The iPhone has no microphone to give right now." }
    }

    private var engine = AVAudioEngine()
    private var file: AVAudioFile?
    private var fileURL: URL?
    private var levels: [Double] = []
    private var recordedFrames: AVAudioFramePosition = 0
    private var sampleRate: Double = 48_000
    /// The last moment of sound before talking was noticed, so the first word isn't cut.
    private var preRoll: [AVAudioPCMBuffer] = []
    private let preRollSeconds = 0.35

    /// Level (dB) and how much time it covers, for every buffer.
    var onLevel: ((Float, TimeInterval) -> Void)?
    /// Every buffer, for the on-device transcriber.
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    /// The agent's streamed voice (docs/voice.md §4), on its own audio engine: the microphone's
    /// engine stays input-only, exactly as when calls recognised speech (owner, 2026-11-13).
    let speech = StreamSpeaker()

    func start() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat,
                                options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP])
        try session.setActive(true)
        #endif
        let input = engine.inputNode
        try? input.setVoiceProcessingEnabled(true)  // echo cancellation: it doesn't hear the agent
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw NoInput() }
        sampleRate = format.sampleRate
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            let level = Self.decibels(buffer)
            let duration = Double(buffer.frameLength) / format.sampleRate
            Task { @MainActor in self?.handle(buffer, level: level, duration: duration) }
        }
        engine.prepare()
        try engine.start()
    }

    /// After iOS stopped it: a phone call, other headphones.
    func restart() throws {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine = AVAudioEngine()
        preRoll = []
        try start()
    }

    func stop() {
        speech.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        file = nil
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        fileURL = nil
    }

    var isRunning: Bool { engine.isRunning }

    /// For the diagnostics line: what the microphone delivers.
    var formatDescription: String {
        let format = engine.inputNode.outputFormat(forBus: 0)
        return "\(Int(format.sampleRate)) Hz, \(format.channelCount) ch, voice processing \(engine.inputNode.isVoiceProcessingEnabled ? "on" : "off")"
    }


    private func handle(_ buffer: AVAudioPCMBuffer, level: Float, duration: TimeInterval) {
        onBuffer?(buffer)
        if let file {
            try? file.write(from: buffer)
            recordedFrames += AVAudioFramePosition(buffer.frameLength)
            levels.append(VoiceWaveform.level(fromDecibels: level))
        } else {
            preRoll.append(buffer)
            var kept = preRoll.reduce(0.0) { $0 + Double($1.frameLength) / sampleRate }
            while kept > preRollSeconds, let first = preRoll.first {
                kept -= Double(first.frameLength) / sampleRate
                preRoll.removeFirst()
            }
        }
        onLevel?(level, duration)
    }

    /// Talking started: record from just before it.
    func beginTurn() {
        guard file == nil, let format = preRoll.first?.format ?? Optional(engine.inputNode.outputFormat(forBus: 0)) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Voice note \(Self.stamp()).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        guard let opened = try? AVAudioFile(forWriting: url, settings: settings, commonFormat: format.commonFormat,
                                            interleaved: format.isInterleaved) else { return }
        file = opened
        fileURL = url
        levels = []
        recordedFrames = 0
        for buffer in preRoll {
            try? opened.write(from: buffer)
            recordedFrames += AVAudioFramePosition(buffer.frameLength)
        }
        preRoll = []
    }

    /// Talking ended: the recording (closed), its length and waveform.
    func endTurn(trailingSilence: TimeInterval) -> (url: URL, duration: TimeInterval, waveform: [Double])? {
        guard file != nil, let url = fileURL else { return nil }
        file = nil  // closes it
        fileURL = nil
        let duration = max(Double(recordedFrames) / sampleRate - trailingSilence * 0.6, 0.3)
        return (url, duration, VoiceWaveform.bars(levels))
    }

    /// Throw away a turn that's being recorded (muted, ended).
    func dropTurn() {
        file = nil
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        fileURL = nil
    }

    nonisolated static func decibels(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return -100 }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += data[i] * data[i] }
        let rms = sqrt(sum / Float(buffer.frameLength))
        return 20 * log10(max(rms, 0.000_001))
    }

    private static func stamp() -> String {
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return format.string(from: Date())
    }
}

/// The iPhone's own speech recognition, on the device, while hands-free listens (owner,
/// 2026-11-12: sending the words the moment you stop talking is much faster than uploading a
/// recording for Hermes to transcribe). Falls back to voice notes when it isn't available.
@MainActor
final class LiveTranscriber {
    private var analyzer: SpeechAnalyzer?
    /// To the recognizer's audio format (AVAudioConverter: works on iOS 26 and later).
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var results: Task<Void, Never>?
    /// Words heard, by where they start in the audio (seconds); later results replace earlier.
    private var pieces: [(start: Double, end: Double, text: String)] = []
    private var fedSeconds: Double = 0
    private var turnStart: Double = 0
    private(set) var ready = false

    /// Which recognizer is listening (for the log): "speech", "dictation", or nil.
    private(set) var kind: String?
    /// Why recognition couldn't start, if it couldn't.
    private(set) var failure: String?
    /// For the diagnostics line: audio given so far and readings received.
    var stats: String { "recognizer heard \(Int(fedSeconds)) s, \(pieces.count) readings" }

    /// Sets up recognition for the iPhone's language (downloading it the first time): Apple's
    /// newest recognizer, or dictation on iPhones (and simulators) without it.
    func prepare() async -> Bool {
        if await prepareSpeech() { kind = "speech"; return true }
        if await prepareDictation() { kind = "dictation"; return true }
        return false
    }

    private func prepareSpeech() async -> Bool {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else { return false }
        let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        guard await start(module) else { return false }
        results = Task { [weak self] in
            do {
                for try await result in module.results {
                    self?.heard(start: result.range.start.seconds, end: result.range.end.seconds,
                                text: String(result.text.characters))
                }
            } catch {}
        }
        return true
    }

    private func prepareDictation() async -> Bool {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale.current) else { return false }
        let module = DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
        guard await start(module) else { return false }
        results = Task { [weak self] in
            do {
                for try await result in module.results {
                    self?.heard(start: result.range.start.seconds, end: result.range.end.seconds,
                                text: String(result.text.characters))
                }
            } catch {}
        }
        return true
    }

    private func start(_ module: any SpeechModule) async -> Bool {
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try await request.downloadAndInstall()
            }
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else { return false }
            let analyzer = SpeechAnalyzer(modules: [module])
            let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
            try await analyzer.start(inputSequence: stream)
            targetFormat = format
            self.analyzer = analyzer
            input = continuation
            ready = true
            return true
        } catch {
            failure = error.localizedDescription
            HandsFreeLog.log.error("Speech recognition couldn't start: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard ready, let input, let target = targetFormat else { return }
        fedSeconds += Double(buffer.frameLength) / buffer.format.sampleRate
        if buffer.format == target {
            input.yield(AnalyzerInput(buffer: buffer))
            return
        }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
        }
        guard let converter else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 1
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 { input.yield(AnalyzerInput(buffer: out)) }
    }

    private func heard(start: Double, end: Double, text: String) {
        // A newer reading of the same stretch of audio replaces the older one.
        pieces.removeAll { $0.start < end && $0.end > start }
        pieces.append((start, end, text))
        pieces.sort { $0.start < $1.start }
        if pieces.count > 400 { pieces.removeFirst(pieces.count - 400) }
    }

    /// Talking started (allowing for the moment before it was noticed).
    func beginTurn(lookBack: Double = 0.5) {
        turnStart = max(fedSeconds - lookBack, 0)
    }

    /// Words recognised so far in this turn (for interrupting the agent only on real speech).
    var wordsSoFar: String {
        pieces.filter { $0.end > turnStart }.map(\.text).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Where this turn starts in the audio (seconds), for the sounds heard alongside.
    var turnStartSeconds: Double { turnStart }

    /// Talking ended: what was said in this turn (each piece with where it starts), once
    /// recognition has caught up.
    func endTurn() async -> [(start: Double, text: String)] {
        if let analyzer, let input {
            _ = input  // keep feeding: recognition goes on for the next turn
            try? await analyzer.finalize(through: CMTime(seconds: fedSeconds, preferredTimescale: 48_000))
        }
        return pieces.filter { $0.end > turnStart }
            .map { (start: $0.start, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.text.isEmpty }
    }

    func stop() {
        input?.finish()
        results?.cancel()
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        ready = false
    }
}

/// How loud you are in a call, 0…1. On its own, because it changes with every bit of sound from the microphone:
/// only what shows it is drawn again, not the whole call screen.
@MainActor
final class CallLevel: ObservableObject {
    @Published private(set) var value: Double = 0

    func heard(_ level: Double) {
        guard abs(level - value) >= 0.02 else { return }  // too little to see
        value = level
    }

    func quiet() { if value != 0 { value = 0 } }
}

/// One hands-free conversation with the chat's agent.
@MainActor
public final class HandsFreeSession: ObservableObject {
    public enum Phase: Equatable {
        case starting
        case listening
        case hearing          // you're talking
        case thinking         // sent; waiting for the reply
        case speaking         // the reply is playing
        case failed(String)
    }

    @Published public private(set) var phase: Phase = .starting {
        // (Not once the call has ended: a turn still being sent then would start the sound.)
        didSet { if phase == .thinking, running { thinkingCue.start(after: 0.7) } else { thinkingCue.stop() } }
    }
    @Published public var muted = false {
        didSet {
            if muted, phase == .hearing, deciding == nil { microphone.dropTurn(); carryOn() }
            detector.reset()
            if muted { level.quiet() }
        }
    }
    /// For the listening animation.
    let level = CallLevel()
    /// The connection is down: what you say is kept, and goes once it's back (docs/message-delivery.md).
    @Published public private(set) var isReconnecting = false
    /// What you said last didn't get to the agent, and waits in the chat with Try Again (until you say something new).
    @Published public private(set) var lastWordsUndelivered = false

    let gateway: GatewayClient
    /// Whose call it is: words go there, whatever chat is open by the time they're sent.
    private let chat: String
    let speaker = ReplySpeaker()
    private let microphone = HandsFreeMicrophone()
    private var transcriber = LiveTranscriber()
    private var sounds = SoundListener()
    private var detector = SpeechDetector()
    private var watching: AnyCancellable?
    /// When your last words were done.
    private var since = Date()
    /// What the agent has said since then, and what of it you heard.
    private var reply = CallReply()
    /// You've said something in this call: what the agent says from then on is spoken.
    private var answering = false
    /// The connection your last words went out on, and whether they cut the agent off.
    private var connection = 0
    private var cutShort = false
    private var thinkingTimeout: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    /// The call is on: started and not ended.
    private var running = false
    /// Counts every start and end. A start that was waiting (the microphone question, recognition being set up)
    /// goes no further if the call ended meanwhile: it kept the microphone, and voice notes stayed silent.
    /// Not simply "ended", as the same session starts again when you switch back to your agent's own voice.
    private var run = 0
    /// The current turn began while the agent was talking (it's paused once words meant for it are heard).
    private var interrupting = false
    /// What was going on when the current turn began: it goes on if that wasn't you.
    private var before: Phase = .listening
    /// Your turn is over and its words are being worked out (since when): nothing moves until that's known.
    private var deciding: Date?
    /// The words of yours that were checked last.
    private var checked = ""
    /// The agent's voice is paused because you may be talking; it goes on if that wasn't you
    /// (owner, 2026-11-22: "it completely stops and then never continues").
    private var agentPaused = false
    /// A soft sound while the agent works on its reply (owner, 2026-11-22: silence after you speak).
    private let thinkingCue = ThinkingCue()
    private var listenedFor: TimeInterval = 0
    private let settleTime: TimeInterval = 2
    /// Without recognition: how much of the turn was clearly sound (noise blips aren't sent).
    private var turnSeconds: TimeInterval = 0
    private var loudSeconds: TimeInterval = 0
    /// This turn's timing (docs/voice.md §3, "Speed"), sent to the instance's log.
    private var turnEnded: Date?
    private var wordsReady: Date?
    private var sentAt: Date?
    private var audioArrived: Date?
    private var turnSounds = ""

    public init(gateway: GatewayClient) {
        self.gateway = gateway
        chat = gateway.activeProfileId
        speaker.belongsToCall = true
    }

    /// A diagnostics line (never your words): on the iPhone's log and the Hermes instance's, so
    /// a call that misbehaves can be understood afterwards (docs/voice.md §3, "Diagnostics").
    private func note(_ line: String) {
        HandsFreeLog.log.info("\(line, privacy: .public)")
        gateway.reportVoiceLog(line, profileId: chat)
    }

    private var peak: Float = -100
    private var lastLevelNote: TimeInterval = 0

    public func start() async {
        run += 1
        let mine = run
        running = true
        // Call Again, after one that failed or ended: as new.
        phase = .starting
        lastWordsUndelivered = false
        answering = false
        interrupting = false
        agentPaused = false
        deciding = nil
        microphoneWait = 2
        // From the first moment: everything else goes quiet (a voice note still loading too).
        AudioSessionOwner.handsFree = true
        let allowed = await AVAudioApplication.requestRecordPermission()
        guard mine == run else { return }
        guard allowed else {
            phase = .failed("Lekora needs the microphone for hands-free. You can allow it in Settings › Lekora.")
            return
        }
        microphone.onLevel = { [weak self] level, duration in self?.heard(level: level, duration: duration) }
        // New ones each time: both go by how much they've been given, and a new recognizer starts at 0.
        transcriber.stop()
        let transcriber = LiveTranscriber()
        self.transcriber = transcriber
        sounds = SoundListener()
        let recognizes = await transcriber.prepare()
        guard mine == run else {
            transcriber.stop()  // it only got ready after the call ended
            return
        }
        if recognizes {
            note("call started: on-device recognition (\(transcriber.kind ?? "?"))")
            // The words tell a turn from noise, so the end of one can come sooner.
            detector.endAfter = 0.9
        } else {
            // No recognition here: only clearer, longer sound counts as talking.
            note("call started: no on-device recognition (\(transcriber.failure ?? "not available")); sending recordings")
            detector.margin = 20
            detector.startAfter = 0.3
            detector.minimumTurn = 1.2
        }
        // Direct voice: the reply's sound as it's made (docs/voice.md §4).
        gateway.onVoiceStream = { [weak self] chunk in self?.streamed(chunk) }
        microphone.speech.onIdle = { [weak self] in self?.tick() }
        microphone.onBuffer = { [weak self] buffer in
            guard let self else { return }
            self.transcriber.feed(buffer)
            if self.transcriber.ready { self.sounds.feed(buffer) }  // laughs etc. go with the words
        }
        AudioSessionOwner.handsFree = true
        do {
            try microphone.start()
        } catch {
            AudioSessionOwner.handsFree = false
            phase = .failed("The microphone couldn't start: \(error.localizedDescription)")
            return
        }
        gateway.callStarted(in: chat)
        note("microphone: \(microphone.formatDescription)")
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled, let self else { return }
                self.checkMicrophone()
                self.checkDelivery()
                self.tick()
            }
        }
        // Follow the chat for the agent's replies.
        watching = gateway.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.followReply() }
        }
        phase = .listening
    }

    public func end() {
        if phase == .speaking || agentPaused { noteReply("not over when the call ended") }
        run += 1
        running = false
        answering = false
        level.quiet()
        thinkingTimeout?.cancel()
        ticker?.cancel()
        transcriber.stop()
        sounds.stop()
        gateway.onVoiceStream = nil
        AudioSessionOwner.handsFree = false
        watching = nil
        microphone.stop()
        speaker.stop()
        thinkingCue.stop()
        gateway.callEnded(in: chat)  // words still on their way go as an ordinary message
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    // MARK: - Listening

    private func heard(level dB: Float, duration: TimeInterval) {
        if !muted { level.heard(VoiceWaveform.level(fromDecibels: dB)) }
        listenedFor += duration
        peak = max(peak, dB)
        if listenedFor - lastLevelNote >= (lastLevelNote == 0 ? 3 : 10) {
            // Every 10 s: is the microphone hearing anything, and what counts as talking.
            note(String(format: "sound: loudest %.0f dB, room %.0f dB, talking above %.0f dB; %@; %@",
                        peak, detector.noiseFloor, detector.threshold, "\(phase)", transcriber.stats))
            peak = -100
            lastLevelNote = listenedFor
        }
        guard !muted else { return }
        // The first moments measure the room (opening the microphone can click).
        if listenedFor < settleTime {
            _ = detector.feed(level: dB, duration: duration)
            detector.reset()
            return
        }
        if phase == .hearing {
            turnSeconds += duration
            if dB > detector.threshold { loudSeconds += duration }
        }
        switch phase {
        case .listening, .speaking, .thinking:
            if detector.feed(level: heardOverAgent(dB), duration: duration) == .started {
                before = phase
                interrupting = phase != .listening
                checked = ""
                turnSeconds = 0
                loudSeconds = 0
                microphone.beginTurn()
                transcriber.beginTurn()
                phase = .hearing
            }
        case .hearing:
            // (A few seconds at most: the call doesn't stay deaf if recognition never answers.)
            if let deciding, Date().timeIntervalSince(deciding) < 5 { return }
            // Talking over the agent pauses it, but only once words meant for it are heard: not a
            // cough, a door, its own voice leaking back, or "mm-hm" (owner, 2026-11-13 and 2026-11-22).
            // If the turn then turns out not to be you, it goes on where it was.
            if interrupting, !agentPaused, agentTalking {
                if !transcriber.ready {
                    pauseAgent()  // no words to go by: any sustained sound
                } else if transcriber.wordsSoFar != checked {
                    checked = transcriber.wordsSoFar
                    if Interruption.isMeant(heard: checked, agent: agentText) { pauseAgent() }
                }
            }
            if detector.feed(level: interrupting && !agentPaused ? heardOverAgent(dB) : dB, duration: duration) == .ended {
                finishTurn()
            } else if !detector.talking {
                if interrupting, agentPaused, transcriber.ready, Interruption.isMeant(heard: transcriber.wordsSoFar, agent: agentText) {
                    finishTurn()  // short, but words for it: "stop"
                    return
                }
                microphone.dropTurn()  // too short to be meant
                carryOn()
            }
        default:
            break
        }
    }

    private func finishTurn() {
        guard let turn = microphone.endTurn(trailingSilence: detector.endAfter) else {
            carryOn()
            return
        }
        let wasInterrupting = interrupting
        detector.reset()
        let ended = Date()
        deciding = ended
        let mine = run
        let agentSaid = agentText  // (gone once you hang up)
        let transcriber = transcriber, sounds = sounds
        Task {
            if transcriber.ready {
                // Words, not loudness, decide: noise with nothing said is never sent.
                let pieces = await transcriber.endTurn()
                try? FileManager.default.removeItem(at: turn.url)
                let said = pieces.map(\.text).joined(separator: " ")
                if wasInterrupting, !Interruption.isMeant(heard: said, agent: mine == run ? agentText : agentSaid) {
                    guard mine == run else { return }
                    // Only the agent's own words, a stray word or "mm-hm" while it talked: not meant
                    // for it. It goes on where it was.
                    note("turn of \(String(format: "%.1f", turn.duration)) s while the agent talked: not meant for it, dropped; it goes on")
                    carryOn()
                    return
                }
                guard !pieces.isEmpty else {
                    guard mine == run else { return }
                    note("turn of \(String(format: "%.1f", turn.duration)) s: no words recognised, dropped (\(transcriber.stats))")
                    carryOn()
                    return
                }
                if mine == run, agentTalking, !agentPaused { pauseAgent() }  // for it after all: not a word more
                // How it was said: laughs, sighs… where they happened.
                let heard = await sounds.sounds(since: transcriber.turnStartSeconds)
                let words = SoundCue.weave(words: pieces, sounds: heard)
                guard mine == run else {
                    await gateway.sendMessage(words, to: chat)  // you hung up meanwhile: an ordinary message
                    return
                }
                turnSounds = SoundCue.summary(sounds.peaks(since: transcriber.turnStartSeconds))
                let tags = Set(heard.map(\.tag)).sorted().joined(separator: " ")
                note("turn of \(String(format: "%.1f", turn.duration)) s: sent \(words.count) characters\(tags.isEmpty ? "" : ", heard \(tags)")")
                let known = cutOff()
                beginWaiting(cutShort: known != nil)
                turnEnded = ended
                wordsReady = Date()
                await gateway.sendMessage(words, handsFree: true, heard: known, to: chat)  // straight to the agent: no upload
                sentAt = Date()
                return
            }
            // No recognition on this iPhone: send the recording (Hermes transcribes it), but
            // only a real stretch of sound.
            guard mine == run else {
                try? FileManager.default.removeItem(at: turn.url)
                return
            }
            // Leaving out the quiet that ended the turn.
            let spoken = max(turnSeconds - detector.endAfter, 0.1)
            let speechy = min(loudSeconds / spoken, 1)
            note("turn: recording of \(String(format: "%.1f", turn.duration)) s, \(Int(speechy * 100))% sound")
            guard turn.duration >= 1.2, speechy >= 0.35 else {
                note("turn dropped (too short or mostly background)")
                try? FileManager.default.removeItem(at: turn.url)
                carryOn()
                return
            }
            note("turn: sent the recording")
            let known = cutOff()
            beginWaiting(cutShort: known != nil)
            do {
                try gateway.sendVoiceNote(at: turn.url, duration: turn.duration, waveform: turn.waveform, handsFree: true,
                                          heard: known, to: chat)
            } catch {
                note("turn didn't send: \(error.localizedDescription)")
                lastWordsUndelivered = true
                phase = .listening
            }
            try? FileManager.default.removeItem(at: turn.url)
        }
    }

    /// What of the agent's reply you've heard up to now ("" for nothing), to go with your words. nil: you heard all it
    /// said, so nothing is cut off.
    private func cutOff() -> String? {
        guard answering else { return nil }
        if let known = heardOfReply {
            noteReply("cut off after about \(EchoFilter.count(known)) words")
            return known
        }
        // Your last words didn't arrive, so the agent hasn't been told yet what they cut off.
        return gateway.outbox.last {
            $0.profileId == chat && $0.handsFree && $0.heard != nil && ($0.state == .failed || $0.state == .unsure)
        }?.heard
    }

    /// What of the reply has sounded so far; nil when that's all of it. It stays the same while the agent is paused.
    private var heardOfReply: String? {
        reply.heard(in: messages, parts: microphone.speech.heardParts, aloud: speaker.speakingId.map { ($0, speaker.heardText) })
    }

    /// How the reply went, for the call log: never its words.
    private func noteReply(_ how: String) {
        note("reply \(how)\(audioArrived == nil ? "" : "; \(microphone.speech.stats)")")
    }

    private func pauseAgent() {
        agentPaused = true
        microphone.speech.pause()
        speaker.pause()
        note("you started talking: the agent paused")
    }

    /// The agent goes on where it paused (the sound wasn't you, or wasn't meant for it).
    private func resumeAgent() {
        guard agentPaused else { return }
        agentPaused = false
        microphone.speech.resume()
        speaker.resume()
    }

    /// That wasn't a turn: everything goes on as it was before.
    private func carryOn() {
        interrupting = false
        deciding = nil
        resumeAgent()
        phase = agentTalking ? .speaking : before
        followReply()  // what came in meanwhile
    }

    /// Your words are about to go: nothing the agent said until now is played any more, and its answer is waited for.
    private func beginWaiting(cutShort: Bool) {
        agentPaused = false
        interrupting = false
        deciding = nil
        speaker.stop()
        microphone.speech.stop()
        answering = true
        self.cutShort = cutShort
        connection = gateway.connections
        letGo()
        if let sounding { reply.letGo(sounding) }
        turn += 1
        given = []
        allSent = []
        sounding = nil
        fetching = false
        failedFetches = 0
        phase = .thinking
        turnEnded = nil
        wordsReady = nil
        sentAt = nil
        audioArrived = nil
        since = Date()
        lastWordsUndelivered = false
        thinkingTimeout?.cancel()
        thinkingTimeout = Task { [weak self] in
            var waited = 0
            while waited < 120 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                // The agent can't answer while the connection is down. A noise in between doesn't end the wait.
                if self.phase == .thinking, !self.isReconnecting { waited += 1 }
            }
            self?.phase = .listening  // no reply after two minutes: your turn again
        }
    }

    /// A phone call or other headphones stop the microphone. Without this the agent would talk on, and not hear you.
    private func checkMicrophone() {
        guard !microphone.isRunning, Date() >= microphoneDue else { return }
        microphoneDue = Date().addingTimeInterval(1)
        if phase == .hearing, deciding == nil {
            microphone.dropTurn()
            carryOn()
        }
        guard (try? microphone.restart()) != nil else { return }  // (not while the phone call lasts)
        // Each time it waits longer: should starting it ever disturb the agent's voice, that can't go on and on.
        microphoneDue = Date().addingTimeInterval(microphoneWait)
        microphoneWait = min(microphoneWait * 2, 60)
        detector.reset()
        detector.remeasure()
        note("the microphone had stopped; on again: \(microphone.formatDescription)")
    }
    private var microphoneDue = Date.distantPast
    private var microphoneWait: TimeInterval = 2

    /// A few times a second: is the connection there, and did your words get to the agent?
    private func checkDelivery() {
        var connected = false
        if case .connected = gateway.state { connected = true }
        if isReconnecting == connected {
            isReconnecting = !connected
            if connected { note("the connection is back") }
        }
        // The app's own retries pause while the screen is locked; a call goes on.
        if !connected, !gateway.pairingProblem, gateway.retryDue {
            Task { [gateway] in await gateway.resumeSavedSession() }
        }
        guard phase == .thinking,
              let last = gateway.outbox.last(where: { $0.profileId == chat && $0.handsFree }),
              last.createdAt >= since, last.state == .failed || last.state == .unsure else { return }
        note("your words didn't get to the agent (\(last.state.rawValue)); your turn")
        lastWordsUndelivered = true
        phase = .listening
    }

    // MARK: - The agent's reply

    private var messages: [ChatEntry] { gateway.timeline.entries(for: chat) }

    /// Whatever the agent has said until now is from before your last words. If they cut it off, so is a reply that was
    /// only announced: the agent is told that none of it was heard.
    private func letGo() {
        reply.begin(after: messages, announced: cutShort ? Array(gateway.voiceReplies.keys) : [])
    }

    /// The instance hasn't confirmed your last words yet. It does that before the agent gets them, so what the agent says
    /// until then isn't its answer. (After a new connection that holds only if you cut it off: what was said meanwhile
    /// comes first, and your words may have been part of that.)
    private var wordsOnTheirWay: Bool {
        (cutShort || connection == gateway.connections)
            && gateway.outbox.contains {
                $0.profileId == chat && $0.handsFree && $0.createdAt >= since && ($0.state == .waiting || $0.state == .handed)
            }
    }

    /// Watches the chat after your turn: the agent's messages, one after another, played as they come.
    private func followReply() {
        guard answering, phase == .thinking || phase == .speaking || phase == .listening else { return }
        guard !wordsOnTheirWay else {
            if cutShort { letGo() }
            return
        }
        let said = reply.current(in: messages)
        for entry in said where !reply.finished.contains(reply.key(of: entry)) {
            guard follow(entry) else { return }
            reply.finished.insert(reply.key(of: entry))
        }
        if !said.isEmpty { replyFinished() }
    }

    /// Plays what there is of one of the agent's messages. True once all of it has been heard.
    private func follow(_ entry: ChatEntry) -> Bool {
        let key = reply.key(of: entry)
        if entry.voicing != nil || gateway.voiceReplies[key] != nil || entry.spoken != nil {
            // A voice reply is only ever heard in the agent's voice: never the iPhone's on top.
            if speaker.speakingId == entry.id { speaker.stop() }
            reply.readAloud.remove(entry.id)
            return followVoice(entry, key: key)
        }
        // The agent has (or may have) its own voice: wait for it rather than starting the
        // iPhone voice, which would then talk on top of it (owner, 2026-11-13).
        if gateway.hermesVoice[chat]?.available != false, entry.status == .streaming { return false }
        // No Hermes voice (or a finished reply that never got one): the iPhone voice reads it.
        let settings = gateway.voiceSettings[chat] ?? .standard
        reply.readAloud.insert(entry.id)
        speaker.follow(id: entry.id, text: entry.text, final: entry.status != .streaming, settings: settings)
        if speaker.speakingId != nil, phase != .speaking {
            thinkingTimeout?.cancel()
            phase = .speaking
        }
        return entry.status != .streaming && speaker.speakingId == nil
    }

    // MARK: - The agent's own voice: sound streamed as it's made (docs/voice.md §4), or a file for each part

    /// Parts ("key#index") given to the speaker, as a stream or a file: each is played once.
    private var given: Set<String> = []
    /// Messages the instance has sent all the sound of.
    private var allSent: Set<String> = []
    /// The message whose sound came last.
    private var sounding: String?
    private var fetching = false
    private var failedFetches = 0
    /// Counts your turns: a file fetched for an earlier one isn't played.
    private var turn = 0

    /// While the agent talks, only sound clearly louder than its own voice leaking back from
    /// the speaker counts as you (you close to the phone: about -20 dB; its voice: -30 to -45).
    private func heardOverAgent(_ dB: Float) -> Float {
        guard agentTalking || phase == .speaking, dB < -30 else { return dB }
        return min(dB, detector.threshold - 1)
    }

    /// What the agent has said so far (to tell its voice leaking back from yours).
    private var agentText: String { EchoFilter.said(reply.text(in: messages), words: wordsSaid) }

    /// How many words of its reply the agent has said.
    private var wordsSaid: Int { EchoFilter.count(heardOfReply ?? reply.text(in: messages)) }

    /// The agent has sound playing or waiting to go on (a pause still counts: it may resume).
    private var agentTalking: Bool { agentPaused || speaker.speakingId != nil || microphone.speech.isSpeaking }

    private func streamed(_ chunk: VoiceStreamData) {
        guard running, answering, !reply.isOld(chunk.message_id) else { return }
        guard !wordsOnTheirWay else { return reply.letGo(chunk.message_id) }
        if chunk.end == true {
            allSent.insert(chunk.message_id)
            microphone.speech.endOfReply()
            _ = nextFile(of: chunk.message_id, in: gateway.liveSpeech[chunk.message_id] ?? [])
            return
        }
        let piece = "\(chunk.message_id)#\(chunk.index)"
        // Sound this version can't play isn't noted: that part is played from its file.
        if let sound = Data(base64Encoded: chunk.data), !sound.isEmpty, chunk.codec == nil || chunk.codec == "opus" {
            let first = audioArrived == nil
            soundArrived(piece, of: chunk.message_id)
            if chunk.codec == nil {
                microphone.speech.play(pcm: sound, rate: chunk.rate, piece: piece)
            } else {
                microphone.speech.play(opus: sound, rate: chunk.rate, skip: chunk.skip ?? 0, piece: piece)
            }
            if first { reportTiming() }
        }
        if chunk.last == true, given.contains(piece) { microphone.speech.finish(piece: piece, text: chunk.text) }
    }

    /// Sound of the reply is there, about to be played.
    private func soundArrived(_ piece: String, of key: String) {
        given.insert(piece)
        sounding = key
        thinkingTimeout?.cancel()
        if audioArrived == nil { audioArrived = Date() }
        if phase == .thinking || phase == .listening {
            phase = .speaking
        } else if phase == .hearing, !agentTalking,
                  !interrupting || !transcriber.ready || Interruption.isMeant(heard: transcriber.wordsSoFar, agent: agentText) {
            // You're talking: it waits until it's clear whether that was for it. (A noise while it was thinking doesn't
            // hold it up; words that follow pause it.)
            agentPaused = true
            microphone.speech.pause()
        }
    }

    /// The first part that still has to be played from its file. Without one, and with everything sent, the speaker has
    /// all there is of this message.
    private func nextFile(of key: String, in parts: [ChatFile]) -> Int? {
        let next = parts.indices.first { !given.contains("\(key)#\($0)") }
        if next == nil, allSent.contains(key) { reply.ended.insert(key) }
        return next
    }

    /// The parts that weren't streamed are played from their files, in order. True once everything has been heard.
    private func followVoice(_ entry: ChatEntry, key: String) -> Bool {
        let parts = (entry.spoken?.isEmpty == false ? entry.spoken : gateway.liveSpeech[key]) ?? []
        if entry.spoken != nil || entry.voiceProblem != nil, allSent.insert(key).inserted, sounding == key {
            microphone.speech.endOfReply()  // (an older plugin doesn't say so itself)
        }
        if let next = nextFile(of: key, in: parts) {
            playFile(parts[next], as: "\(key)#\(next)", of: key)
            return false
        }
        return reply.ended.contains(key) && !fetching && !microphone.speech.isSpeaking
    }

    private func playFile(_ part: ChatFile, as piece: String, of key: String) {
        guard !fetching else { return }
        fetching = true
        let mine = turn
        Task {
            let url = try? await gateway.fileURL(for: part, inCall: true)
            guard mine == turn, running else { return }
            if let url {
                failedFetches = 0
                let first = audioArrived == nil
                soundArrived(piece, of: key)
                microphone.speech.play(file: url, piece: piece)
                if first { reportTiming() }
            } else {
                // Tried again in a moment. A part that can't be had doesn't hold up the rest.
                if case .connected = gateway.state { failedFetches += 1 }
                if failedFetches >= 3 {
                    failedFetches = 0
                    given.insert(piece)
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard mine == turn, running else { return }
            }
            fetching = false
            followReply()
        }
    }

    /// The first sound of the reply is playing: how long each step took on this side.
    private func reportTiming() {
        guard let ended = turnEnded, let words = wordsReady, let sent = sentAt else { return }
        let now = Date()
        let arrived = audioArrived ?? now
        let timing = VoiceTimingData(
            silence_wait: detector.endAfter,
            recognize: words.timeIntervalSince(ended),
            audio_received: arrived.timeIntervalSince(sent),
            playing: now.timeIntervalSince(arrived),
            total: now.timeIntervalSince(ended) + detector.endAfter,
            sounds: turnSounds.isEmpty ? nil : turnSounds)
        HandsFreeLog.log.info("Hands-free timing: \(timing.total, format: .fixed(precision: 1), privacy: .public)s from your last word to the first sound")
        gateway.reportVoiceTiming(timing, profileId: chat)
        turnEnded = nil
    }


    /// The reply is done: your turn.
    private func replyFinished() {
        guard phase == .speaking || phase == .thinking else { return }
        noteReply("finished")
        phase = .listening
        detector.reset()
    }

    /// Checked a few times a second while speaking: playback ending means your turn.
    func tick() {
        guard phase == .speaking else { silentSince = nil; return }
        guard !agentTalking, !fetching else { silentSince = nil; return }
        // Nothing playing: the reply decides whether it's over (all its sound heard and sent).
        // A gap while more is on its way (slow internet, the next sentence) is not the end
        // (owner, 2026-11-13: replies stopped and the call went back to listening).
        followReply()
        guard phase == .speaking else { return }
        let now = Date()
        if let since = silentSince, now.timeIntervalSince(since) > 20 {
            note("reply: nothing more arrived for 20 s, your turn")
            phase = .listening  // (if more does come, it's still played)
            detector.reset()
        } else if silentSince == nil {
            silentSince = now
        }
    }
    private var silentSince: Date?
}

/// What the agent has said in a call since your last words, and what you know of it (docs/voice.md §3): you don't know what
/// never sounded. Apart from the microphone and the speaker, so it can be tested.
struct CallReply {
    /// Its messages from before your last words, by id and by the id their sound comes under: they never sound again.
    private var old: Set<String> = []
    private var oldSeq = 0
    /// The texts of messages still being written, as last seen, by the id their sound comes under.
    private var drafts: [String: String] = [:]
    /// A message that was being written when the connection was lost comes back under another id.
    private var renamed: [String: String] = [:]

    /// Messages the speaker has all the sound of; those heard to the end; those the iPhone voice reads.
    var ended: Set<String> = []
    var finished: Set<String> = []
    var readAloud: Set<String> = []

    /// Your words: whatever the agent has said (`entries`), or announced as given here, is from before.
    mutating func begin(after entries: [ChatEntry], announced: [String] = []) {
        for entry in current(in: entries) { old.formUnion([entry.id, key(of: entry)]) }
        old.formUnion(announced)
        oldSeq = max(oldSeq, entries.compactMap(\.seq).max() ?? 0)
        ended = []
        finished = []
        readAloud = []
    }

    /// This one is from before as well.
    mutating func letGo(_ key: String) { old.insert(key) }

    func isOld(_ key: String) -> Bool { old.contains(key) }

    /// The id a message's sound comes under.
    func key(of entry: ChatEntry) -> String { renamed[entry.id] ?? entry.voiceKey ?? entry.id }

    /// The agent's messages since your last words, in order.
    mutating func current(in entries: [ChatEntry]) -> [ChatEntry] {
        var said: [ChatEntry] = []
        for entry in entries.reversed() {
            if let seq = entry.seq, seq <= oldSeq { break }
            if entry.role == .agent { said.insert(entry, at: 0) }
        }
        let here = Set(said.map(\.id))
        for entry in said {
            let key = key(of: entry)
            if entry.status == .streaming {
                drafts[key] = entry.text
            } else if drafts.removeValue(forKey: key) == nil,
                      let draft = drafts.first(where: { !here.contains($0.key) && Self.isSame(entry.text, as: $0.value) }) {
                renamed[entry.id] = draft.key
                drafts[draft.key] = nil
            }
        }
        return said.filter { !isOld($0.id) && !isOld(key(of: $0)) }
    }

    /// Whether a saved message is the one that was being written.
    private static func isSame(_ text: String, as draft: String) -> Bool {
        text == draft || (draft.count >= 20 && text.hasPrefix(draft))
    }

    /// All it said, the way it's spoken.
    mutating func text(in entries: [ChatEntry]) -> String {
        current(in: entries).map(Self.spoken).joined(separator: " ")
    }

    private static func spoken(_ entry: ChatEntry) -> String { SpeechText.clean(entry.spokenText ?? entry.text) }

    /// What you heard of it: "" for nothing. nil when it said nothing, or you heard all of it: then nothing is cut off.
    /// `parts`: its voice, as far as it has sounded. `aloud`: the message the iPhone voice is reading, and what it has said.
    mutating func heard(in entries: [ChatEntry], parts: [HeardPart], aloud: (id: String, text: String)? = nil) -> String? {
        let messages = current(in: entries)
        var known: [String] = []
        func soFar() -> String { known.filter { !$0.isEmpty }.joined(separator: " ") }
        for entry in messages {
            let key = key(of: entry), text = Self.spoken(entry), written = entry.status != .streaming
            if finished.contains(key) {
                known.append(text)
            } else if readAloud.contains(entry.id) {
                let reading = aloud?.id == entry.id
                known.append(reading ? aloud?.text ?? "" : written ? text : "")
                if reading || !written { return soFar() }
            } else {
                let own = parts.filter { Self.message(of: $0) == key }
                let (words, all) = Self.heard(own, of: text, written: written, ended: ended.contains(key))
                known.append(words)
                if !all { return soFar() }
            }
        }
        // Sound that's here before its message.
        let keys = Set(messages.map { self.key(of: $0) })
        var early: [String] = []
        for part in parts where !keys.contains(Self.message(of: part)) && !early.contains(Self.message(of: part)) {
            early.append(Self.message(of: part))
        }
        for key in early {
            let own = parts.filter { Self.message(of: $0) == key }
            let (words, all) = Self.heard(own, of: "", written: false, ended: ended.contains(key))
            known.append(words)
            if !all { return soFar() }
        }
        return nil
    }

    private static func message(of part: HeardPart) -> String {
        part.piece.lastIndex(of: "#").map { String(part.piece[..<$0]) } ?? part.piece
    }

    /// About how fast a voice talks, for a part whose words aren't known (yet).
    static let charactersPerSecond = 14.0

    /// What was heard of one message (`parts`: its sound), and whether that's all of it.
    private static func heard(_ parts: [HeardPart], of text: String, written: Bool, ended: Bool) -> (words: String, all: Bool) {
        let words = EchoFilter.split(text)
        var said: [Substring] = []
        var guessed = false
        for part in parts {
            if part.text != nil {
                said += EchoFilter.split(part.words)
            } else {
                // It goes on in the message where the parts before it ended.
                guessed = true
                let rest = words.dropFirst(said.count).joined(separator: " ")
                let share = part.seconds * charactersPerSecond / Double(rest.count + 1)
                said += EchoFilter.split(HeardPart.opening(of: rest, share: min(share, 1)))
            }
            guard part.whole else { return (said.joined(separator: " "), false) }
        }
        return (said.joined(separator: " "), ended || (written && !guessed && said.count >= words.count))
    }
}

/// Telling your words from the agent's own voice leaking back into the microphone.
public enum EchoFilter {
    static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    }

    static func split(_ text: String) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }

    static func count(_ text: String) -> Int { split(text).count }

    /// The first words of `text`, and a few more: only what the agent has said by now can leak back, a word from further
    /// on in its reply is yours. All of it from the start, as recognition gives back its whole phrase: what leaked in
    /// before you began talking too (measured: with only the last words, one noise in four passed for you).
    static func said(_ text: String, words: Int, margin: Int = 12) -> String {
        split(text).prefix(max(words, 0) + margin).joined(separator: " ")
    }

    /// How many of the words heard aren't in what the agent is saying.
    public static func fresh(heard: String, agent: String) -> Int {
        freshWords(heard: heard, agent: agent).count
    }

    /// The words heard that aren't in what the agent is saying.
    public static func freshWords(heard: String, agent: String) -> [String] {
        let theirs = Set(words(agent))
        return words(heard).filter { !theirs.contains($0) }
    }
}


/// Whether words heard while the agent talks are meant for it (owner, 2026-11-22): its own voice leaking
/// back, a stray word or "mm-hm" aren't; "wait", "stop", "hold on" are at once; otherwise two words
/// that aren't the agent's own and aren't just acknowledgements.
public enum Interruption {
    static let acknowledgements: Set<String> = [
        "mm", "mhm", "mmhm", "mm-hm", "hmm", "hm", "uh", "um", "huh", "uh-huh", "uhhuh", "ah", "oh", "yeah", "yep",
        "yes", "ya", "yup", "ok", "okay", "k", "right", "sure", "cool", "nice", "wow", "great", "got", "it", "i",
        "see", "totally", "exactly", "true", "haha", "ha", "lol", "gotcha", "alright", "fine", "good", "perfect", "nah"]
    static let stopWords: [String] = ["wait", "stop", "hold on", "hang on", "hold up", "pause", "excuse me", "sorry", "actually", "no no"]

    public static func isMeant(heard: String, agent: String) -> Bool {
        let lower = heard.lowercased()
        let fresh = EchoFilter.freshWords(heard: heard, agent: agent)
        if stopWords.contains(where: { word in
            lower.range(of: "\\b\(word)\\b", options: .regularExpression) != nil && fresh.contains(where: { word.contains($0) })
        }) { return true }
        return fresh.filter { !acknowledgements.contains($0) }.count >= 2
    }
}

/// A soft two-note sound every couple of seconds while the agent works on its reply, so a call
/// never goes silent (owner, 2026-11-22). Quiet, made on the phone, stopped the moment it answers.
@MainActor
final class ThinkingCue {
    private var player: AVAudioPlayer?
    private var starting: Task<Void, Never>?

    func start(after delay: Double) {
        guard starting == nil, player?.isPlaying != true else { return }
        starting = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.starting = nil
            if self.player == nil { self.player = try? AVAudioPlayer(data: Self.sound()) }
            self.player?.numberOfLoops = -1
            self.player?.volume = 0.12
            self.player?.currentTime = 0
            self.player?.play()
        }
    }

    func stop() {
        starting?.cancel()
        starting = nil
        player?.stop()
    }

    /// 2.4 s: two short soft notes, then quiet. 16-bit mono WAV.
    nonisolated static func sound(rate: Int = 22_050) -> Data {
        let total = Int(2.4 * Double(rate))
        var samples = [Int16](repeating: 0, count: total)
        for (start, frequency) in [(0.0, 660.0), (0.18, 880.0)] {
            let first = Int(start * Double(rate)), length = Int(0.12 * Double(rate))
            for i in 0..<length where first + i < total {
                let t = Double(i) / Double(rate)
                let envelope = sin(Double.pi * Double(i) / Double(length))  // soft in, soft out
                samples[first + i] = Int16(sin(2 * Double.pi * frequency * t) * envelope * 0.5 * 32_767)
            }
        }
        var data = Data()
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + total * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); put(UInt32(total * 2))
        samples.forEach { put($0) }
        return data
    }
}
