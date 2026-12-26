import Foundation
import AVFoundation

/// How much of a part of the reply has really been played (docs/voice.md §3: the agent is told what you heard when you cut in).
struct HeardPart: Equatable {
    let piece: String
    /// Its words, once they've come (with its last sound).
    let text: String?
    let seconds: Double
    /// 0…1 of it, once all of it is here; nil until then.
    let share: Double?
    /// Played to its end.
    let whole: Bool

    /// The words of it that were heard.
    var words: String {
        guard let text, let share else { return "" }
        return whole ? text : Self.opening(of: text, share: share)
    }

    /// The first words, up to this share of the text. A longer word takes longer to say; one that was cut off isn't counted.
    static func opening(of text: String, share: Double) -> String {
        let words = text.split(whereSeparator: \.isWhitespace)
        let reached = share * Double(words.reduce(0) { $0 + $1.count + 1 })
        var said = 0
        return words.prefix { word in
            said += word.count + 1
            return Double(said) <= reached
        }.joined(separator: " ")
    }
}

/// When the agent's streamed voice may play, and when it waits for more to come (docs/voice.md §4). If it has to pause, then
/// once, long enough not to have to again, and between two parts (sentences) rather than inside a word.
/// Only the decisions, without any sound. tools/call_link_check.py tries these numbers on bad connections: keep them the same.
struct VoicePacing {
    /// Seconds in hand before the first sound of a reply…
    static let firstHold = 1.0
    /// …and once the voice has broken off earlier in this call.
    static let firstHoldAfterTrouble = 2.0
    /// Before going on after a pause, and before starting a part that isn't all here.
    static let nextHold = 1.0
    /// Uncompressed sound may simply be too much for the connection: twice as much each time it breaks off, up to this.
    static let nextHoldAtMost = 4.0
    /// A part has ended and nothing new came for this long (the agent went off to do something): play what's held.
    static let quietAfterPart = 0.7
    /// The same inside a part, with nothing playing either: nothing is ever kept back for good.
    static let quiet = 1.5
    /// A gap between two parts this short isn't a pause.
    static let unnoticeable = 0.1

    /// The sound is compressed (from this plugin on): it comes much faster than it plays.
    var compressed = false
    /// Times the voice broke off inside a part, pauses between parts, and the silence of both.
    private(set) var breaks = 0
    private(set) var pauses = 0
    private(set) var silence = 0.0

    private var waiting: [(part: Int, seconds: Double)] = []
    private var ended: Set<Int> = []
    /// Everything up to this part has been sent.
    private var sentThrough = -1
    private var latest = -1
    private var lastNews = 0.0
    private var started = false
    /// The part whose sound plays as it comes.
    private var flowing: Int?
    private var lastPlayed = -1
    private var trouble = false

    mutating func arrived(part: Int, seconds: Double, at now: TimeInterval) {
        waiting.append((part, seconds))
        latest = max(latest, part)
        lastNews = now
    }

    /// All of this part is here (its last sound may come right after this).
    mutating func ended(part: Int, at now: TimeInterval) {
        ended.insert(part)
        lastNews = now
    }

    /// Nothing more is coming for the parts so far.
    mutating func sent(through part: Int) { sentThrough = max(sentThrough, part) }

    /// How many of the waiting sounds to play now. `inHand`: seconds the player still has; below zero, how long it has been silent.
    mutating func due(inHand: Double, at now: TimeInterval) -> Int {
        guard let next = waiting.first?.part else { return 0 }
        if next == flowing, inHand <= 0 {
            // It broke off. (What piled up behind a stall comes all at once, so this may still go on right away.)
            flowing = nil
            breaks += 1
        }
        var ahead = max(inHand, 0)
        let noNews = now - lastNews
        let stuck = noNews >= Self.quiet && (!started || inHand <= -Self.quiet)
        var count = 0
        while let part = waiting.first?.part {
            let chunks = waiting.prefix { $0.part == part }
            let seconds = chunks.reduce(0) { $0 + $1.seconds }
            // (Parts come one after another.)
            let complete = ended.contains(part) || part < latest
            guard part == flowing || part <= sentThrough || stuck
                    || (complete ? ahead > 0 || shortMayStart(noNews: noNews) : seconds >= enough) else { break }
            // (Not the time the agent worked between two messages.)
            if started, count == 0, inHand < 0, part <= sentThrough || lastPlayed > sentThrough {
                silence -= inHand
                if part != lastPlayed, inHand < -Self.unnoticeable { pauses += 1 }
            }
            started = true
            flowing = part
            lastPlayed = part
            ahead += seconds
            count += chunks.count
            waiting.removeFirst(chunks.count)
        }
        return count
    }

    /// A part that's all here can't break off. But after a pause, a very short one waits a moment for the next:
    /// otherwise it's a few words between two silences.
    private func shortMayStart(noNews: Double) -> Bool {
        !started || waiting.reduce(0) { $0 + $1.seconds } >= enough || noNews >= Self.quietAfterPart
    }

    private var enough: Double { hold - 0.001 }  // (sums of many short sounds)
    private var hold: Double {
        guard started else { return trouble ? Self.firstHoldAfterTrouble : Self.firstHold }
        return compressed ? Self.nextHold : min(Self.nextHold * pow(2, Double(max(breaks - 1, 0))), Self.nextHoldAtMost)
    }

    /// Everything starts over, except that a connection that gave trouble in this call is trusted less.
    mutating func startOver() {
        let trusted = !trouble && breaks == 0
        self = VoicePacing()
        trouble = !trusted
    }
}

/// Plays the agent's streamed voice as it arrives (docs/voice.md §4): Opus or 16-bit mono PCM pieces,
/// and whole files for parts that weren't streamed, one after another.
@MainActor
final class StreamSpeaker {
    private struct Part {
        let key: String?
        var text: String?
        /// Its last sound is here.
        var ended = false
        var frames = 0
        var heard = 0
        var decoder: CallVoiceDecoder?
    }

    private struct Sound {
        let part: Int
        var buffer: AVAudioPCMBuffer
        /// Where it starts on the player's clock, once the player has it.
        var start: Int?
        var heard = 0
        var frames: Int { Int(buffer.frameLength) }
    }

    private var engine = AVAudioEngine()
    private var node = AVAudioPlayerNode()
    /// Set by the first sound of a reply; anything after it is converted to this.
    private var format: AVAudioFormat?
    private var pacing = VoicePacing()
    private var parts: [Part] = []
    /// Kept in hand until `pacing` says so, then queued for the player until heard.
    private var held: [Sound] = []
    private var queue: [Sound] = []
    /// On the player's clock (samples; it runs on through silence and stands still in a pause): how far it is, and
    /// where the sound it has ends.
    private var position = 0
    private var end = 0
    /// When everything queued had been played (the player's clock is no help while the engine is off).
    private var ranOutAt: TimeInterval?
    private(set) var paused = false
    private var pausedAt: TimeInterval = 0

    /// Everything queued has been heard.
    var onIdle: (() -> Void)?
    var isSpeaking: Bool { !queue.isEmpty || !held.isEmpty }

    init() {
        #if os(iOS)
        // iOS's audio started afresh: every engine is dead, and the call's sound settings are gone.
        resetObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.engineLost = true
                guard let was = self.session else { return }
                try? AVAudioSession.sharedInstance().setCategory(was.category, mode: was.mode, options: was.options)
            }
        }
        #endif
    }

    // MARK: - What to play

    func play(opus: Data, rate: Int, skip: Int = 0, piece: String) {
        let part = part(piece)
        if parts[part].decoder == nil { parts[part].decoder = CallVoiceDecoder(rate: rate, skip: skip) }
        guard let sound = parts[part].decoder?.decode(opus) else { return }
        pacing.compressed = true
        add(sound, to: part)
    }

    func play(pcm: Data, rate: Int, piece: String? = nil) {
        let frames = pcm.count / 2
        guard rate > 0, frames > 0, let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let out = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        pcm.withUnsafeBytes { raw in
            for i in 0..<frames {
                out[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32_768
            }
        }
        pacing.compressed = false
        add(buffer, to: part(piece))
    }

    /// A part that wasn't streamed, complete.
    func play(file url: URL, piece: String? = nil) {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let sound = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: sound)) != nil, sound.frameLength > 0 else { return }
        let part = part(piece)
        parts[part].ended = true
        pacing.ended(part: part, at: now)
        add(sound, to: part)
    }

    /// The end of a streamed part, with its words. (Its last sound may still follow.)
    func finish(piece key: String, text: String?) {
        let part = part(key)
        parts[part].text = text ?? parts[part].text
        parts[part].ended = true
        pacing.ended(part: part, at: now)
        carryOn()
    }

    /// Nothing more is coming: play what's held.
    func endOfReply() {
        for i in parts.indices { parts[i].ended = true }
        pacing.sent(through: parts.count - 1)
        carryOn()
    }

    /// Play whatever needn't wait any longer. (Not a part's last bit at any price: it could be a few words between two pauses.)
    func flush() { carryOn() }

    /// Paused while you start talking over it; it goes on if that wasn't you.
    func pause() {
        guard !paused else { return }
        readClock()
        paused = true
        pausedAt = now
        if node.isPlaying { node.pause() }
    }

    func resume() {
        guard paused else { return }
        paused = false
        movedAt = now
        ranOutAt = ranOutAt.map { $0 + now - pausedAt }  // your turn to talk isn't a gap in its voice
        carryOn()
    }

    /// Stop at once (you talked over it, or the call ended).
    func stop() {
        if !parts.isEmpty { lastStats = statsNow }
        watch?.cancel()
        watch = nil
        queue = []
        held = []
        parts = []
        position = 0
        end = 0
        ranOutAt = nil
        paused = false
        restarts = 0
        pacing.startOver()
        if node.engine != nil { node.stop() }  // (its clock starts at 0 again)
    }

    // MARK: - What was heard

    /// The parts of the reply in playing order, with what of them has really been played up to now (or up to `pause()`).
    var heardParts: [HeardPart] {
        readClock()
        return parts.compactMap { part in
            guard let key = part.key else { return nil }
            let complete = part.ended && part.frames > 0
            return HeardPart(piece: key, text: part.text, seconds: Double(part.heard) / rate,
                             share: complete ? Double(part.heard) / Double(part.frames) : nil,
                             whole: complete && part.heard >= part.frames)
        }
    }

    /// The words that have been heard: whole parts, then the first words of the part playing now.
    var heardText: String { heardParts.map(\.words).filter { !$0.isEmpty }.joined(separator: " ") }

    /// The part playing now, while its words haven't come yet: how much of it was heard.
    var heardUnknown: (piece: String, seconds: Double)? {
        guard let part = heardParts.last(where: { $0.seconds > 0 }), part.text == nil else { return nil }
        return (part.piece, part.seconds)
    }

    /// For the call log, about the reply being played (after `stop()`, the one before).
    var stats: String { parts.isEmpty ? lastStats : statsNow }
    private var lastStats = "nothing played"
    private var statsNow: String {
        readClock()
        return String(format: "played %.1f s; broke off %d×, paused between parts %d×, %.1f s of silence; restarted %d×",
                      Double(parts.reduce(0) { $0 + $1.heard }) / rate, pacing.breaks, pacing.pauses, pacing.silence, restarts)
    }

    // MARK: - Playing

    private var rate: Double { format?.sampleRate ?? 24_000 }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func part(_ key: String?) -> Int {
        if let i = parts.lastIndex(where: { $0.key == key }), key != nil || (i == parts.count - 1 && !parts[i].ended) { return i }
        for i in parts.indices { parts[i].decoder = nil }  // parts come one after another
        parts.append(Part(key: key))
        return parts.count - 1
    }

    private func add(_ sound: AVAudioPCMBuffer, to part: Int) {
        if format != sound.format, sound.format.channelCount == 1, !isSpeaking, parts.allSatisfy({ $0.frames == 0 }) {
            format = AVAudioFormat(standardFormatWithSampleRate: sound.format.sampleRate, channels: 1)
            engineLost = true  // connected for another kind of sound
        }
        guard let format = format ?? AVAudioFormat(standardFormatWithSampleRate: sound.format.sampleRate, channels: 1),
              let buffer = sound.format == format ? sound : Self.convert(sound, to: format) else { return }
        self.format = format
        parts[part].frames += Int(buffer.frameLength)
        held.append(Sound(part: part, buffer: buffer))
        pacing.arrived(part: part, seconds: Double(buffer.frameLength) / rate, at: now)
        carryOn()
        keepWatch()
    }

    /// Seconds of sound the player still has; below zero, how long it has had none.
    private var inHand: Double {
        guard !queue.isEmpty else { return ranOutAt.map { $0 - now } ?? 0 }
        let notYetGiven = queue.reduce(0) { $0 + ($1.start == nil ? $1.frames : 0) }
        return Double(end - position + notYetGiven) / rate
    }

    /// Hand the player what's due, and get it going (again).
    private func carryOn() {
        guard !paused else { return }
        readClock()
        let due = pacing.due(inHand: inHand, at: now)
        queue += held.prefix(due)
        held.removeFirst(due)
        guard !queue.isEmpty, engineRuns() else { return }
        for i in queue.indices where queue[i].start == nil {
            let start = max(end, position)
            queue[i].start = start
            end = start + queue[i].frames
            node.scheduleBuffer(queue[i].buffer, completionHandler: nil)
        }
        if !node.isPlaying {
            movedAt = now
            node.play()
        }
    }

    /// Where the player is, and so what has been heard. (Not from its "played" callbacks: when iOS stops the engine, they
    /// come for everything it still had.)
    private func readClock() {
        guard !paused, engine.isRunning, let time = node.lastRenderTime, let clock = node.playerTime(forNodeTime: time),
              clock.isSampleTimeValid else { return }
        if clock.sampleTime > position {
            position = Int(clock.sampleTime)
            movedAt = now
        }
        // What the player has done still has to come out of the speaker (or the headphones, over Bluetooth).
        let out = position - Int((engine.outputNode.presentationLatency + 0.03) * rate)
        for i in queue.indices {
            guard let start = queue[i].start, out > start else { break }
            let heard = max(min(out - start, queue[i].frames), queue[i].heard)
            parts[queue[i].part].heard += heard - queue[i].heard
            queue[i].heard = heard
        }
        guard !queue.isEmpty else { return }
        queue.removeAll { $0.heard >= $0.frames }
        if queue.isEmpty { ranOutAt = now - Double(position - end) / rate }
    }

    /// While there's sound: play what was held long enough, and notice the end, or that the sound went.
    private func keepWatch() {
        guard watch == nil else { return }
        watch = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self else { return }
                self.carryOn()
                if !self.isSpeaking {
                    self.watch = nil
                    self.onIdle?()
                    return
                }
            }
        }
    }
    private var watch: Task<Void, Never>?

    // MARK: - The engine

    /// iOS stops the engine when the sound goes elsewhere (headphones, a car), for a phone call, or by itself.
    private var engineLost = false
    private var startedBefore = false
    private var restarts = 0
    private var nextTry: TimeInterval = 0
    /// When the player last moved.
    private var movedAt: TimeInterval = 0
    private var resetObserver: NSObjectProtocol?
    #if os(iOS)
    private var session: (category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions)?
    #endif

    /// Starts the engine, or a new one if it stopped: that goes on with everything that hasn't been heard.
    private func engineRuns() -> Bool {
        let stuck = node.isPlaying && queue.contains { $0.start != nil } && now - movedAt > 3
        if engine.isRunning, !engineLost, !stuck { return true }
        guard now >= nextTry, let format else { return false }
        if queue.contains(where: { $0.start != nil }) { restarts += 1 }
        takeBack()
        engine.stop()
        engine = AVAudioEngine()
        node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if startedBefore { try? session.setActive(true) }  // a phone call took it
        #endif
        engine.prepare()
        do {
            try engine.start()
        } catch {
            HandsFreeLog.log.error("Streamed voice couldn't start: \(error.localizedDescription, privacy: .public)")
            nextTry = now + 2  // (during a phone call it can't, until that's over)
            return false
        }
        #if os(iOS)
        self.session = (session.category, session.mode, session.categoryOptions)
        #endif
        engineLost = false
        startedBefore = true
        return true
    }

    /// The player's sound, from where it was heard.
    private func takeBack() {
        if node.engine != nil { node.stop() }
        for i in queue.indices {
            if queue[i].heard > 0, let rest = Self.rest(of: queue[i].buffer, from: queue[i].heard) {
                queue[i].buffer = rest
                queue[i].heard = 0
            }
            queue[i].start = nil
        }
        position = 0
        end = 0
    }

    private static func rest(of buffer: AVAudioPCMBuffer, from start: Int) -> AVAudioPCMBuffer? {
        let count = Int(buffer.frameLength) - start
        guard count > 0, let rest = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(count)),
              let from = buffer.floatChannelData?[0], let to = rest.floatChannelData?[0] else { return nil }
        to.update(from: from + start, count: count)
        rest.frameLength = AVAudioFrameCount(count)
        return rest
    }

    private static func convert(_ sound: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let capacity = AVAudioFrameCount(Double(sound.frameLength) * format.sampleRate / sound.format.sampleRate) + 1024
        guard let converter = AVAudioConverter(from: sound.format, to: format),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var given = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if given { status.pointee = .endOfStream; return nil }
            given = true
            status.pointee = .haveData
            return sound
        }
        return error == nil && output.frameLength > 0 ? output : nil
    }
}
