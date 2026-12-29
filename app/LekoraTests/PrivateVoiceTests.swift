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

    func testDictationFillsTheMessageBoxAndSendsNothing() {
        var machine = on(.dictate)
        XCTAssertEqual(machine.phase, .dictating)
        XCTAssertEqual(machine.handle(.words("buy")), [])
        XCTAssertEqual(machine.handle(.done), [.closeTurn])
        XCTAssertEqual(machine.handle(.heard(" buy flowers ")), [.offer("buy flowers"), .hush, .release])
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
        var dictating = on(.dictate)
        _ = dictating.handle(.words("secret")); states.append(dictating)
        _ = dictating.handle(.done); states.append(dictating)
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
        var machine = on(.dictate)
        _ = machine.handle(.words("half a thought"))
        var mine = machine
        XCTAssertEqual(machine.handle(.stop(.interrupted)), [.offer("half a thought"), .hush, .release])
        XCTAssertEqual(mine.handle(.stop(.user)), [.hush, .release])
    }

    func testEveryWayOfBeingOnEndsByItself() {
        var listening = on(.converse)
        XCTAssertEqual(listening.handle(.tick(Machine.quietLimit)), [.hush, .release])
        XCTAssertEqual(listening.notice, .quiet)

        var dictating = on(.dictate)
        _ = dictating.handle(.words("a"))
        XCTAssertEqual(dictating.handle(.tick(Machine.dictationQuietLimit)), [.closeTurn])
        XCTAssertEqual(dictating.handle(.tick(Machine.decideLimit)), [.offer("a"), .hush, .release])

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
        var whilePreparing: (() -> Void)?

        func allowed() async -> Bool { mayUse }
        func prepare() async -> Bool { whilePreparing?(); return can }
        func start(onLevel: @escaping (Float, TimeInterval) -> Void) throws { level = onLevel; started += 1; isRunning = true }
        func restart() throws { isRunning = true }
        func beginTurn() {}
        func finishTurn() async -> String { words }
        func stop() { stopped += 1; isRunning = false; level = nil }
        func hear(_ decibels: Float, _ seconds: Double) {
            for _ in 0..<Int(seconds / 0.02) { level?(decibels, 0.02) }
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
            voice.dictate()
            await voice.work?.value
            ears.words = "secret"
            ears.hear(-20, 1)
            center.post(name: name, object: nil)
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
        voice.dictate()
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

    @MainActor
    func testTheViewDraws() async throws {
        let folder = ProcessInfo.processInfo.environment["PVOICE_SHOTS"] ?? NSTemporaryDirectory()
        func shot(_ voice: PrivateVoice, _ name: String) throws {
            let view = VStack { PrivateVoiceBar(voice: voice) }
                .padding(16).frame(width: 390).background(LK.Canvas.page)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let data = try XCTUnwrap(renderer.uiImage?.pngData())
            try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        let (voice, ears, _, _) = world()
        try shot(voice, "off")
        voice.dictate()
        await voice.work?.value
        ears.words = "Remember that she likes peonies and hates lilies"
        ears.hear(-20, 1)
        try shot(voice, "dictating")
        voice.end()
        voice.converse()
        await voice.work?.value
        ears.hear(-60, 1.5)
        ears.hear(-20, 1)
        try shot(voice, "hearing")
        voice.end()
    }
}
