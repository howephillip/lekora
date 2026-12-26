import XCTest
import Combine
import LiveKit
import AVFoundation
@testable import Lekora

/// Hands-free conversation (docs/voice.md §3).
final class HandsFreeTests: XCTestCase {
    /// Feeds `seconds` of a steady level in 20 ms readings; returns the events.
    private func feed(_ detector: inout SpeechDetector, level: Float, seconds: Double) -> [SpeechDetector.Event] {
        var events: [SpeechDetector.Event] = []
        for _ in 0..<Int(seconds / 0.02) {
            if let event = detector.feed(level: level, duration: 0.02) { events.append(event) }
        }
        return events
    }

    func testATurnStartsAndEndsWithTalkingAndQuiet() {
        var detector = SpeechDetector()
        XCTAssertEqual(feed(&detector, level: -60, seconds: 1), [], "a quiet room")
        XCTAssertEqual(feed(&detector, level: -25, seconds: 2), [.started])
        XCTAssertTrue(detector.talking)
        XCTAssertEqual(feed(&detector, level: -60, seconds: 0.8), [], "a short pause isn't the end")
        XCTAssertEqual(feed(&detector, level: -25, seconds: 1), [])
        XCTAssertEqual(feed(&detector, level: -60, seconds: 1.5), [.ended], "about a second of quiet ends the turn")
        XCTAssertFalse(detector.talking)
    }

    /// Only what you could see is drawn again: the microphone reports dozens of times a second.
    @MainActor
    func testTheLevelOnlyChangesWhenItShows() {
        let level = CallLevel()
        var changes = 0
        let watching = level.objectWillChange.sink { _ in changes += 1 }
        level.heard(0.5)
        level.heard(0.51)
        level.heard(0.6)
        XCTAssertEqual(level.value, 0.6)
        XCTAssertEqual(changes, 2)
        level.quiet()
        level.quiet()
        XCTAssertEqual(level.value, 0)
        XCTAssertEqual(changes, 3)
        watching.cancel()
    }

    func testCoughsAndClicksArentTurns() {
        var detector = SpeechDetector()
        _ = feed(&detector, level: -60, seconds: 1)
        XCTAssertEqual(feed(&detector, level: -20, seconds: 0.08), [], "too short to start")
        _ = feed(&detector, level: -60, seconds: 0.5)
        XCTAssertEqual(feed(&detector, level: -20, seconds: 0.2), [.started])
        XCTAssertEqual(feed(&detector, level: -60, seconds: 1.5), [], "a blip under half a second isn't sent")
        XCTAssertFalse(detector.talking)
    }

    func testANoisyRoomRaisesTheBar() {
        var detector = SpeechDetector()
        XCTAssertEqual(feed(&detector, level: -35, seconds: 6), [], "steady background noise isn't talking")
        XCTAssertFalse(detector.talking)
        XCTAssertGreaterThan(detector.threshold, -30)
        XCTAssertEqual(feed(&detector, level: -15, seconds: 0.5), [.started], "talking over it is")
    }
}


final class HandsFreeNoiseTests: XCTestCase {
    func testNoiseThatStartsLaterStopsCountingAsTalking() {
        var detector = SpeechDetector()
        var events: [SpeechDetector.Event] = []
        for _ in 0..<50 { if let e = detector.feed(level: -60, duration: 0.02) { events.append(e) } }
        for _ in 0..<4000 { if let e = detector.feed(level: -30, duration: 0.02) { events.append(e) } }  // a fan turns on, 80 s
        XCTAssertFalse(detector.talking, "it stops counting as talking (at most one turn)")
        XCTAssertGreaterThan(detector.threshold, -30, "then it's background")
        XCTAssertEqual(events.first, .started, "at first it sounded like someone talking")
    }
}


final class HandsFreeLongTurnTests: XCTestCase {
    func testALongStretchOfTalkingIsOneTurn() {
        var detector = SpeechDetector()
        var events: [SpeechDetector.Event] = []
        for _ in 0..<50 { if let e = detector.feed(level: -60, duration: 0.02) { events.append(e) } }
        // 40 s of speech: syllables with short dips between words.
        for i in 0..<2000 {
            if let e = detector.feed(level: i % 12 < 9 ? -25 : -50, duration: 0.02) { events.append(e) }
        }
        XCTAssertEqual(events, [.started], "still the same turn after 40 seconds")
        for _ in 0..<100 { if let e = detector.feed(level: -60, duration: 0.02) { events.append(e) } }
        XCTAssertEqual(events, [.started, .ended])
    }

    // MARK: - The vibe: laughs, sighs… with the words

    func testSoundsAreWovenInWhereTheyHappened() {
        let words: [(start: Double, text: String)] = [(10.0, "that's hilarious"), (13.0, "okay so anyway")]
        let woven = SoundCue.weave(words: words, sounds: [(11.6, "[laughs]"), (12.3, "[laughs]")])
        XCTAssertEqual(woven, "that's hilarious [laughs] okay so anyway", "overlapping moments of one laugh count once")
        XCTAssertEqual(SoundCue.weave(words: words, sounds: [(9.5, "[sighs]"), (15, "[laughs]")]),
                       "[sighs] that's hilarious okay so anyway [laughs]")
        XCTAssertEqual(SoundCue.weave(words: words, sounds: []), "that's hilarious okay so anyway", "nothing heard: just the words")
    }

    func testOnlyMeaningfulSoundsBecomeTags() {
        XCTAssertEqual(SoundCue.tags["laughter"]?.tag, "[laughs]")
        XCTAssertEqual(SoundCue.tags["sigh"]?.tag, "[sighs]")
        XCTAssertNil(SoundCue.tags["cough"], "a cough isn't the vibe")
        XCTAssertNil(SoundCue.tags["car_passing_by"])
    }

    func testLaughsAndShoutsNeedLessCertaintyThanSighs() {
        XCTAssertLessThan(SoundCue.tags["laughter"]!.confidence, SoundCue.tags["sigh"]!.confidence,
                          "laughing over your words scores lower than a lone sigh")
        XCTAssertLessThan(SoundCue.tags["shout"]!.confidence, SoundCue.tags["whispering"]!.confidence)
        XCTAssertEqual(SoundCue.summary(["[sighs]": 0.2, "[laughs]": 0.41]), "[laughs] 0.41, [sighs] 0.20")
    }

    func testTheRoomIsMeasuredAgainWhenTheMicrophoneChanges() {
        var detector = SpeechDetector()
        for _ in 0..<50 { _ = detector.feed(level: -60, duration: 0.02) }
        detector.remeasure()
        var events: [SpeechDetector.Event] = []
        for _ in 0..<100 { if let e = detector.feed(level: -40, duration: 0.02) { events.append(e) } }
        XCTAssertEqual(events, [], "a louder room after the change isn't talking")
    }

    func testTheAgentsOwnVoiceLeakingBackIsntYou() {
        let agent = "Sure! I booked ramen for two at seven tonight."
        XCTAssertEqual(EchoFilter.fresh(heard: "ramen for two", agent: agent), 0, "its own words")
        XCTAssertEqual(EchoFilter.fresh(heard: "uh", agent: agent), 1, "a stray sound read as a word")
        XCTAssertGreaterThanOrEqual(EchoFilter.fresh(heard: "wait, stop, make it eight", agent: agent), 2, "you talking over it")
    }

    /// During a call only the call's own players sound (owner, 2026-11-13).
    @MainActor
    func testOtherPlayersStayQuietDuringACall() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lk-beep-\(UUID().uuidString).wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        try file.write(from: buffer)
        defer { try? FileManager.default.removeItem(at: url); AudioSessionOwner.handsFree = false }

        let chat = VoicePlayer()
        let call = VoicePlayer()
        call.belongsToCall = true
        chat.play(id: "note", url: url, from: 0)  // (whether it sounds here depends on the test machine)
        AudioSessionOwner.handsFree = true
        XCTAssertFalse(chat.isPlaying, "the call starting stops it")
        chat.play(id: "note", url: url, from: 0)
        XCTAssertFalse(chat.isPlaying, "and it can't start again during the call (e.g. a note that just loaded)")
        XCTAssertNil(chat.currentId, "nothing of the note is left to resume")
        XCTAssertTrue(call.belongsToCall)
    }

    // MARK: - Calls, polished (owner, 2026-11-22)

    /// "If it recognizes something it needs to differentiate between me speaking to it or accidentally
    /// hearing a word or two."
    func testOnlyWordsMeantForTheAgentInterruptIt() {
        let agent = "There are three options. The first is the ramen place on Fifth."
        XCTAssertFalse(Interruption.isMeant(heard: "mm-hm", agent: agent))
        XCTAssertFalse(Interruption.isMeant(heard: "yeah okay", agent: agent), "acknowledgements aren't interruptions")
        XCTAssertFalse(Interruption.isMeant(heard: "the ramen place", agent: agent), "its own voice leaking back")
        XCTAssertFalse(Interruption.isMeant(heard: "uh", agent: agent), "a stray word")
        XCTAssertTrue(Interruption.isMeant(heard: "wait", agent: agent), "a stop word pauses it at once")
        XCTAssertTrue(Interruption.isMeant(heard: "hold on", agent: agent))
        XCTAssertTrue(Interruption.isMeant(heard: "what about sushi instead", agent: agent), "real words for it")
        XCTAssertFalse(Interruption.isMeant(heard: "wait", agent: "Wait a second while I check."),
                       "its own \"wait\" leaking back isn't you")
    }

    /// "If I interrupt on something it started talking about earlier, it thinks I heard the whole thing":
    /// the app knows what has actually played, and a pause holds the rest for later.
    @MainActor
    func testWhatWasHeardIsTrackedAndAPauseHoldsTheRest() async throws {
        let speaker = StreamSpeaker()
        func tone(_ seconds: Double) -> Data {
            Data((0..<Int(seconds * 24_000)).flatMap { i -> [UInt8] in
                let v = Int16(sin(Double(i) / 10) * 3000)
                return [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8)]
            })
        }
        speaker.play(pcm: tone(0.6), rate: 24_000, piece: "r#0")
        speaker.finish(piece: "r#0", text: "There are three options.")
        speaker.flush()
        speaker.play(pcm: tone(3.0), rate: 24_000, piece: "r#1")
        speaker.finish(piece: "r#1", text: "The first is the ramen place on Fifth, which is open late tonight.")
        speaker.flush()
        let started = await waitUntil(timeout: 10) { speaker.heardText.hasPrefix("There are three options.") }
        XCTAssertTrue(started, "the first part has played")
        speaker.pause()
        let heard = speaker.heardText
        XCTAssertTrue(heard.hasPrefix("There are three options."))
        XCTAssertFalse(heard.hasSuffix("tonight."), "the second part hasn't all played")
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(speaker.heardText, heard, "nothing plays while paused")
        XCTAssertTrue(speaker.isSpeaking, "the rest is held, ready to go on")
        speaker.resume()
        let finished = await waitUntil(timeout: 10) { speaker.heardText.hasSuffix("open late tonight.") }
        XCTAssertTrue(finished, "after resuming it plays to the end")
        speaker.stop()
        XCTAssertEqual(speaker.heardText, "")
    }

    /// Silence after you speak is filled by a soft sound (owner, 2026-11-22).
    func testTheThinkingSoundIsAShortQuietLoop() throws {
        let player = try AVAudioPlayer(data: ThinkingCue.sound())
        XCTAssertEqual(player.duration, 2.4, accuracy: 0.05)
    }

    /// The words heard go with the next turn only from a call.
    func testHeardTextTravelsOnlyWithCallTurns() throws {
        let call = GatewayClient.makeChatSendEnvelope(text: "which one", instanceId: "i", profileId: "p", handsFree: true,
                                                      heard: "There are three options.")
        XCTAssertEqual(call.data.heard, "There are three options.")
        let typed = GatewayClient.makeChatSendEnvelope(text: "hi", instanceId: "i", profileId: "p", heard: "x")
        XCTAssertNil(typed.data.heard)
    }

    // MARK: - Live voice engines (docs/live-calls.md)

    /// The engine is kept per agent; GPT-Live's voice reaches the phone; the microphone's sound goes out.
    @MainActor
    func testLiveEnginesAreKeptAndGptLiveSoundFlows() async throws {
        let host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        try await host.start()
        defer { host.stop() }
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        var engines = try await gateway.liveEngines(for: "default")
        XCTAssertEqual(engines.engine, "agent")
        XCTAssertEqual(engines.engines.first { $0.id == "fish-live" }?.available, false)
        engines = try await gateway.setLiveEngine("gpt-live", for: "default")
        XCTAssertEqual(engines.engine, "gpt-live", "kept until changed")
        var voice: String?
        gateway.onLiveAudio = { voice = $0 }
        let started = try await gateway.startLive("gpt-live", for: "default")
        XCTAssertEqual(started.session_id, "live_1")
        let arrived = await waitUntil { voice != nil }
        XCTAssertTrue(arrived, "its voice comes back over the same connection")
        gateway.sendLiveAudio("AAAA", profileId: "default")
        let sent = await waitUntil { host.liveAudioReceived == 1 }
        XCTAssertTrue(sent, "the microphone's sound goes out with no reply expected")
        await gateway.stopLive(for: "default")
    }

    /// Fish's ask_agent tool calls arrive as data on `agent-event`; the rest is ignored.
    @MainActor
    func testFishToolCallsAreRead() async throws {
        let events = FishRoomEvents()
        var asked: (String, String)?
        var ended: String?
        events.onToolCall = { asked = ($0, $1) }
        events.onEnded = { ended = $0 }
        let room = Room()
        let call = #"{"type":"client_tool.call","callId":"call_1","toolName":"ask_agent","params":{"request":"what's on today"},"expectsResponse":true}"#
        events.room(room, participant: nil, didReceiveData: Data(call.utf8), forTopic: "agent-event", encryptionType: .none)
        events.room(room, participant: nil, didReceiveData: Data(call.utf8), forTopic: "other", encryptionType: .none)
        events.room(room, participant: nil, didReceiveData: Data(#"{"type":"session.ended","reason":"user_hangup"}"#.utf8),
                    forTopic: "agent-event", encryptionType: .none)
        let got = await waitUntil { asked != nil && ended != nil }
        XCTAssertTrue(got)
        XCTAssertEqual(asked?.0, "call_1")
        XCTAssertEqual(asked?.1, "what's on today")
        XCTAssertEqual(ended, "user_hangup")
    }
}

/// What the call screen says, and that a card waiting for you is shown (docs/live-calls.md, "The call screen").
final class CallScreenTests: XCTestCase {
    private func state(_ phase: HandsFreeSession.Phase, muted: Bool = false, connected: Bool = true, live: Bool = false,
                       activity: String? = nil, since: Date? = nil, prompt: PromptCard? = nil, microphoneOff: Bool = false) -> LKCallState {
        LKCallState(phase: phase, muted: muted, connected: connected, agentName: "Juniper", liveVoice: live,
                    activity: activity, workingSince: since, prompt: prompt, microphoneOff: microphoneOff)
    }

    func testEveryStateHasItsOwnBigWordsAndSymbol() {
        XCTAssertEqual(state(.starting).title, "Connecting…")
        XCTAssertEqual(state(.listening).title, "Listening")
        XCTAssertEqual(state(.hearing).title, "Listening")
        XCTAssertEqual(state(.hearing).detail(), "Hearing you")
        XCTAssertEqual(state(.thinking).title, "Thinking")
        XCTAssertEqual(state(.speaking).title, "Speaking")
        XCTAssertEqual(state(.speaking).detail(), "Talk to interrupt")
        XCTAssertEqual(state(.speaking, live: true).detail(), "", "a live voice decides that itself")
        XCTAssertEqual(state(.listening, muted: true).title, "You're Muted")
        XCTAssertEqual(state(.listening, connected: false).title, "Reconnecting…")
        let symbols = [state(.starting), state(.listening), state(.thinking), state(.speaking), state(.listening, muted: true),
                       state(.listening, connected: false), state(.failed("x"))].map(\.symbol)
        XCTAssertEqual(Set(symbols).count, symbols.count, "told apart without colour")
    }

    func testMutedIsAlwaysSaid() {
        XCTAssertEqual(state(.speaking, muted: true).detail(), "You're muted", "and not 'talk to interrupt'")
        XCTAssertEqual(state(.thinking, muted: true, activity: "Searching the web…").detail(), "Searching the web…\nYou're muted")
    }

    func testALongTaskSaysWhatAndHowLong() {
        let start = Date(timeIntervalSince1970: 1_000)
        let working = state(.thinking, activity: "Searching the web…", since: start)
        XCTAssertEqual(working.title, "Working")
        XCTAssertEqual(working.detail(now: start.addingTimeInterval(4)), "Searching the web…", "not for a quick one")
        XCTAssertEqual(working.detail(now: start.addingTimeInterval(65)), "Searching the web… 1:05")
        XCTAssertEqual(state(.thinking, since: start).detail(now: start.addingTimeInterval(65)), "For 1:05")
    }

    func testWhatWentWrongIsSaidInFull() {
        let off = state(.failed("Lekora needs the microphone for calls."), microphoneOff: true)
        XCTAssertEqual(off.title, "Microphone Is Off")
        XCTAssertEqual(off.kind, .microphoneOff)
        let failed = state(.failed("GPT-Live couldn't start: no key"), connected: false)
        XCTAssertEqual(failed.title, "Call Didn't Start")
        XCTAssertEqual(failed.detail(), "GPT-Live couldn't start: no key")
        XCTAssertEqual(state(.failed("The call ended (closed).")).title, "Call Ended")
    }

    func testACardWaitingForYouComesFirstWhileTheCallGoesOn() {
        let approval = PromptCard(kind: .approval, id: "a", command: "ls", choices: ["once", "deny"])
        XCTAssertEqual(state(.listening, prompt: approval).title, "Needs your approval")
        XCTAssertEqual(state(.listening, prompt: approval).detail(), "Listening")
        XCTAssertEqual(state(.thinking, muted: true, prompt: approval).detail(), "Waiting for your answer · You're muted")
        XCTAssertEqual(state(.speaking, prompt: PromptCard(kind: .question, id: "q", question: "Which?")).title, "Has a question")
        XCTAssertEqual(state(.failed("x"), prompt: approval).kind, .failed, "nothing to answer in a call that's over")
    }

    /// The microphone is open: VoiceOver says trouble and its end, and nothing about who's talking.
    func testVoiceOverSaysOnlyTroubleAndItsEnd() {
        for phase: HandsFreeSession.Phase in [.starting, .listening, .hearing, .thinking, .speaking] {
            XCTAssertNil(state(phase).news(after: nil), "\(phase)")
        }
        XCTAssertNil(state(.listening, muted: true).news(after: nil))
        XCTAssertEqual(state(.listening, connected: false).news(after: nil), "Reconnecting…")
        XCTAssertEqual(state(.speaking, connected: false).standing, .reconnecting, "also while a reply still plays")
        let approval = PromptCard(kind: .approval, id: "a", command: "ls", choices: ["once", "deny"])
        XCTAssertEqual(state(.thinking, connected: false, prompt: approval).standing, .reconnecting, "and with a card waiting")
        XCTAssertEqual(state(.listening).news(after: .reconnecting), "Connected again")
        XCTAssertEqual(state(.failed("No key"), connected: false).news(after: nil), "Call Didn't Start. No key")
        XCTAssertEqual(state(.failed("x"), microphoneOff: true).news(after: nil),
                       "Microphone Is Off. Allow it for Lekora in Settings, then call Juniper again.")
        XCTAssertNil(state(.starting).news(after: .failed), "trying again isn't over yet")
        XCTAssertEqual(state(.listening).news(after: .failed), "The call is on")
    }

    /// With VoiceOver, Undo stays long enough to find, and it's said where it is.
    func testUndoCanBeFoundWithVoiceOver() {
        let plain = LKToast(text: "Saved")
        XCTAssertEqual(plain.spoken, "Saved")
        XCTAssertEqual(plain.stays(voiceOver: true), 5)
        let undoable = LKToast(text: "Paused", undo: {})
        XCTAssertEqual(undoable.spoken, "Paused. Undo is near the bottom of the screen.")
        XCTAssertEqual(LKToast(text: "Moved.", undo: {}).spoken, "Moved. Undo is near the bottom of the screen.")
        XCTAssertEqual(undoable.stays(voiceOver: true), 20)
        XCTAssertEqual(undoable.stays(voiceOver: false), 5)
    }
}

/// The agent's voice in a call: smooth over a bad connection, and only what was really played counts as heard
/// (docs/voice.md §3 and §4).
final class CallVoiceTests: XCTestCase {
    // MARK: - When it plays and when it waits

    /// A reply arriving over a connection and played by a pretend player: when the first sound came, and every silence after it.
    private struct PretendReply {
        var pacing = VoicePacing()
        var firstSound: Double?
        var silences: [(seconds: Double, insidePart: Bool)] = []

        /// `sounds`: when each arrives, its part and length; `ends`: when each part's end arrives.
        mutating func play(_ sounds: [(at: Double, part: Int, seconds: Double)], ends: [Int: Double] = [:], sent: Double? = nil) {
            var toCome = sounds[...]
            var held: [(part: Int, seconds: Double)] = []
            var runsOut = 0.0
            var last = -1
            for step in 0..<3_000 {
                let now = Double(step) * 0.01
                while let next = toCome.first, next.at <= now {
                    pacing.arrived(part: next.part, seconds: next.seconds, at: now)
                    held.append((next.part, next.seconds))
                    toCome.removeFirst()
                }
                for (part, at) in ends where abs(at - now) < 0.005 { pacing.ended(part: part, at: now) }
                if let sent, now >= sent { pacing.sent(through: sounds.last?.part ?? 0) }
                for sound in held.prefix(pacing.due(inHand: firstSound == nil ? 0 : runsOut - now, at: now)) {
                    if firstSound == nil {
                        firstSound = now
                    } else if now - runsOut > 0.02 {
                        silences.append((now - runsOut, sound.part == last))
                    }
                    runsOut = max(runsOut, now) + sound.seconds
                    last = sound.part
                    held.removeFirst()
                }
            }
            XCTAssertTrue(held.isEmpty, "nothing is kept back for good")
        }
    }

    /// A part's sound in pieces of 0.3 s, one every `every` seconds from `start`.
    private func pieces(_ part: Int, seconds: Double, from start: Double, every: Double) -> [(at: Double, part: Int, seconds: Double)] {
        (0..<Int((seconds / 0.3).rounded())).map { (start + Double($0) * every, part, 0.3) }
    }

    func testTheVoiceStartsWithASecondInHandAndAShortFirstSentenceAtOnce() {
        var reply = PretendReply()
        reply.play(pieces(0, seconds: 3, from: 0, every: 0.1), ends: [0: 1.0])
        XCTAssertEqual(reply.firstSound ?? 0, 0.3, accuracy: 0.02, "the fourth piece makes it more than a second")
        XCTAssertTrue(reply.silences.isEmpty)

        var short = PretendReply()
        short.play([(0, 0, 0.4)], ends: [0: 0.05])
        XCTAssertEqual(short.firstSound ?? 0, 0.05, accuracy: 0.02, "all of it is here: nothing to wait for")
    }

    func testAConnectionThatStallsMakesOnePauseBetweenSentences() {
        var reply = PretendReply()
        reply.pacing.compressed = true
        // The first sentence is here; the connection stalls for 2 s just after the second has begun.
        reply.play(pieces(0, seconds: 1.8, from: 0, every: 0.05) + pieces(1, seconds: 0.6, from: 0.9, every: 0.1)
                   + pieces(1, seconds: 3, from: 3.0, every: 0.02), ends: [0: 0.3, 1: 3.3])
        XCTAssertEqual(reply.silences.count, 1, "one pause")
        XCTAssertEqual(reply.silences.first?.insidePart, false, "after the sentence, not inside a word of the next")
    }

    func testAPartsLastBitIsntPlayedAloneBetweenTwoPauses() {
        var reply = PretendReply()
        reply.pacing.compressed = true
        // It breaks off inside the first part; 0.3 s more ends that part, and the next one follows half a second later.
        reply.play(pieces(0, seconds: 1.2, from: 0, every: 0.05) + [(3.0, 0, 0.3)] + pieces(1, seconds: 3, from: 3.3, every: 0.05),
                   ends: [0: 3.0, 1: 4.0])
        XCTAssertEqual(reply.silences.count, 1, "they're played together")
        XCTAssertEqual(reply.pacing.breaks, 1)

        var alone = PretendReply()
        alone.play(pieces(0, seconds: 1.2, from: 0, every: 0.05) + [(3.0, 0, 0.3)], ends: [0: 3.0])
        XCTAssertEqual(alone.silences.first?.seconds ?? 0, 3.0 + 0.7 - 1.35, accuracy: 0.05, "nothing follows: it's played after a moment")
    }

    func testNothingIsKeptBackWhenTheEndNeverComes() {
        var older = PretendReply()
        older.play([(0, 0, 0.3)])
        XCTAssertEqual(older.firstSound ?? 0, 1.5, accuracy: 0.02, "an older plugin doesn't say the reply is over")
        var told = PretendReply()
        told.play([(0, 0, 0.3)], sent: 0.2)
        XCTAssertEqual(told.firstSound ?? 0, 0.2, accuracy: 0.02)
    }

    func testEachTimeUncompressedSoundBreaksOffMoreIsHeld() {
        // A connection that carries three quarters of what's needed, and one endless part.
        let slow = pieces(0, seconds: 18, from: 0, every: 0.4)
        var reply = PretendReply()
        reply.play(slow)
        XCTAssertGreaterThanOrEqual(reply.silences.count, 2)
        XCTAssertLessThanOrEqual(reply.silences.count, 4, "not every 0.3 s")
        let lengths = reply.silences.map(\.seconds)
        XCTAssertGreaterThan(lengths[1], lengths[0] * 1.5, "longer each time, so rarer")
    }

    func testSoundThatPiledUpBehindAStallGoesOnAtOnce() {
        var pacing = VoicePacing()
        pacing.arrived(part: 0, seconds: 1.2, at: 0)
        XCTAssertEqual(pacing.due(inHand: 0, at: 0), 1)
        pacing.arrived(part: 0, seconds: 0.3, at: 1.19)
        XCTAssertEqual(pacing.due(inHand: 0.01, at: 1.19), 1, "just in time isn't running dry")
        XCTAssertEqual(pacing.breaks, 0)
        // Then nothing until 2.5, and all of it together.
        for _ in 0..<3 {
            pacing.arrived(part: 0, seconds: 0.3, at: 2.5)
            XCTAssertEqual(pacing.due(inHand: -1.01, at: 2.5), 0)
        }
        pacing.arrived(part: 0, seconds: 0.3, at: 2.5)
        XCTAssertEqual(pacing.due(inHand: -1.01, at: 2.5), 4)
        XCTAssertEqual(pacing.breaks, 1)
        XCTAssertEqual(pacing.silence, 1.01, accuracy: 0.001)
    }

    func testAfterTroubleTheNextReplyOfTheCallHoldsMore() {
        var pacing = VoicePacing()
        pacing.arrived(part: 0, seconds: 1.2, at: 0)
        XCTAssertEqual(pacing.due(inHand: 0, at: 0), 1)
        pacing.arrived(part: 0, seconds: 0.3, at: 3)
        XCTAssertEqual(pacing.due(inHand: -1.8, at: 3), 0)
        pacing.startOver()
        XCTAssertEqual(pacing.breaks, 0)
        pacing.arrived(part: 0, seconds: 1.2, at: 10)
        XCTAssertEqual(pacing.due(inHand: 0, at: 10), 0)
        pacing.arrived(part: 0, seconds: 0.9, at: 10.1)
        XCTAssertEqual(pacing.due(inHand: 0, at: 10.1), 2)
    }

    // MARK: - Compressed sound

    /// 0.1 s of quiet, then 0.3 s of a 440 Hz tone, as the plugin sends it: 20 ms Opus packets, each after its length.
    private static let tone = Data(base64Encoded: """
        AAhIC+TBNuzFgAAJSAfJcifhROpQAAhIB8l5yMlXwAAISAfJecjJV8AACEgHyXnIyVfAACpIraN5M5WDBwLtWMt9PLcShRCPkiNzl9ZrOtnvovqP
        lVW779nZKxQ0ePAAMEimLXphwx20Yveq8/nKkBUfuQ1QaucIMamEP8OOzpUcoDufuILr8qxvQig+KRJmdAAvSKUbOXhciDBE8MuxrUPz9sIHXfrj
        I/FTJhFESqYkdO5EzROL4QEwVFUrL2XhdNgANUilGzl4XIhZUFHpIMJeMhRMedWe67ydYf1b/s/oTDZEwf6NnAwX091VUyG/gs6RvKGqZPXQAChI
        pYI/9K/fvbjdtTg0U7R0EEqb5RBg+rLVqOO++qdg0P0SmUr5u1DsAC1IpmOnENYeVZFQZWE0IEtm5LGq28XRli4LB4DPhymde/vrEDUCFpJ1oF8A
        foAANEimY5e8F78/iVkAohdqdj7olplFK6BYCLUB3/TLBZAwBxVYUl+xuX/FiqiBVz7G6RIJgYAAMEimY5l4XIfs3Rh8C3DyrssvEhK3Psn9YvzJ
        cAqTBNB9zcHVf+mXpwB84Hpc3iPAQAAvSKZjmXhciC5trKHZVSmcRpoKJYlF9HfScnuh+tmW/vrLcW8cXr7kjoSSrhnM0KQAMEimyn5zpk4QJmZ7
        ARSlwsB0CFDZmyFJXWW8JJPLSK+fk2Xlg3whBoi9QGq/A3FObgAzSKfbqE5qUbbhvND3DbUaNuJVj2++vyYLf33C7HqFypIlRawLIBvDrakQA7wp
        arw4NSYgACtIp9uWAN2M9gkWMbJtrU2pGmo2qAEN6ECYK+ayyyVtiyGore4td8j6QQ90AC5Ip9uWAN2UgqP5S1acV1Ld6nHzA8vr0JbDSEi2+wGC
        w+AxujZSFUlT5fPYn/mIACpIp9uWAN2U2WkLOtC18peLgIPMWZ35F1LE5/mtVvRJR/xAXlgmS83TbmAAK0ioY8/5eTcQyvlaTeqLE5HyqZ2OEtas
        oZyFysbbl705o5LKM0wRrzLKTeIAFUgGbfdgh+DrXwUoLXeuYPi2huecZA==
        """, options: .ignoreUnknownCharacters)!
    /// What Opus adds before the sound, in samples at 24 kHz.
    private static let toneSkip = 156

    private func samples(_ buffer: AVAudioPCMBuffer?) -> [Float] {
        guard let buffer, let data = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
    }

    private func framed(_ packets: some Sequence<Data>) -> Data {
        packets.reduce(into: Data()) { $0.append(contentsOf: [UInt8($1.count >> 8), UInt8($1.count & 255)] + $1) }
    }

    func testCompressedVoiceSoundsAsItWasMade() throws {
        let decoder = try XCTUnwrap(CallVoiceDecoder(rate: 24_000, skip: Self.toneSkip))
        let sound = samples(decoder.decode(Self.tone))
        let packets = CallVoiceDecoder.packets(in: Self.tone)
        XCTAssertEqual(sound.count, packets.count * 480 - Self.toneSkip)
        let start = try XCTUnwrap(sound.firstIndex { abs($0) > 0.1 })
        XCTAssertEqual(Double(start) / 24_000, 0.1, accuracy: 0.003, "it starts where it did")
        let middle = sound[4_800..<7_200]
        let crossings = zip(middle, middle.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        XCTAssertEqual(Double(crossings) / 2 / 0.1, 440, accuracy: 12)

        // The same in pieces, as it arrives.
        let again = try XCTUnwrap(CallVoiceDecoder(rate: 24_000, skip: Self.toneSkip))
        let inPieces = stride(from: 0, to: packets.count, by: 5).flatMap { i in
            samples(again.decode(framed(packets[i..<min(i + 5, packets.count)])))
        }
        XCTAssertEqual(inPieces, sound, "no seams between them")
    }

    func testDamagedSoundIsLeftOut() throws {
        let whole = samples(CallVoiceDecoder(rate: 24_000)?.decode(Self.tone)).count
        let cut = samples(CallVoiceDecoder(rate: 24_000)?.decode(Self.tone.dropLast(5))).count
        XCTAssertEqual(cut, whole - 480, "only the packet that was cut short is missing")
        let decoder = try XCTUnwrap(CallVoiceDecoder(rate: 24_000))
        XCTAssertNil(decoder.decode(Data()))
        XCTAssertNil(decoder.decode(Data([0])))
        XCTAssertNil(decoder.decode(Data([0, 0, 0, 0])))
        XCTAssertNil(decoder.decode(Data([255, 255, 1, 2, 3])))
        var seed: UInt32 = 7
        func random() -> UInt8 {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return UInt8(seed >> 24)
        }
        for _ in 0..<300 { _ = decoder.decode(Data((0..<Int(random())).map { _ in random() })) }
        for _ in 0..<100 {
            var damaged = Self.tone
            for _ in 0..<5 { damaged[Int(random()) * damaged.count / 256] = random() }
            _ = decoder.decode(damaged)
        }
        XCTAssertGreaterThan(samples(decoder.decode(Self.tone)).count, whole - 480, "and it still works after all that")
        XCTAssertNil(CallVoiceDecoder(rate: 0))
    }

    // MARK: - What was heard

    func testOnlyWholeWordsThatWereSaidCount() {
        let text = "There are three options."
        XCTAssertEqual(HeardPart.opening(of: text, share: 0), "")
        XCTAssertEqual(HeardPart.opening(of: text, share: 0.2), "", "in the middle of the first word")
        XCTAssertEqual(HeardPart.opening(of: text, share: 0.5), "There are")
        XCTAssertEqual(HeardPart.opening(of: text, share: 0.99), "There are three")
        XCTAssertEqual(HeardPart.opening(of: "I extraordinarily agree", share: 0.5), "I", "a long word takes longer to say")

        XCTAssertEqual(HeardPart(piece: "r#0", text: text, seconds: 2, share: 1, whole: true).words, text)
        XCTAssertEqual(HeardPart(piece: "r#0", text: nil, seconds: 2, share: nil, whole: false).words, "", "its words aren't known yet")
        XCTAssertEqual(HeardPart(piece: "r#1", text: text, seconds: 0, share: 0, whole: false).words, "")
    }

    private func quietPCM(_ seconds: Double) -> Data { Data(count: Int(seconds * 24_000) * 2) }

    /// The words of a part come with its last sound: until then it's known how long you listened, and to what.
    @MainActor
    func testAPartWithoutItsWordsYetSaysHowMuchWasHeard() async throws {
        let speaker = StreamSpeaker()
        XCTAssertNil(speaker.heardUnknown)
        speaker.play(pcm: quietPCM(2), rate: 24_000, piece: "r#0")
        let heardSome = await waitUntil(timeout: 10) { (speaker.heardUnknown?.seconds ?? 0) > 0.4 }
        XCTAssertTrue(heardSome, "also inside a piece that's still playing")
        speaker.pause()
        let paused = try XCTUnwrap(speaker.heardUnknown)
        XCTAssertEqual(paused.piece, "r#0")
        XCTAssertLessThan(paused.seconds, 1.5)
        XCTAssertEqual(speaker.heardText, "")
        XCTAssertNil(speaker.heardParts.first?.share, "its full length isn't known")

        // What arrives in the pause is kept, and nothing more counts as heard.
        speaker.play(pcm: quietPCM(1), rate: 24_000, piece: "r#0")
        speaker.finish(piece: "r#0", text: "one two three four five six seven eight nine ten")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(speaker.heardUnknown, "now its words are here")
        let part = try XCTUnwrap(speaker.heardParts.first)
        XCTAssertEqual(part.seconds, paused.seconds)
        XCTAssertEqual(try XCTUnwrap(part.share), paused.seconds / 3, accuracy: 0.001)
        XCTAssertTrue(speaker.heardText.isEmpty || speaker.heardText.hasPrefix("one"))
        XCTAssertFalse(speaker.heardText.contains("six"))

        var idle = false
        speaker.onIdle = { idle = true }
        speaker.resume()
        let finished = await waitUntil(timeout: 10) { idle }
        XCTAssertTrue(finished)
        XCTAssertEqual(speaker.heardParts, [HeardPart(piece: "r#0", text: "one two three four five six seven eight nine ten",
                                                      seconds: 3, share: 1, whole: true)])
        XCTAssertFalse(speaker.isSpeaking)
        speaker.stop()
        XCTAssertTrue(speaker.stats.hasPrefix("played 3.0 s; broke off 0×"), "still there for the call log: \(speaker.stats)")
    }

    @MainActor
    func testCompressedPartsAndFilesPlayInTurn() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lk-part-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let speaker = StreamSpeaker()
        speaker.play(opus: framed(CallVoiceDecoder.packets(in: Self.tone).prefix(5)), rate: 24_000, skip: Self.toneSkip, piece: "r#0")
        speaker.finish(piece: "r#0", text: "Hm.")
        speaker.play(file: url, piece: "r#1")
        speaker.play(pcm: quietPCM(0.2), rate: 24_000, piece: "r#2")
        XCTAssertTrue(speaker.isSpeaking)
        speaker.endOfReply()
        let finished = await waitUntil(timeout: 10) { !speaker.isSpeaking }
        XCTAssertTrue(finished, "the last bit isn't kept back once the reply is over")
        XCTAssertEqual(speaker.heardParts.map(\.piece), ["r#0", "r#1", "r#2"])
        XCTAssertEqual(speaker.heardParts.map(\.whole), [true, true, true])
        XCTAssertEqual(speaker.heardParts[0].seconds, 0.1 - Double(Self.toneSkip) / 24_000, accuracy: 0.001)
        XCTAssertEqual(speaker.heardParts[1].seconds, 0.5, accuracy: 0.02)
        XCTAssertEqual(speaker.heardText, "Hm.", "the others' words weren't given")
        speaker.stop()
    }

    /// iOS can take the sound away (a phone call, headphones, its audio starting afresh): the rest of the reply isn't lost.
    @MainActor
    func testTheReplyGoesOnAfterTheSoundWasTakenAway() async throws {
        let speaker = StreamSpeaker()
        speaker.play(pcm: quietPCM(2), rate: 24_000, piece: "r#0")
        speaker.finish(piece: "r#0", text: "one two three four")
        let started = await waitUntil(timeout: 10) { (speaker.heardParts.first?.seconds ?? 0) > 0.5 }
        XCTAssertTrue(started)
        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        let soon = speaker.heardParts.first?.seconds ?? 0
        XCTAssertLessThan(soon, 1.5, "what was still to come doesn't count as heard")
        let finished = await waitUntil(timeout: 10) { !speaker.isSpeaking }
        XCTAssertTrue(finished)
        XCTAssertEqual(speaker.heardText, "one two three four")
        XCTAssertTrue(speaker.stats.hasSuffix("restarted 1×"), speaker.stats)
        speaker.stop()
    }
}
