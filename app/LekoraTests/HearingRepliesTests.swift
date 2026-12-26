import XCTest
import AVFoundation
@testable import Lekora

/// Hearing replies (docs/voice.md §2).
@MainActor
final class HearingRepliesTests: XCTestCase {
    func testSentencesAreSpokenAsTheyArrive() {
        var spoken = 0
        var said: [String] = []
        func feed(_ text: String, final: Bool = false) {
            let next = SpeechText.nextChunks(in: text, after: spoken, final: final)
            said += next.chunks
            spoken = next.spoken
        }
        feed("Sure! I booked")
        XCTAssertEqual(said, ["Sure!"], "a finished sentence goes straight away")
        feed("Sure! I booked ramen for two at 7")
        XCTAssertEqual(said, ["Sure!"], "the second isn't finished yet")
        feed("Sure! I booked ramen for two at 7. See you")
        XCTAssertEqual(said, ["Sure!", "I booked ramen for two at 7."])
        feed("Sure! I booked ramen for two at 7. See you there", final: true)
        XCTAssertEqual(said.last, "See you there", "the rest once the reply is done")
        feed("Sure! I booked ramen for two at 7. See you there", final: true)
        XCTAssertEqual(said.count, 3, "nothing twice")
    }

    func testCodeAndMarkdownAreCleaned() {
        XCTAssertEqual(SpeechText.clean("**Bold** and `code`, [the site](https://x.com)"), "Bold and code, the site")
        XCTAssertEqual(SpeechText.clean("## Plan\n- one\n- two"), "Plan one two")
        XCTAssertEqual(SpeechText.clean("Run this:\n```\nls -la. rm x\n```\nDone."), "Run this: Done.")
        let chunks = SpeechText.nextChunks(in: "Look:\n```\na. b. c\n", after: 0, final: false).chunks
        XCTAssertEqual(chunks, ["Look:"], "an open code block isn't split into sentences")
    }

    func testSpokenRepliesDecodeAndCache() throws {
        let json = #"{"seq":9,"role":"assistant","text":"Hi there.","spoken":[{"file_id":"f","name":"Voice reply part 1.mp3","mime":"audio/mpeg","size":3,"kind":"audio"}]}"#
        let message = try JSONDecoder().decode(ChatMessageData.self, from: Data(json.utf8))
        var timeline = ChatTimeline()
        timeline.applyIncoming(seq: 9, profileId: "default", role: "assistant", text: message.text, spoken: message.spoken)
        let cached = try JSONDecoder().decode(ChatEntry.self, from: JSONEncoder().encode(try XCTUnwrap(timeline.entries.first)))
        XCTAssertEqual(cached.spoken?.first?.file_id, "f")
        XCTAssertEqual(cached.text, "Hi there.", "the text stays: it's the transcript")
        XCTAssertEqual(LKVoiceNames.provider("fish_audio"), "Fish Audio", "custom voices get a tidy name")
    }

    func testOlderSettingsAndVoiceRepliesDecode() throws {
        let old = try JSONDecoder().decode(AgentVoiceSettings.self, from: Data(#"{"speak":"always","engine":"iphone","rate":0.5}"#.utf8))
        XCTAssertEqual(old.style, "tts", "hosts from before voice styles")
        XCTAssertEqual(old.style_source, "hermes")
        XCTAssertEqual(old.fillers, 1)
        let preset = try JSONDecoder().decode(AgentVoiceSettings.self, from: Data(
            #"{"speak":"always","style":"personality","style_source":"preset","style_preset":"hype","fillers":2,"pauses":0,"pace":2}"#.utf8))
        XCTAssertEqual(preset.style_preset, "hype")
        XCTAssertEqual(preset.pace, 2)
        let json = #"{"seq":3,"role":"assistant","text":"Hi.","voicing":"personality","voice_key":"reply-1","voice_problem":"no ffmpeg"}"#
        let message = try JSONDecoder().decode(ChatMessageData.self, from: Data(json.utf8))
        var timeline = ChatTimeline()
        timeline.applyIncoming(seq: 3, profileId: "default", role: "assistant", text: message.text,
                               voicing: message.voicing, voiceProblem: message.voice_problem, voiceKey: message.voice_key)
        let entry = try XCTUnwrap(timeline.entries.first)
        XCTAssertEqual(entry.voicing, "personality")
        XCTAssertEqual(entry.voiceKey, "reply-1")
        XCTAssertEqual(entry.voiceProblem, "no ffmpeg")
        let said = try JSONDecoder().decode(ChatMessageData.self, from: Data(
            #"{"seq":4,"role":"assistant","text":"Newton's first law.","voicing":"personality","spoken_text":"So, uh, Newton's first law… [laughs]"}"#.utf8))
        timeline.applyIncoming(seq: 4, profileId: "default", role: "assistant", text: said.text,
                               voicing: said.voicing, spokenText: said.spoken_text)
        XCTAssertEqual(timeline.entries.last?.spokenText, "So, uh, Newton's first law… [laughs]", "what you hear")
        XCTAssertEqual(timeline.entries.last?.text, "Newton's first law.", "what was written")
    }

    func testRates() {
        XCTAssertEqual(ReplySpeaker.rate(0.5), AVSpeechUtteranceDefaultSpeechRate)
        XCTAssertLessThan(ReplySpeaker.rate(0.2), ReplySpeaker.rate(0.5))
        XCTAssertGreaterThan(ReplySpeaker.rate(0.8), ReplySpeaker.rate(0.5))
    }

    func testSettingsLoadSaveAndFollowOtherPhones() async throws {
        let host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        host.history = [(1, "assistant", "Ramen at 7?", "default")]
        try await host.start()
        defer { host.stop() }
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        gateway.fileCacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("lk-hear-\(UUID().uuidString)")
        await gateway.resumeSavedSession()

        await gateway.loadVoiceSettings(for: "default")
        XCTAssertEqual(gateway.voiceSettings["default"], .standard)
        XCTAssertEqual(gateway.hermesVoice["default"]?.available, true)

        try await gateway.setVoiceSettings(AgentVoiceSettings(speak: "always", voice: "com.apple.voice.premium.en-US.Zoe", rate: 0.6),
                                           for: "default")
        XCTAssertEqual(host.voiceSettings["speak"] as? String, "always", "saved on the instance")
        XCTAssertEqual(gateway.voiceSettings["default"]?.voice, "com.apple.voice.premium.en-US.Zoe")

        host.changeVoiceElsewhere(["speak": "voice_notes", "engine": "hermes", "rate": 0.5], profile: "default")
        let followed = await waitUntil { gateway.voiceSettings["default"]?.speak == "voice_notes" }
        XCTAssertTrue(followed)

        let urls = try await gateway.hermesSpeech(for: 1, in: "default")
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(urls.first)), Data("ID3 speech 1".utf8))

        // Voice mode: parts of a reply arrive while it's spoken, then the saved reply carries them.
        let part = host.storeFile(Data("ID3 part".utf8), name: "Voice reply part 1.mp3", mime: "audio/mpeg")
        host.sendVoiceSegment(messageId: "live-1", index: 0, file: part, profile: "default")
        let live = await waitUntil { gateway.liveSpeech["live-1"]?.count == 1 }
        XCTAssertTrue(live)
        host.sendVoiceSegment(messageId: "live-1", index: 0, file: part, profile: "default")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(gateway.liveSpeech["live-1"]?.count, 1, "the same part only once")

        // A small part comes with its segment: on the phone before it's asked for (no fetch).
        let small = host.storeFile(Data("ID3 small".utf8), name: "Voice reply part 1.mp3", mime: "audio/mpeg")
        host.sendVoiceSegment(messageId: "live-3", index: 0, file: small, profile: "default", inline: Data("ID3 small".utf8))
        let came = await waitUntil { gateway.liveSpeech["live-3"]?.count == 1 }
        XCTAssertTrue(came)
        let here = try XCTUnwrap(gateway.liveSpeech["live-3"]?.first.flatMap { gateway.cachedFileURL($0) })
        XCTAssertEqual(try Data(contentsOf: here), Data("ID3 small".utf8))

        var always = gateway.voiceSettings["default"] ?? .standard
        always.speak = "always"
        try await gateway.setVoiceSettings(always, for: "default")
        XCTAssertEqual(host.voiceSettings["speak"] as? String, "always")

        // The instance says a reply is a voice note before any audio; then why it can't play.
        host.sendVoiceReply(messageId: "live-2", style: "personality", profile: "default")
        let told = await waitUntil { gateway.voiceReplies["live-2"]?.style == "personality" }
        XCTAssertTrue(told)
        host.sendVoiceReply(messageId: "live-2", style: "personality", problem: "iPhone can't play OGG", profile: "default")
        let problem = await waitUntil { gateway.voiceReplies["live-2"]?.problem != nil }
        XCTAssertTrue(problem)

        // Tools in Lekora chats.
        var tools = try await gateway.agentTools(for: "default")
        XCTAssertEqual(tools.toolsets.first { $0.key == "kanban" }?.enabled, false)
        XCTAssertEqual(tools.elsewhere?["telegram"], ["file", "kanban", "web"])
        XCTAssertEqual(tools.lekora_skill, "on", "Lekora's own tools, through its skill (docs/agent-command.md)")
        tools = try await gateway.setAgentTools(["kanban": true], for: "default")
        XCTAssertEqual(tools.toolsets.first { $0.key == "kanban" }?.enabled, true)
    }

    /// Tools in plain words, by what they're for (docs/agent-tools.md).
    func testToolsInPlainWords() {
        func set(_ key: String, _ label: String, _ on: Bool, _ words: String? = "") -> AgentToolset {
            AgentToolset(key: key, label: label, description: words, enabled: on)
        }
        let sets = [set("web", "🔍 Web Search & Scraping", true, "web_search, web_extract"), set("terminal", "💻 Terminal & Processes", false),
                    set("file", "📁 File Operations", true), set("weather", "🔌 Weather", false, "Forecasts")]
        let groups = AgentToolsList.groups(sets, pending: ["terminal": true])
        XCTAssertEqual(groups.map(\.group.rawValue), ["Find Things Out", "Use Your Hermes Instance", "More"], "no empty parts")
        XCTAssertEqual(groups[0].tools.first?.words, "Looks things up online")
        XCTAssertEqual(groups[1].tools.map(\.title), ["Terminal", "Files"], "Hermes' order")
        XCTAssertEqual(groups[1].tools.map(\.on), [true, true], "switched just now: shown straight away")
        XCTAssertEqual(groups[2].tools.first?.title, "Weather", "a plugin's own tools keep Hermes' words")
        XCTAssertEqual(groups[2].tools.first?.words, "Forecasts")
        XCTAssertEqual(AgentToolsList.withoutEmoji("X (Twitter) Search"), "X (Twitter) Search")
        XCTAssertEqual(AgentToolsList.withoutEmoji("🖱️  Computer Use"), "Computer Use")
    }

    /// "Same as Telegram", and Undo.
    func testCopyingAnotherAppsTools() {
        let sets = [("web", true), ("file", false), ("kanban", false), ("tts", true)].map {
            AgentToolset(key: $0.0, label: $0.0, description: nil, enabled: $0.1)
        }
        let changes = AgentToolsList.changes(toMatch: ["file", "kanban", "web", "not_here"], from: sets)
        XCTAssertEqual(changes, ["file": true, "kanban": true, "tts": false], "only what differs, only tools it has")
        let after = sets.map { AgentToolset(key: $0.key, label: $0.label, description: nil, enabled: changes[$0.key] ?? $0.enabled) }
        XCTAssertTrue(AgentToolsList.changes(toMatch: ["file", "kanban", "web"], from: after).isEmpty)
        let undo = changes.mapValues { !$0 }
        XCTAssertEqual(after.map { undo[$0.key] ?? $0.enabled }, sets.map(\.enabled), "Undo puts it back")
        XCTAssertEqual(["telegram", "cli", "api_server", "whatsapp", "home_assistant"].map(AgentToolsList.appName),
                       ["Telegram", "Terminal", "Other Hermes Apps", "WhatsApp", "Home Assistant"])
    }

    /// Discord's own tools and Listen can't be switched here: not shown, counted or compared.
    func testToolsThatArentSwitchesHere() {
        let sets = [("web", true), ("stt", true), ("discord", false), ("discord_admin", false), ("kanban", false)].map {
            AgentToolset(key: $0.0, label: $0.0, description: nil, enabled: $0.1)
        }
        let shown = AgentToolsList.switches(sets)
        XCTAssertEqual(shown.map(\.key), ["web", "kanban"])
        XCTAssertTrue(AgentToolsList.changes(toMatch: ["web", "discord", "discord_admin"], from: shown).isEmpty, "the same as Discord")
    }

    /// Hermes did only part of it: Undo is for that part, and the rest is named as on the page.
    func testAPartlyAppliedCopy() {
        let changes = ["web": false, "kanban": true, "weather": true]
        let now = [("web", "🔍 Web Search & Scraping", false), ("file", "📁 File Operations", true), ("kanban", "📋 Kanban", false),
                   ("weather", "🔌 Weather", false)].map { AgentToolset(key: $0.0, label: $0.1, description: nil, enabled: $0.2) }
        let (done, left) = AgentToolsList.outcome(changes, now: now)
        XCTAssertEqual(done, ["web": false])
        XCTAssertEqual(left, ["Board", "Weather"])
        XCTAssertEqual(AgentToolsList.leftWords(left), "Hermes didn't change Board and Weather.")
        XCTAssertEqual(AgentToolsList.leftWords(["Board"]), "Hermes didn't change Board.")
        XCTAssertEqual(AgentToolsList.leftWords(["Board", "Files", "Skills", "Speak", "Browser"]), "Hermes didn't change Board, Files and 3 more.")
    }

    /// Direct voice (docs/voice.md §4): settings, a sample, and streamed sound.
    @MainActor
    func testDirectVoiceSettingsSampleAndStream() async throws {
        let host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        try await host.start()
        defer { host.stop() }
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        gateway.fileCacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("lk-direct-\(UUID().uuidString)")
        await gateway.resumeSavedSession()

        var info = try await gateway.directVoice(for: "default")
        XCTAssertEqual(info.settings.source, "auto")
        XCTAssertEqual(info.keys["fish"], "FISH_API_KEY", "the instance's own key is found")
        var settings = info.settings
        settings.source = "fish"
        settings.fish.voice_id = "956470ee"
        info = try await gateway.setDirectVoice(settings, key: ("elevenlabs", "sk-typed"), for: "default")
        XCTAssertEqual(info.settings.fish.voice_id, "956470ee")
        XCTAssertEqual(info.keys["elevenlabs"], "app", "saved on the instance; never shown again")

        let sample = try await gateway.testDirectVoice(for: "default")
        XCTAssertEqual(try Data(contentsOf: sample), Data("RIFF sample".utf8))

        var heard: [VoiceStreamData] = []
        gateway.onVoiceStream = { heard.append($0) }
        host.sendVoiceStream(messageId: "live-9", index: 0, chunk: 0, pcm: Data([1, 0, 2, 0]), profile: "default")
        let got = await waitUntil { heard.count == 1 }
        XCTAssertTrue(got)
        XCTAssertTrue(gateway.streamingReplies.contains("live-9"))
        XCTAssertEqual(Data(base64Encoded: heard[0].data), Data([1, 0, 2, 0]))
        XCTAssertEqual(heard[0].rate, 24000)
    }
}

/// A call's protocol, and what you heard of a reply you talked over (docs/voice.md §3 and §4).
@MainActor
final class CallReplyTests: XCTestCase {
    private func connected() async throws -> (GatewayClient, FakeHost) {
        let host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        try await host.start()
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        gateway.fileCacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("lk-call-\(UUID().uuidString)")
        await gateway.resumeSavedSession()
        return (gateway, host)
    }

    private func states(_ host: FakeHost) -> [Bool] {
        host.received(type: "call.state").compactMap { ($0["data"] as? [String: Any])?["on"] as? Bool }
    }

    // MARK: The protocol

    func testStreamedVoiceDecodesOldAndNew() throws {
        func chunk(_ json: String) throws -> VoiceStreamData { try JSONDecoder().decode(VoiceStreamData.self, from: Data(json.utf8)) }
        let pcm = try chunk(#"{"message_id":"r","index":0,"chunk":2,"rate":24000,"data":"AQACAA==","last":true,"text":"Hi there."}"#)
        XCTAssertNil(pcm.codec, "an older plugin's sound isn't compressed")
        XCTAssertNil(pcm.end)
        XCTAssertEqual(pcm.text, "Hi there.")
        let opus = try chunk(#"{"message_id":"r","index":1,"chunk":0,"rate":24000,"data":"AAH4","codec":"opus","skip":156}"#)
        XCTAssertEqual(opus.codec, "opus")
        XCTAssertEqual(opus.skip, 156)
        let end = try chunk(#"{"message_id":"r","index":2,"end":true}"#)
        XCTAssertEqual(end.end, true)
        XCTAssertEqual(end.index, 2)
        XCTAssertEqual(end.data, "", "the end comes without sound")
    }

    func testTheInstanceIsToldWhenACallStartsEndsAndAfterEveryConnect() async throws {
        let (gateway, host) = try await connected()
        defer { host.stop() }
        let first = await waitUntil { self.states(host) == [false] }
        XCTAssertTrue(first, "connected, and not in a call")
        gateway.callStarted(in: "default")
        let on = await waitUntil { self.states(host) == [false, true] }
        XCTAssertTrue(on)
        let sent = host.received(type: "call.state").last
        XCTAssertEqual(sent?["profile_id"] as? String, "default")
        XCTAssertEqual((sent?["data"] as? [String: Any])?["codecs"] as? [String], ["opus"])

        host.dropConnections()
        _ = await waitUntil { if case .connected = gateway.state { return false } else { return true } }
        await gateway.resumeSavedSession()
        let again = await waitUntil { self.states(host) == [false, true, true] }
        XCTAssertTrue(again, "a new connection knows nothing of the call")

        gateway.callEnded(in: "default")
        let off = await waitUntil { self.states(host).last == false }
        XCTAssertTrue(off)
        gateway.callEnded(in: "default")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(states(host).count, 4, "said once")
    }

    func testAnOlderPluginNotKnowingCallsShowsNothing() async throws {
        let (gateway, host) = try await connected()
        defer { host.stop() }
        await gateway.sendMessage("Hello")
        _ = await waitUntil { gateway.timeline.entries.contains { $0.role == .agent } }
        let told = await waitUntil { !host.received(type: "call.state").isEmpty }
        XCTAssertTrue(told)
        let before = gateway.timeline.entries
        let id = try XCTUnwrap(host.received(type: "call.state").first?["id"] as? String)
        gateway.handleIncoming(Data("""
            {"v":1,"id":"\(id)","type":"error","instance_id":"\(host.instanceId)","ts":"2026-12-25T20:00:00Z",\
            "data":{"code":"INVALID_MESSAGE","reason":"Unknown message type: call.state","recoverable":true}}
            """.utf8))
        XCTAssertEqual(gateway.timeline.entries, before)
        if case .connected = gateway.state {} else { XCTFail("still connected") }
    }

    func testOnlyTheCallsOwnAgentIsHeard() async throws {
        let (gateway, host) = try await connected()
        defer { host.stop() }
        var heard: [String] = []
        gateway.onVoiceStream = { heard.append($0.message_id) }
        gateway.callStarted(in: "default")
        host.sendVoiceStream(messageId: "other", index: 0, chunk: 0, pcm: Data([1, 0]), profile: "writer")
        host.sendVoiceStream(messageId: "mine", index: 0, chunk: 0, pcm: Data([1, 0]), profile: "default")
        let came = await waitUntil { heard.contains("mine") }
        XCTAssertTrue(came)
        XCTAssertEqual(heard, ["mine"])
    }

    func testVoiceNotesAreFetchedAfterTheCall() async throws {
        let (gateway, host) = try await connected()
        defer { host.stop() }
        func file(_ name: String) throws -> ChatFile {
            let meta = host.storeFile(Data("ID3 \(name)".utf8), name: name, mime: "audio/mpeg")
            return try JSONDecoder().decode(ChatFile.self, from: JSONSerialization.data(withJSONObject: meta))
        }
        let note = try file("note.mp3"), needed = try file("needed.mp3")
        gateway.callStarted(in: "default")
        let waiting = Task { try await gateway.fileURL(for: note) }
        let own = try await gateway.fileURL(for: needed, inCall: true)
        XCTAssertEqual(try Data(contentsOf: own), Data("ID3 needed.mp3".utf8), "what the call plays comes at once")
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(gateway.cachedFileURL(note), "the chat's voice note waits: the connection is for the voice")
        gateway.callEnded(in: "default")
        let url = try await waiting.value
        XCTAssertEqual(try Data(contentsOf: url), Data("ID3 note.mp3".utf8), "and is there once the call is over")
    }

    func testWhatWasHeardGoesWithARecordedTurnToo() async throws {
        let (gateway, host) = try await connected()
        defer { host.stop() }
        let recording = FileManager.default.temporaryDirectory.appendingPathComponent("turn-\(UUID().uuidString).m4a")
        try Data("sound".utf8).write(to: recording)
        defer { try? FileManager.default.removeItem(at: recording) }
        try gateway.sendVoiceNote(at: recording, duration: 1.5, waveform: [0.5], handsFree: true, heard: "", to: "default")
        let sent = await waitUntil { !host.received(type: "chat.send").isEmpty }
        XCTAssertTrue(sent)
        XCTAssertEqual((host.received(type: "chat.send").first?["data"] as? [String: Any])?["heard"] as? String, "")
    }

    // MARK: What was heard

    private func said(_ id: String, _ text: String, seq: Int? = nil, writing: Bool = false, voiceKey: String? = nil) -> ChatEntry {
        ChatEntry(id: id, profileId: "default", role: .agent, text: text, seq: seq, status: writing ? .streaming : .sent, voiceKey: voiceKey)
    }

    private func you(_ id: String, seq: Int?) -> ChatEntry { ChatEntry(id: id, profileId: "default", role: .user, text: "Which one?", seq: seq) }

    private func whole(_ piece: String, _ text: String?, seconds: Double = 2) -> HeardPart {
        HeardPart(piece: piece, text: text, seconds: seconds, share: 1, whole: true)
    }

    private func partly(_ piece: String, _ text: String?, share: Double?, seconds: Double = 1) -> HeardPart {
        HeardPart(piece: piece, text: text, seconds: seconds, share: share, whole: false)
    }

    /// Your words went after `earlier`; what came since is in the chat after them.
    private func after(_ earlier: [ChatEntry]) -> CallReply {
        var reply = CallReply()
        reply.begin(after: earlier)
        return reply
    }

    func testAReplyPlayedToTheEndIsntCutOff() {
        var reply = after([])
        let chat = [you("u", seq: 1), said("a", "There are three options. Ramen is the best.", seq: 2)]
        let parts = [whole("a#0", "There are three options."), whole("a#1", "Ramen is the best.")]
        XCTAssertNil(reply.heard(in: chat, parts: parts), "all of it was heard")
        XCTAssertNil(reply.heard(in: [chat[0]], parts: []), "it hasn't said anything yet")
        let writing = [chat[0], said("a", "There are three options. Ramen is the best.", writing: true)]
        XCTAssertNotNil(reply.heard(in: writing, parts: parts), "it was still writing")
        reply.ended = ["a"]
        XCTAssertNil(reply.heard(in: writing, parts: parts), "the instance said that was all")
    }

    func testCuttingInTellsOnlyWhatSounded() {
        var reply = after([])
        let chat = [said("a", "There are three options. Ramen is the best. Sushi is far.", seq: 2)]
        let known = reply.heard(in: chat, parts: [whole("a#0", "There are three options."),
                                                  partly("a#1", "Ramen is the best.", share: 0.6), partly("a#2", "Sushi is far.", share: 0, seconds: 0)])
        XCTAssertEqual(known, "There are three options. Ramen is")
    }

    func testCuttingInBetweenTwoSentences() {
        var reply = after([])
        let chat = [said("a", "There are three options. Ramen is the best.", writing: true)]
        XCTAssertEqual(reply.heard(in: chat, parts: [whole("a#0", "There are three options.")]), "There are three options.",
                       "the next one hadn't come yet")
    }

    func testAReplyThatNeverSoundedIsntKnownAtAll() {
        var reply = after([])
        XCTAssertEqual(reply.heard(in: [said("a", "There are three", writing: true)], parts: []), "")
        XCTAssertEqual(reply.heard(in: [], parts: [partly("a#0", nil, share: nil, seconds: 0)]), "", "its sound came before its words")
    }

    func testAllMessagesOfTheTurnCountInOrder() {
        var reply = after([])
        let chat = [said("a", "Let me check.", seq: 2), said("b", "It is sunny today. Take a hat.", writing: true)]
        let first = whole("a#0", "Let me check.")
        XCTAssertEqual(reply.heard(in: chat, parts: [first, partly("b#0", "It is sunny today.", share: 0.6)]), "Let me check. It is")
        XCTAssertEqual(reply.heard(in: chat, parts: [first]), "Let me check.", "nothing of the second")
        XCTAssertEqual(reply.heard(in: chat, parts: [partly("a#0", "Let me check.", share: 0.3)]), "Let",
                       "cut off in the first: nothing after it was heard either")
        XCTAssertNil(reply.heard(in: [chat[0]], parts: [first]), "between them, with nothing left unheard")
    }

    func testWordsNotKnownYetAreEstimatedFromTheReply() {
        var reply = after([])
        let chat = [said("a", "Sure thing. The first place is on Fifth and it stays open late tonight.", writing: true)]
        let known = reply.heard(in: chat, parts: [whole("a#0", "Sure thing."), partly("a#1", nil, share: nil, seconds: 1.9)])
        XCTAssertEqual(known, "Sure thing. The first place is on", "1.9 seconds are about 26 characters: whole words only")
    }

    func testPartsPlayedFromFilesCountToo() {
        var reply = after([])
        let chat = [said("seq-2", "One two three four. Five six seven eight nine ten.", seq: 2, voiceKey: "reply-1")]
        let first = whole("reply-1#0", nil, seconds: 1.5)
        XCTAssertEqual(reply.heard(in: chat, parts: [first, partly("reply-1#1", nil, share: 0, seconds: 0)]), "One two three four.")
        XCTAssertEqual(reply.heard(in: chat, parts: [first, whole("reply-1#1", nil, seconds: 9)])?.hasSuffix("ten."), true,
                       "a guess never says that all of it was heard")
        reply.ended = ["reply-1"]
        XCTAssertNil(reply.heard(in: chat, parts: [first, whole("reply-1#1", nil)]))
    }

    func testTheIPhoneVoiceCountsToo() {
        var reply = after([])
        let chat = [said("a", "Let me check.", seq: 2), said("b", "It is sunny today.", seq: 3)]
        reply.readAloud = ["a", "b"]
        XCTAssertEqual(reply.heard(in: chat, parts: [], aloud: ("b", "It is")), "Let me check. It is")
        reply.finished = ["a", "b"]
        XCTAssertNil(reply.heard(in: chat, parts: []))
        reply.finished = ["a"]
        reply.readAloud = ["a"]
        XCTAssertEqual(reply.heard(in: chat, parts: []), "Let me check.", "the second hadn't begun")
    }

    func testMarkdownIsntPartOfWhatWasHeard() {
        var reply = after([])
        reply.finished = ["a"]
        let chat = [said("a", "It's **sunny**.", seq: 2), said("b", "Take a hat.", writing: true)]
        XCTAssertEqual(reply.heard(in: chat, parts: []), "It's sunny.")
    }

    // MARK: What was cut off stays quiet

    func testNothingFromBeforeYourWordsIsPlayedOrCounted() {
        let cut = said("a", "There are three options and the first", writing: true)
        var reply = after([you("u", seq: 1), cut])
        XCTAssertTrue(reply.isOld("a"), "its late sound isn't played")
        // The agent stops, and what it had written is saved after your words.
        let chat = [you("u", seq: 1), you("v", seq: 2), said("a", "There are three options and the first is", seq: 3), said("b", "Okay.", writing: true)]
        XCTAssertEqual(reply.current(in: chat).map(\.id), ["b"])
        XCTAssertEqual(reply.heard(in: chat, parts: []), "", "only the new one counts")
    }

    func testACutOffReplyThatComesBackUnderAnotherIdStaysQuiet() {
        var reply = after([said("live-1", "There are three options and the first", writing: true)])
        let chat = [you("v", seq: 2), said("seq-3", "There are three options and the first is ramen.", seq: 3), said("seq-4", "Okay.", seq: 4)]
        XCTAssertEqual(reply.current(in: chat).map(\.id), ["seq-4"], "after a new connection")
    }

    func testAReplyGoesOnUnderAnotherIdAfterANewConnection() {
        var reply = after([])
        _ = reply.current(in: [said("live-1", "There are three options.", writing: true)])
        let back = said("seq-3", "There are three options. Ramen is best.", seq: 3)
        XCTAssertEqual(reply.current(in: [back]).map(\.id), ["seq-3"])
        XCTAssertEqual(reply.key(of: back), "live-1", "so what was heard of it isn't played again")
        XCTAssertEqual(reply.heard(in: [back], parts: [whole("live-1#0", "There are three options.")]), "There are three options.")
    }

    func testTheSameShortAnswerTwiceIsHeardTwice() {
        var reply = after([])
        _ = reply.current(in: [said("live-1", "Done.", writing: true)])
        let first = said("live-1", "Done.", seq: 2)
        _ = reply.current(in: [first])
        reply.begin(after: [first])
        XCTAssertEqual(reply.current(in: [first, said("seq-4", "Done.", seq: 4)]).map(\.id), ["seq-4"])
    }

    func testAReplyOnlyAnnouncedIsLetGoWithTheOneCutOff() {
        var reply = CallReply()
        reply.begin(after: [], announced: ["reply-9"])
        XCTAssertTrue(reply.isOld("reply-9"))
        XCTAssertTrue(reply.current(in: [said("seq-5", "Late.", seq: 5, voiceKey: "reply-9")]).isEmpty)
        reply.begin(after: [])
        XCTAssertFalse(reply.isOld("reply-10"))
        reply.letGo("reply-10")
        XCTAssertTrue(reply.isOld("reply-10"))
    }

    // MARK: Talking over it

    /// Only what it has said by now can leak back: words from further on in a long reply are yours.
    func testWordsFromFurtherOnInTheReplyAreYours() {
        let text = (1...60).map { "word\($0)" }.joined(separator: " ") + " can you tell me about sushi"
        let now = EchoFilter.said(text, words: 10)
        XCTAssertTrue(now.hasPrefix("word1 "))
        XCTAssertTrue(now.hasSuffix(" word22"))
        XCTAssertTrue(Interruption.isMeant(heard: "can you tell me", agent: now), "it hasn't got there yet")
        XCTAssertFalse(Interruption.isMeant(heard: "word8 word9", agent: now), "its own voice")
        let later = EchoFilter.said(text, words: 50)
        XCTAssertFalse(Interruption.isMeant(heard: (20...45).map { "word\($0)" }.joined(separator: " "), agent: later),
                       "recognition gives back the whole phrase, also what leaked in long before the noise")
        XCTAssertEqual(EchoFilter.said("", words: 0), "")
        XCTAssertEqual(EchoFilter.said("one two", words: 30), "one two")
    }
}

/// More Voice Options (docs/voice.md): saving, the words, and the iPhone's voices in their groups.
@MainActor
final class VoiceOptionsTests: XCTestCase {
    private func connected() async throws -> (GatewayClient, FakeHost) {
        let host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        try await host.start()
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        await gateway.loadVoiceSettings(for: "default")
        return (gateway, host)
    }

    func testChangesAreSavedOneAfterAnotherAndShowAtOnce() async throws {
        let (gateway, host) = try await connected()
        defer { host.stop() }
        let changes = VoiceChanges()
        let first = Task { try await changes.make(in: gateway, for: "default") { $0.style = "personality" } }
        let second = Task { try await changes.make(in: gateway, for: "default") { $0.rate = 0.7 } }
        await Task.yield()
        await Task.yield()
        let shown = changes.shown(try XCTUnwrap(gateway.voiceSettings["default"]))
        XCTAssertEqual(shown.style, "personality")
        XCTAssertEqual(shown.rate, 0.7, "the second shows before the first is saved")
        try await first.value
        try await second.value
        XCTAssertEqual(host.voiceSettings["style"] as? String, "personality", "neither undid the other")
        XCTAssertEqual(host.voiceSettings["rate"] as? Double, 0.7)
    }

    func testAChangeThatFailsGoesBackAndTheNextOneStillWorks() async throws {
        let (gateway, host) = try await connected()
        let changes = VoiceChanges()
        try await changes.make(in: gateway, for: "default") { $0.rate = 0.6 }
        host.stop()
        _ = await waitUntil { if case .connected = gateway.state { return false } else { return true } }
        do {
            try await changes.make(in: gateway, for: "default") { $0.rate = 0.8 }
            XCTFail("nothing can be saved now")
        } catch {}
        XCTAssertEqual(changes.shown(try XCTUnwrap(gateway.voiceSettings["default"])).rate, 0.6, "it shows what's saved")
    }

    func testAPersonalityChangesOnlyItsOwnPart() {
        var saved = AgentVoiceSettings(speak: "always", engine: "hermes", rate: 0.6, style: "personality")
        saved.takePersonality(from: AgentVoiceSettings(speak: "off", style: "tts", style_source: "custom", style_instructions: "A surfer", pace: 2))
        XCTAssertEqual(saved, AgentVoiceSettings(speak: "always", engine: "hermes", rate: 0.6, style: "personality",
                                                 style_source: "custom", style_instructions: "A surfer", pace: 2))
        XCTAssertEqual(VoiceWords.personality(saved, agentName: "Juniper"), "My Own")
        XCTAssertEqual(VoiceWords.personality(AgentVoiceSettings(style_source: "preset", style_preset: "hype"), agentName: "Juniper"), "Hype")
        XCTAssertEqual(VoiceWords.personality(.standard, agentName: "Juniper"), "Juniper's Own")
    }

    func testSpeedInWords() {
        let words = stride(from: 0.2, through: 0.81, by: 0.05).map(VoiceWords.speed)
        XCTAssertEqual(words, ["Very Slow", "Very Slow", "Very Slow", "Slow", "Slow", "Slow", "Normal", "Fast", "Fast", "Fast",
                               "Very Fast", "Very Fast", "Very Fast"])
    }

    func testDirectVoiceSaysWhoseKeyAndWhatAutomaticDoes() {
        XCTAssertTrue(DirectVoiceWords.key("fish", origin: "FISH_API_KEY", agentName: "Juniper").contains("FISH_API_KEY from Juniper's"))
        XCTAssertTrue(DirectVoiceWords.key("fish", origin: "app", agentName: "Juniper").contains("you saved"))
        XCTAssertTrue(DirectVoiceWords.key("openai", origin: "", agentName: "Juniper").contains("may not need one"))
        XCTAssertEqual(DirectVoiceWords.note("auto", agentName: "Juniper", streaming: "Hermes (elevenlabs)"), "Streamed by Hermes (elevenlabs).")
        XCTAssertTrue(DirectVoiceWords.note("auto", agentName: "Juniper", streaming: nil)?.contains("a sentence at a time") == true)
        XCTAssertNil(DirectVoiceWords.note("off", agentName: "Juniper", streaming: nil))
    }

    func testVoiceOptionsSaysTheVoiceYouReallyHear() {
        let hermes = HermesVoiceInfo(available: true, provider: "elevenlabs")
        XCTAssertEqual(VoiceWords.heard(hermes, direct: nil, settings: .standard), "ElevenLabs", "until it's known")
        XCTAssertEqual(VoiceWords.heard(hermes, direct: "auto", settings: .standard), "ElevenLabs")
        XCTAssertEqual(VoiceWords.heard(hermes, direct: "fish", settings: .standard), "Fish Audio")
        XCTAssertEqual(VoiceWords.heard(nil, direct: nil, settings: .standard), "iPhone voice")
    }

    func testDirectVoiceKnowsWhatIsNotSavedYet() {
        let saved = DirectVoiceSettings(source: "fish", fish: .init(voice_id: "a", model: "s2.1-pro", speed: 1),
                                        elevenlabs: .init(voice_id: "", model_id: ""), openai: .init(base_url: "", model: "", voice: ""))
        var now = saved
        XCTAssertFalse(DirectVoiceWords.unsaved(now, saved: saved, key: ""), "nothing to ask about")
        XCTAssertTrue(DirectVoiceWords.unsaved(now, saved: saved, key: "typed"))
        now.fish.voice_id = "b"
        XCTAssertTrue(DirectVoiceWords.unsaved(now, saved: saved, key: ""))
        XCTAssertFalse(DirectVoiceWords.unsaved(nil, saved: nil, key: ""), "not loaded yet")
    }

    func testVoicesAreGroupedYoursFirstThenTheBest() {
        let voices = [LKPhoneVoice(id: "1", name: "Zoe", language: "en-US", quality: "Premium"),
                      LKPhoneVoice(id: "2", name: "Ava", language: "en-US", quality: "Premium"),
                      LKPhoneVoice(id: "3", name: "Sam", language: "en-GB"),
                      LKPhoneVoice(id: "4", name: "Anna", language: "de-DE", quality: "Enhanced"),
                      LKPhoneVoice(id: "5", name: "Me", language: "en-US", personal: true)]
        let mine = LKPhoneVoice.groups(voices, language: "en")
        XCTAssertEqual(mine.map(\.title), ["Personal Voice", "Premium", "Standard"])
        XCTAssertEqual(mine[1].voices.map(\.name), ["Ava", "Zoe"])
        XCTAssertEqual(LKPhoneVoice.groups(voices, language: nil).map(\.title), ["Personal Voice", "Premium", "Enhanced", "Standard"])
    }
}
