import XCTest
import AVFoundation
import SwiftUI
@testable import Lekora

/// Voice in a private chat (docs/private-voice.md).
final class PrivateVoiceTests: XCTestCase {
    private typealias Machine = PrivateVoiceMachine

    private func on(_ start: Machine.Event) -> Machine {
        var machine = Machine()
        _ = machine.handle(start)
        _ = machine.handle(.ready)
        return machine
    }

    private func say(_ machine: inout Machine, _ text: String) -> [Machine.Effect] {
        _ = machine.handle(.talking)
        _ = machine.handle(.words(text))
        _ = machine.handle(.quiet)
        return machine.handle(.heard(text))
    }

    func testAVoiceMemoIsKeptWithItsWordsAndNothingIsSentByItself() {
        var machine = on(.record)
        XCTAssertEqual(machine.phase, .recording)
        XCTAssertEqual(machine.handle(.words("buy")), [])
        XCTAssertEqual(machine.handle(.done), [.closeTurn])
        XCTAssertEqual(machine.handle(.heard(" buy flowers ")), [.keep("buy flowers"), .hush, .release])
        XCTAssertEqual(machine.phase, .off)
        XCTAssertNil(machine.notice)
        XCTAssertEqual(machine.words, "")
    }

    func testATurnIsSentAndItsReplyReadThenItListensAgain() {
        var machine = on(.converse)
        XCTAssertEqual(machine.handle(.talking), [.openTurn])
        XCTAssertEqual(machine.handle(.quiet), [.closeTurn])
        XCTAssertEqual(machine.handle(.heard("hello")), [.send("hello")])
        XCTAssertEqual(machine.handle(.sent(true)), [])
        XCTAssertEqual(machine.phase, .waiting)
        XCTAssertEqual(machine.handle(.talking), [], "not while a reply is waited for")
        XCTAssertEqual(machine.handle(.reply(.init(id: "a", text: "Hi."))), [.speak(.init(id: "a", text: "Hi."))])
        XCTAssertEqual(machine.handle(.talking), [], "it doesn't hear itself")
        XCTAssertEqual(machine.handle(.spoke("other")), [])
        XCTAssertEqual(machine.handle(.spoke("a")), [])
        XCTAssertEqual(machine.phase, .listening)
    }

    func testNoiseAndSilenceAreNeverSent() {
        var machine = on(.converse)
        _ = machine.handle(.talking)
        XCTAssertEqual(machine.handle(.noise), [])
        XCTAssertEqual(machine.phase, .listening)
        _ = machine.handle(.talking)
        _ = machine.handle(.quiet)
        XCTAssertEqual(machine.handle(.heard("  ")), [])
        XCTAssertEqual(machine.phase, .listening)
    }

    func testWordsThatDidNotSendGoToTheMessageBox() {
        var machine = on(.converse)
        _ = say(&machine, "hello")
        XCTAssertEqual(machine.handle(.sent(false)), [.offer("hello"), .hush, .release])
        XCTAssertEqual(machine.notice, .notSent)
    }

    func testRepliesArrivingWhileYouTalkAreReadAfterwards() {
        var machine = on(.converse)
        _ = machine.handle(.talking)
        XCTAssertEqual(machine.handle(.reply(.init(id: "a", text: "A"))), [])
        _ = machine.handle(.quiet)
        _ = machine.handle(.heard("hello"))
        XCTAssertEqual(machine.handle(.sent(true)), [.speak(.init(id: "a", text: "A"))])
        _ = machine.handle(.reply(.init(id: "b", text: "B")))
        XCTAssertEqual(machine.handle(.spoke("a")), [.speak(.init(id: "b", text: "B"))])
        XCTAssertEqual(machine.handle(.skip), [.hush])
        XCTAssertEqual(machine.phase, .listening)
    }

    func testALockStopsEveryPhaseAndKeepsNothing() {
        var states: [Machine] = []
        var machine = Machine()
        _ = machine.handle(.converse); states.append(machine)
        _ = machine.handle(.ready); states.append(machine)
        _ = machine.handle(.talking); _ = machine.handle(.words("secret")); states.append(machine)
        _ = machine.handle(.quiet); states.append(machine)
        _ = machine.handle(.heard("secret")); states.append(machine)
        _ = machine.handle(.sent(true)); states.append(machine)
        _ = machine.handle(.reply(.init(id: "a", text: "secret"))); states.append(machine)
        var recording = on(.record)
        _ = recording.handle(.words("secret")); states.append(recording)
        _ = recording.handle(.done); states.append(recording)
        var reading = Machine()
        _ = reading.handle(.read(.init(id: "a", text: "secret"))); states.append(reading)
        for var state in states {
            let phase = state.phase, run = state.run
            XCTAssertEqual(state.handle(.stop(.locked)), [.hush, .release], "\(phase)")
            XCTAssertEqual(state.phase, .off)
            XCTAssertEqual(state.words, "")
            XCTAssertNil(state.notice)
            XCTAssertNotEqual(state.run, run)
            XCTAssertFalse(String(describing: state).contains("secret"), "\(phase)")
            for late: Machine.Event in [.ready, .heard("secret"), .sent(false), .reply(.init(id: "b", text: "x")), .spoke("a")] {
                XCTAssertEqual(state.handle(late), [], "\(phase) \(late)")
            }
        }
    }

    func testAnInterruptionKeepsUnsentWordsAndAUserStopDoesNot() {
        var machine = on(.record)
        _ = machine.handle(.words("half a thought"))
        var mine = machine
        XCTAssertEqual(machine.handle(.stop(.interrupted)), [.keep("half a thought"), .hush, .release])
        XCTAssertEqual(mine.handle(.stop(.user)), [.hush, .release])
        var call = on(.converse)
        _ = call.handle(.talking)
        _ = call.handle(.words("in the call"))
        XCTAssertEqual(call.handle(.stop(.interrupted)), [.offer("in the call"), .hush, .release])
    }

    func testEveryWayOfBeingOnEndsByItself() {
        var listening = on(.converse)
        XCTAssertEqual(listening.handle(.tick(Machine.quietLimit)), [.hush, .release])
        XCTAssertEqual(listening.notice, .quiet)

        var recording = on(.record)
        _ = recording.handle(.words("a"))
        XCTAssertEqual(recording.handle(.tick(Machine.quietLimit)), [], "a memo can have quiet in it")
        XCTAssertEqual(recording.handle(.tick(Machine.memoLimit)), [.closeTurn])
        XCTAssertEqual(recording.handle(.tick(Machine.decideLimit)), [.keep("a"), .hush, .release])

        var waiting = on(.converse)
        _ = say(&waiting, "hello")
        _ = waiting.handle(.sent(true))
        _ = waiting.handle(.tick(Machine.replyLimit))
        XCTAssertEqual(waiting.phase, .listening)
        XCTAssertEqual(waiting.notice, .noReply)

        var starting = Machine()
        _ = starting.handle(.converse)
        XCTAssertEqual(starting.handle(.tick(Machine.startLimit)), [.hush, .release])
    }

    func testListenReadsOneReplyAndTheSameAgainStopsIt() {
        var machine = Machine()
        let a = Machine.Reply(id: "a", text: "A"), b = Machine.Reply(id: "b", text: "B")
        XCTAssertEqual(machine.handle(.read(a)), [.speak(a)])
        XCTAssertEqual(machine.handle(.read(b)), [.hush, .speak(b)])
        XCTAssertEqual(machine.handle(.spoke("a")), [], "the one that was cut off")
        XCTAssertEqual(machine.handle(.read(b)), [.hush, .release])
        _ = machine.handle(.read(a))
        XCTAssertEqual(machine.handle(.converse), [.hush, .start])
    }

    func testOnlyApplesVoicesRead() {
        let voices = [PrivateVoiceChoice.Voice(identifier: "org.other.voice", language: "en-US"),
                      .init(identifier: "com.apple.voice.gb", language: "en-GB"),
                      .init(identifier: "com.apple.voice.us", language: "en-US")]
        func pick(_ preferred: String?, _ language: String = "en-US") -> String? {
            PrivateVoiceChoice.apple(preferred: preferred, usual: nil, language: language, from: voices)
        }
        XCTAssertEqual(pick("org.other.voice"), "com.apple.voice.us")
        XCTAssertEqual(pick("com.apple.voice.gb"), "com.apple.voice.gb")
        XCTAssertEqual(pick(nil, "en-AU"), "com.apple.voice.gb")
        XCTAssertNil(pick(nil, "fr-FR"))
    }

    // MARK: With a stand-in microphone and voice

    @MainActor
    private final class Ears: PrivateVoiceEars {
        var mayUse = true, can = true
        var listens = true
        var isRunning = false
        var words = ""
        var started = 0, stopped = 0
        var level: ((Float, TimeInterval) -> Void)?
        var sound: ((AVAudioPCMBuffer) -> Void)?
        var whilePreparing: (() -> Void)?

        func allowed() async -> Bool { mayUse }
        func prepare() async -> Bool { whilePreparing?(); return can }
        func start(onLevel: @escaping (Float, TimeInterval) -> Void) throws { level = onLevel; started += 1; isRunning = true }
        func record(_ sink: @escaping (AVAudioPCMBuffer) -> Void) { sound = sink }
        func restart() throws { isRunning = true }
        func beginTurn() {}
        func finishTurn() async -> String { words }
        func stop() { stopped += 1; isRunning = false; level = nil; sound = nil }
        func hear(_ decibels: Float, _ seconds: Double) {
            let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960)!
            buffer.frameLength = 960
            let loud = pow(10, decibels / 20) * 1.414
            for i in 0..<960 { buffer.floatChannelData![0][i] = loud * sin(Float(i) * 2 * .pi * 400 / 48_000) }
            for _ in 0..<Int((seconds / 0.02).rounded()) {
                sound?(buffer)
                level?(decibels, 0.02)
            }
        }
    }

    @MainActor
    private final class Mouth: PrivateVoiceMouth {
        var said: [String] = []
        var stops = 0
        var finish: (() -> Void)?
        func speak(id: String, text: String, settings: AgentVoiceSettings, alone: Bool,
                   finished: @escaping @MainActor () -> Void) -> Bool {
            said.append(text)
            finish = { MainActor.assumeIsolated { finished() } }
            return true
        }
        func stop() { stops += 1 }
    }

    @MainActor
    private func world() -> (PrivateVoice, Ears, Mouth, NotificationCenter) {
        AudioSessionOwner.handsFree = false
        AudioSessionOwner.appLocked = false  // nothing plays behind App Lock
        let ears = Ears(), mouth = Mouth(), center = NotificationCenter()
        return (PrivateVoice(ears: { ears }, mouth: mouth, center: center), ears, mouth, center)
    }

    @MainActor
    func testARoundTrip() async {
        let (voice, ears, mouth, _) = world()
        var sent: [String] = [], box: [String] = []
        voice.send = { sent.append($0); return true }
        voice.onText = { box.append($0) }
        voice.converse()
        XCTAssertTrue(AudioSessionOwner.handsFree)
        await voice.work?.value
        XCTAssertEqual(voice.machine.phase, .listening)
        ears.hear(-60, 1.5)
        ears.words = "what are her favourite flowers"
        ears.hear(-20, 1)
        XCTAssertEqual(voice.machine.phase, .hearing)
        ears.hear(-60, 1.5)
        await voice.work?.value   // the last words
        await voice.work?.value   // sending
        XCTAssertEqual(sent, ["what are her favourite flowers"])
        XCTAssertEqual(voice.machine.phase, .waiting)
        voice.replyArrived(id: "r", text: "Peonies.")
        XCTAssertEqual(mouth.said, ["Peonies."])
        XCTAssertFalse(ears.listens)
        ears.hear(-10, 3)
        XCTAssertEqual(voice.machine.phase, .speaking)
        mouth.finish?()
        XCTAssertEqual(voice.machine.phase, .listening)
        XCTAssertTrue(ears.listens)
        ears.hear(-60, 2)
        XCTAssertEqual(voice.machine.phase, .listening)
        voice.end()
        XCTAssertEqual(ears.stopped, 1)
        XCTAssertFalse(AudioSessionOwner.handsFree)
        XCTAssertEqual(box, [])
    }

    @MainActor
    func testAShortAnswerIsSent() async {
        let (voice, ears, _, _) = world()
        var sent: [String] = []
        voice.send = { sent.append($0); return true }
        voice.converse()
        await voice.work?.value
        ears.hear(-60, 1)
        ears.words = "yes"
        ears.hear(-20, 0.3)
        ears.hear(-60, 1.5)
        await voice.work?.value
        await voice.work?.value
        XCTAssertEqual(sent, ["yes"])
        voice.end()
    }

    @MainActor
    func testLeavingTheAppStopsItAtOnce() async {
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.protectedDataWillBecomeUnavailableNotification] {
            let (voice, ears, _, center) = world()
            var box: [String] = []
            voice.onText = { box.append($0) }
            voice.record()
            await voice.work?.value
            ears.words = "secret"
            ears.hear(-20, 1)
            center.post(name: name, object: nil)
            XCTAssertNil(voice.memo)
            XCTAssertEqual(voice.machine.phase, .off)
            XCTAssertEqual(ears.stopped, 1)
            XCTAssertEqual(box, [])
            XCTAssertFalse(AudioSessionOwner.handsFree)
        }
    }

    @MainActor
    func testALockWhileRecognitionGetsReadyNeverStartsTheMicrophone() async {
        let (voice, ears, _, _) = world()
        ears.whilePreparing = { [weak voice] in voice?.lock() }
        voice.converse()
        await voice.work?.value
        XCTAssertEqual(ears.started, 0)
        XCTAssertEqual(voice.machine.phase, .off)
        XCTAssertFalse(AudioSessionOwner.handsFree)
    }

    @MainActor
    func testALockWhileSendingDropsTheWords() async {
        let (voice, ears, _, _) = world()
        var box: [String] = []
        voice.onText = { box.append($0) }
        voice.send = { [weak voice] _ in voice?.lock(); return false }
        voice.converse()
        await voice.work?.value
        ears.hear(-60, 1.5)
        ears.words = "secret"
        ears.hear(-20, 1)
        voice.done()
        await voice.work?.value
        await voice.work?.value
        XCTAssertEqual(box, [])
        XCTAssertEqual(voice.machine.phase, .off)
    }

    @MainActor
    func testNoMicrophoneOrRecognitionSaysSoAndACallComesFirst() async {
        let (voice, ears, _, _) = world()
        ears.mayUse = false
        voice.record()
        await voice.work?.value
        XCTAssertEqual(voice.machine.notice, .noMicrophone)
        ears.mayUse = true
        ears.can = false
        voice.converse()
        await voice.work?.value
        XCTAssertEqual(voice.machine.notice, .noRecognition)
        XCTAssertEqual(ears.started, 0)
        AudioSessionOwner.handsFree = true
        voice.converse()
        XCTAssertEqual(voice.machine.notice, .busy)
        XCTAssertTrue(AudioSessionOwner.handsFree, "the call keeps the sound")
        AudioSessionOwner.handsFree = false
    }

    /// The mic, as in an ordinary chat: record, stop, hear it back, add to it, then send or throw away.
    @MainActor
    func testAMemoIsRecordedInMemoryPlayedAddedToAndHandedOver() async throws {
        let temporary = FileManager.default.temporaryDirectory
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: temporary.path))
        let (voice, ears, _, _) = world()
        var box: [String] = []
        voice.onText = { box.append($0) }
        voice.record()
        XCTAssertNil(voice.memo)
        await voice.work?.value
        XCTAssertEqual(voice.machine.phase, .recording)
        ears.hear(-20, 1)
        ears.words = "buy peonies"
        XCTAssertEqual(voice.meter.elapsed, 1, accuracy: 0.05)
        XCTAssertFalse(voice.meter.levels.isEmpty)
        voice.done()
        ears.hear(-20, 1)  // after Stop: not part of it
        await voice.work?.value
        let first = try XCTUnwrap(voice.memo)
        XCTAssertEqual(first.words, "buy peonies")
        XCTAssertEqual(first.duration, 1, accuracy: 0.01)
        XCTAssertEqual(first.rate, 24_000)
        XCTAssertEqual(first.levels.count, 20)
        XCTAssertGreaterThan(try XCTUnwrap(first.waveform.max()), 0.4)
        XCTAssertEqual(try AVAudioPlayer(data: first.wav()).duration, 1, accuracy: 0.05, "it plays from memory")
        XCTAssertFalse(String(describing: first).contains("peonies"))

        voice.player.toggle(id: "voice-draft", data: first.wav())
        XCTAssertEqual(voice.player.currentId, "voice-draft")

        voice.record()  // "+"
        XCTAssertNil(voice.player.currentId, "what was playing stops")
        await voice.work?.value
        ears.words = "and no lilies"
        ears.hear(-20, 0.5)
        voice.done()
        await voice.work?.value
        XCTAssertEqual(voice.memo?.words, "buy peonies and no lilies")
        XCTAssertEqual(try XCTUnwrap(voice.memo).duration, 1.5, accuracy: 0.01)

        XCTAssertEqual(voice.takeMemo()?.words, "buy peonies and no lilies")
        XCTAssertNil(voice.memo)
        XCTAssertEqual(box, [], "it never lands in the message box")
        XCTAssertFalse(AudioSessionOwner.handsFree)
        let made = Set(try FileManager.default.contentsOfDirectory(atPath: temporary.path)).subtracting(before)
        XCTAssertEqual(made.filter { ["m4a", "wav", "caf"].contains(($0 as NSString).pathExtension) }, [])
    }

    /// Its recording is kept with the chat, so the longest one has to fit in a private file.
    func testTheLongestMemoFitsAPrivateFileAtAnyMicrophonesRate() throws {
        for rate in [8_000.0, 16_000, 32_000, 39_999, 44_100, 48_000, 96_000, 192_000] {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
            let kept = PrivateMemo(for: format).rate
            XCTAssertLessThan((Machine.memoLimit + 5) * kept * 2, Double(PrivateClient.maxFileBytes), "\(rate)")
        }
    }

    @MainActor
    func testAMemoWithNoWordsIsNotKeptAndAnInterruptionKeepsOneThatHasThem() async throws {
        let (voice, ears, _, center) = world()
        voice.record()
        await voice.work?.value
        ears.hear(-60, 1)
        voice.done()
        await voice.work?.value
        XCTAssertNil(voice.memo)
        XCTAssertEqual(voice.machine.notice, .nothingHeard)

        voice.record()
        await voice.work?.value
        ears.words = "half a thought"
        ears.hear(-20, 1)
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertEqual(voice.memo?.words, "half a thought")
        voice.lock()
        XCTAssertNil(voice.memo, "a lock drops it")
    }

    @MainActor
    func testWhileMutedInACallNothingIsHeard() async {
        let (voice, ears, _, _) = world()
        var sent: [String] = []
        voice.send = { sent.append($0); return true }
        voice.converse()
        await voice.work?.value
        ears.hear(-60, 1.5)
        voice.toggleMute()
        XCTAssertFalse(ears.listens)
        ears.words = "not for the agent"
        ears.hear(-20, 1)
        ears.hear(-60, 1.5)
        XCTAssertEqual(voice.machine.phase, .listening)
        XCTAssertEqual(voice.level.value, 0)
        XCTAssertEqual(sent, [])
        voice.toggleMute()
        XCTAssertTrue(ears.listens)
        ears.hear(-60, 1)
        ears.hear(-20, 0.5)
        XCTAssertEqual(voice.machine.phase, .hearing)
        XCTAssertGreaterThan(voice.level.value, 0)
        voice.end()
        XCTAssertFalse(voice.muted)
    }

    @MainActor
    func testVoiceRepliesReadANewReplyButNotOverAMemo() async {
        let (voice, _, mouth, center) = world()
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        voice.speakReply(id: "0", text: "Covered.")
        XCTAssertEqual(mouth.said, [], "not while Lekora isn't in front")
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        voice.speakReply(id: "1", text: "Peonies.")
        XCTAssertEqual(mouth.said, ["Peonies."])
        voice.speakReply(id: "1", text: "Peonies.")
        XCTAssertEqual(voice.machine.speakingId, "1", "the same one again doesn't stop it")
        voice.hush()
        XCTAssertEqual(voice.machine.phase, .off)
        voice.record()
        await voice.work?.value
        voice.speakReply(id: "2", text: "Not now.")
        XCTAssertEqual(mouth.said, ["Peonies."])
        voice.end()
    }

    func testACallThatStoppedSaysWhy() {
        func shown(_ machine: Machine) -> LKCallState {
            LKCallState(phase: machine.callPhase, muted: false, connected: true, agentName: "Amber", liveVoice: true)
        }
        var quiet = on(.converse)
        _ = quiet.handle(.tick(Machine.quietLimit))
        XCTAssertEqual(shown(quiet).title, "Call Ended")
        var refused = Machine()
        _ = refused.handle(.converse)
        _ = refused.handle(.failed(.noRecognition))
        XCTAssertEqual(shown(refused).title, "Call Didn't Start")
        var speaking = on(.converse)
        _ = say(&speaking, "hello")
        XCTAssertEqual(shown(speaking).title, "Thinking")
        _ = speaking.handle(.sent(true))
        _ = speaking.handle(.reply(.init(id: "a", text: "Hi")))
        XCTAssertEqual(shown(speaking).title, "Speaking")
        XCTAssertNil(shown(speaking).words, "you can't talk over it, so it isn't offered")
    }
}
