import XCTest
@testable import Lekora

@MainActor
final class AutoReconnectTests: XCTestCase {
    private var host: FakeHost!

    override func setUp() async throws {
        host = try FakeHost()
        try await host.start()
    }

    override func tearDown() async throws {
        host.stop()
        host = nil
    }

    private func savedStore(token: String? = nil, endpoints: [String]? = nil) throws -> InMemoryCredentialStore {
        let store = InMemoryCredentialStore()
        try SavedHost(
            instanceId: host.instanceId,
            instanceName: host.instanceName,
            deviceId: "dev_1",
            deviceToken: token ?? host.acceptedDeviceToken,
            endpoints: endpoints ?? [host.endpoint]
        ).save(to: store)
        return store
    }

    // MARK: - Saved credentials

    func testSavedHostRoundTrip() throws {
        let store = try savedStore()
        let loaded = try XCTUnwrap(SavedHost.load(from: store))
        XCTAssertEqual(loaded.instanceName, "Test Host")
        XCTAssertEqual(loaded.endpoints, [host.endpoint])
    }

    func testPairingFromBeforeEndpointsWereSavedCountsAsNotPaired() throws {
        let store = InMemoryCredentialStore()
        try store.save(key: "instance_id", value: "inst_old")
        try store.save(key: "device_id", value: "dev_old")
        try store.save(key: "device_token", value: "tok_old")
        XCTAssertNil(SavedHost.load(from: store))
    }

    func testEndpointOrderPutsWinnerFirstWithoutDuplicates() {
        let ordered = SavedHost.orderedEndpoints(
            preferred: URL(string: "ws://b:1"), ["ws://a:1", "ws://b:1"], ["ws://c:1", "ws://a:1"])
        XCTAssertEqual(ordered, ["ws://b:1", "ws://a:1", "ws://c:1"])
    }

    // MARK: - Launch

    func testNoSavedHostShowsSetupWizard() async {
        let gateway = GatewayClient(keychain: InMemoryCredentialStore(), requireTLS: false)
        XCTAssertNil(gateway.savedHost)
        await gateway.resumeSavedSession()
        XCTAssertEqual(gateway.state, .disconnected)
        XCTAssertTrue(host.received.isEmpty)
    }

    func testLaunchReconnectsAndRestoresHistoryFromHost() async throws {
        let gateway = GatewayClient(keychain: try savedStore(), requireTLS: false)
        XCTAssertNotNil(gateway.savedHost)

        await gateway.resumeSavedSession()

        XCTAssertEqual(gateway.state, .connected(instanceName: "Test Host", profileName: "Assistant"))
        let hello = try XCTUnwrap(host.received(type: "hello").first)
        let helloData = try XCTUnwrap(hello["data"] as? [String: Any])
        XCTAssertEqual(helloData["device_token"] as? String, host.acceptedDeviceToken)
        XCTAssertEqual(helloData["last_seq"] as? Int, 0, "fresh launch asks for the whole conversation")

        let restored = await waitUntil { gateway.timeline.entries.count == 2 }
        XCTAssertTrue(restored)
        XCTAssertEqual(gateway.timeline.entries.map(\.text), ["Hello from earlier", "Hi! Welcome back."])
        XCTAssertEqual(gateway.currentSeq, 2)
    }

    func testChatWorksAfterAutomaticReconnect() async throws {
        let gateway = GatewayClient(keychain: try savedStore(), requireTLS: false)
        await gateway.resumeSavedSession()
        _ = await waitUntil { gateway.timeline.entries.count == 2 }

        await gateway.sendMessage("Are you there?")

        let replied = await waitUntil { gateway.timeline.entries.last?.text == "assistant says: Are you there?" }
        XCTAssertTrue(replied)
        let sent = try XCTUnwrap(host.received(type: "chat.send").first)
        XCTAssertEqual(sent["instance_id"] as? String, host.instanceId)
    }

    func testReconnectAfterDropAsksOnlyForNewMessages() async throws {
        let gateway = GatewayClient(keychain: try savedStore(), requireTLS: false)
        await gateway.resumeSavedSession()
        _ = await waitUntil { gateway.timeline.entries.count == 2 }

        gateway.disconnect()
        XCTAssertNotNil(gateway.savedHost, "dropping the connection keeps the pairing")
        await gateway.resumeSavedSession()

        XCTAssertEqual(gateway.state, .connected(instanceName: "Test Host", profileName: "Assistant"))
        let secondHello = try XCTUnwrap(host.received(type: "hello").last?["data"] as? [String: Any])
        XCTAssertEqual(secondHello["last_seq"] as? Int, 2)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(gateway.timeline.entries.count, 2, "no duplicated history")
    }

    func testRepeatedResumeWhileConnectedDoesNothing() async throws {
        let gateway = GatewayClient(keychain: try savedStore(), requireTLS: false)
        await gateway.resumeSavedSession()
        await gateway.resumeSavedSession()
        XCTAssertEqual(host.received(type: "hello").count, 1)
    }

    // MARK: - Failures

    func testRevokedDeviceForgetsHostAndShowsWizard() async throws {
        let store = try savedStore(token: "tok_revoked")
        let gateway = GatewayClient(keychain: store, requireTLS: false)

        await gateway.resumeSavedSession()

        XCTAssertNil(gateway.savedHost)
        XCTAssertTrue(store.values.isEmpty, "credentials removed from the keychain")
        guard case .error(let message) = gateway.state else {
            return XCTFail("expected an explanation, got \(gateway.state)")
        }
        XCTAssertTrue(message.contains("no longer paired"))
    }

    func testUnreachableHostKeepsPairing() async throws {
        let store = try savedStore(endpoints: ["ws://127.0.0.1:1"])
        let gateway = GatewayClient(keychain: store, requireTLS: false)

        await gateway.resumeSavedSession()

        XCTAssertNotNil(gateway.savedHost)
        XCTAssertEqual(store.values["host.\(host.instanceId).device_token"], host.acceptedDeviceToken)
        guard case .error(let message) = gateway.state else {
            return XCTFail("expected an error, got \(gateway.state)")
        }
        XCTAssertTrue(message.contains("Can't reach"))
    }

    // MARK: - Pairing and forgetting

    func testPairingSavesHostForNextLaunch() async throws {
        let store = InMemoryCredentialStore()
        let gateway = GatewayClient(keychain: store, requireTLS: false)

        await gateway.pairAndConnect(pairingToken: host.validPairingToken, instanceId: host.instanceId,
                                     candidateEndpoints: [host.endpoint])

        XCTAssertEqual(gateway.state, .connected(instanceName: "Test Host", profileName: "Assistant"))
        let nextLaunch = GatewayClient(keychain: store, requireTLS: false)
        XCTAssertEqual(nextLaunch.savedHost?.deviceToken, host.acceptedDeviceToken)
        XCTAssertEqual(nextLaunch.savedHost?.endpoints.first, host.endpoint)
    }

    func testInvalidPairingCodeShowsHostReason() async {
        let store = InMemoryCredentialStore()
        let gateway = GatewayClient(keychain: store, requireTLS: false)

        await gateway.pairAndConnect(pairingToken: "used_up", instanceId: host.instanceId,
                                     candidateEndpoints: [host.endpoint])

        XCTAssertEqual(gateway.state, .error("Pairing code is invalid or already used"))
        XCTAssertNil(gateway.savedHost)
        XCTAssertTrue(store.values.isEmpty)
    }

    func testForgetHostClearsEverything() async throws {
        let store = try savedStore()
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        _ = await waitUntil { gateway.timeline.entries.count == 2 }

        let outcome = await gateway.forgetHost()

        XCTAssertEqual(outcome, .removedFromHost)
        XCTAssertTrue(host.unpaired, "the host was asked to revoke this phone")
        let unpair = try XCTUnwrap(host.received(type: "device.unpair").first?["data"] as? [String: Any])
        XCTAssertEqual(unpair["device_id"] as? String, "dev_1")
        XCTAssertEqual(unpair["device_token"] as? String, host.acceptedDeviceToken)
        XCTAssertFalse(gateway.isForgetting)
        XCTAssertEqual(gateway.state, .disconnected)
        XCTAssertNil(gateway.savedHost)
        XCTAssertTrue(store.values.isEmpty)
        XCTAssertTrue(gateway.timeline.entries.isEmpty)
        XCTAssertNil(GatewayClient(keychain: store, requireTLS: false).savedHost, "next launch shows the setup wizard")
    }

    func testForgetWhileNotConnectedStillRemovesFromHost() async throws {
        // E.g. Forget Host on the Reconnecting screen: no chat socket is open.
        let store = try savedStore()
        let gateway = GatewayClient(keychain: store, requireTLS: false)

        let outcome = await gateway.forgetHost()

        XCTAssertEqual(outcome, .removedFromHost)
        XCTAssertTrue(host.unpaired)
        XCTAssertTrue(host.received(type: "hello").isEmpty, "unpair needs no hello, so no history replay")
        XCTAssertTrue(store.values.isEmpty)
    }

    func testForgetWhenHostUnreachableForgetsLocallyAndExplains() async throws {
        let store = try savedStore(endpoints: ["ws://127.0.0.1:1"])
        let gateway = GatewayClient(keychain: store, requireTLS: false)

        let outcome = await gateway.forgetHost()

        XCTAssertEqual(outcome, .hostUnreachable)
        XCTAssertNil(gateway.savedHost)
        XCTAssertTrue(store.values.isEmpty, "the phone forgets the host anyway")
        guard case .error(let message) = gateway.state else {
            return XCTFail("expected an explanation, got \(gateway.state)")
        }
        XCTAssertTrue(message.contains("hermes lekora devices"))
    }

    func testForgetWhenAlreadyRevokedCountsAsRemoved() async throws {
        host.unpaired = true
        let gateway = GatewayClient(keychain: try savedStore(), requireTLS: false)
        let outcome = await gateway.forgetHost()
        XCTAssertEqual(outcome, .removedFromHost)
        XCTAssertEqual(gateway.state, .disconnected)
    }

    func testPairingSendsDescriptiveDeviceName() async throws {
        let gateway = GatewayClient(keychain: InMemoryCredentialStore(), requireTLS: false)
        await gateway.pairAndConnect(pairingToken: host.validPairingToken, instanceId: host.instanceId,
                                     candidateEndpoints: [host.endpoint])
        let request = try XCTUnwrap(host.received(type: "pair.request").first?["data"] as? [String: Any])
        let name = try XCTUnwrap(request["device_name"] as? String)
        XCTAssertEqual(name, DeviceName.current)
        XCTAssertTrue(name.contains(" · "), "model and OS version, e.g. iPhone19,2 · iOS 27.0.1")
    }
}

/// Offline (docs/auto-reconnect.md, "Offline").
final class OfflineTests: XCTestCase {
    @MainActor
    func testMessagesWrittenOfflineGoOutOnceConnected() async throws {
        let host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        try await host.start()
        defer { host.stop() }
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lk-offline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let gateway = GatewayClient(keychain: store, requireTLS: false, cacheStore: ChatCacheStore(directory: folder))
        XCTAssertFalse(gateway.pairingProblem, "being offline isn't a pairing problem")

        await gateway.sendMessage("written on the train")  // not connected yet
        XCTAssertEqual(gateway.queuedCount, 1)
        // Quitting the app before it goes doesn't lose it.
        let relaunched = GatewayClient(keychain: store, requireTLS: false, cacheStore: ChatCacheStore(directory: folder))
        XCTAssertEqual(relaunched.queuedCount, 1)
        XCTAssertEqual(relaunched.timeline.entries(for: "default").last?.text, "written on the train")
        relaunched.shutDown()
        XCTAssertEqual(gateway.timeline.entries(for: "default").last?.text, "written on the train",
                       "it shows in the chat straight away")
        XCTAssertEqual(gateway.timeline.entries(for: "default").last?.status, .sending)

        await gateway.resumeSavedSession()
        let sent = await waitUntil { host.received(type: "chat.send").contains { ($0["data"] as? [String: Any])?["text"] as? String == "written on the train" } }
        XCTAssertTrue(sent, "sent once the connection is back")
        let confirmed = await waitUntil { gateway.queuedCount == 0 }
        XCTAssertTrue(confirmed)
    }
}

/// Every message gets there once, or the chat says it didn't (docs/message-delivery.md).
@MainActor
final class MessageDeliveryTests: XCTestCase {
    private var host: FakeHost!
    private var store: InMemoryCredentialStore!
    private var folder: URL!
    private var clients: [GatewayClient] = []

    override func setUp() async throws {
        try await startHost(answersPings: true)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("lk-delivery-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        clients.forEach { $0.shutDown() }
        clients = []
        host.stop()
        host = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func startHost(answersPings: Bool) async throws {
        host?.stop()
        host = try FakeHost(answersPings: answersPings)
        host.profiles = [["profile_id": "atlas", "name": "Atlas", "avatar": "sparkles"],
                         ["profile_id": "coder", "name": "Coder", "avatar": "sparkles"]]
        host.history = [(1, "user", "Hello", "atlas"), (2, "assistant", "Hi!", "atlas")]
        try await host.start()
        store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["atlas", "coder"], activeProfileId: "atlas").save(to: store)
    }

    /// The app as it starts, with what earlier launches kept.
    private func launch() -> GatewayClient {
        let gateway = GatewayClient(keychain: store, requireTLS: false, cacheStore: ChatCacheStore(directory: folder))
        gateway.fileCacheRoot = folder.appendingPathComponent("files")
        gateway.minimumRetryInterval = 0
        clients.append(gateway)
        return gateway
    }

    private func connected() async -> GatewayClient {
        let gateway = launch()
        await gateway.resumeSavedSession()
        let caughtUp = await waitUntil { gateway.timeline.entries(for: "atlas").count == 2 }
        XCTAssertTrue(caughtUp)
        return gateway
    }

    private func entry(_ text: String, in gateway: GatewayClient) -> ChatEntry? {
        gateway.timeline.entries.last { $0.role == .user && $0.text == text }
    }

    private func arrived(_ text: String) -> Int { host.history.filter { $0.role == "user" && $0.text == text }.count }

    private func tempFile(_ contents: String, name: String) throws -> URL {
        let place = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let url = place.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    func testAConnectionThatDiesQuietlyIsNoticedAndTheMessageGoesAgain() async throws {
        try await startHost(answersPings: false)
        let gateway = await connected()
        gateway.confirmationWait = 0.2
        gateway.pingTimeout = 0.5
        host.isSilent = true

        await gateway.sendMessage("Are you there?")
        XCTAssertEqual(entry("Are you there?", in: gateway)?.status, .sending, "not sent until the instance says so")
        let noticed = await waitUntil { !gateway.isOnline }
        XCTAssertTrue(noticed, "an unanswered check counts as disconnected")
        XCTAssertEqual(gateway.queuedCount, 1)

        host.isSilent = false
        _ = await gateway.comesBack()
        let confirmed = await waitUntil { self.entry("Are you there?", in: gateway)?.seq != nil }
        XCTAssertTrue(confirmed)
        XCTAssertEqual(entry("Are you there?", in: gateway)?.status, .sent)
        XCTAssertEqual(arrived("Are you there?"), 1)
        XCTAssertEqual(gateway.queuedCount, 0)
    }

    func testAMessageThatArrivedIsNotSentAgain() async throws {
        let gateway = await connected()
        host.losesAnswers = true
        await gateway.sendMessage("Book a table")
        let there = await waitUntil { self.arrived("Book a table") == 1 }
        XCTAssertTrue(there)
        host.losesAnswers = false
        host.dropConnections()
        _ = await gateway.comesBack()

        let confirmed = await waitUntil { gateway.queuedCount == 0 }
        XCTAssertTrue(confirmed, "the missed messages include it")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(host.received(type: "chat.send").count, 1)
        XCTAssertEqual(gateway.timeline.entries.filter { $0.text == "Book a table" }.count, 1)
    }

    func testAnOlderPluginIsNeverSentTheSameMessageByItself() async throws {
        host.resendSafe = false
        let gateway = await connected()
        host.losesMessages = true
        await gateway.sendMessage("Pay the bill")
        let went = await waitUntil { self.host.received(type: "chat.send").count == 1 }
        XCTAssertTrue(went)
        host.losesMessages = false
        host.dropConnections()
        _ = await gateway.comesBack()

        let asked = await waitUntil { self.entry("Pay the bill", in: gateway)?.status == .unconfirmed }
        XCTAssertTrue(asked, "May not have arrived")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(host.received(type: "chat.send").count, 1, "the user decides")

        await gateway.sendAgain(try XCTUnwrap(entry("Pay the bill", in: gateway)).id)
        let confirmed = await waitUntil { self.entry("Pay the bill", in: gateway)?.seq != nil }
        XCTAssertTrue(confirmed)
        XCTAssertEqual(arrived("Pay the bill"), 1)
    }

    func testMessagesSurviveAQuitAndGoInOrder() async throws {
        let first = await connected()
        host.losesMessages = true
        await first.sendMessage("One")
        let went = await waitUntil { self.host.received(type: "chat.send").count == 1 }
        XCTAssertTrue(went)
        first.disconnect()
        await first.sendMessage("Two")
        first.saveCacheNow()
        first.shutDown()
        host.losesMessages = false

        let second = launch()
        XCTAssertEqual(second.queuedCount, 2)
        XCTAssertEqual(second.timeline.entries(for: "atlas").suffix(2).map(\.text), ["One", "Two"])
        await second.resumeSavedSession()
        let confirmed = await waitUntil { second.queuedCount == 0 }
        XCTAssertTrue(confirmed)
        XCTAssertEqual(host.history.filter { $0.role == "user" }.map(\.text), ["Hello", "One", "Two"])
    }

    func testFilesGoToTheChatTheyWereSentIn() async throws {
        let gateway = await connected()
        let photo = try tempFile("a photo of a golf course", name: "course.jpg")
        try gateway.sendFiles([LKPendingAttachment(url: photo, name: "course.jpg", mime: "image/jpeg", size: 24)],
                              text: "Look", to: "atlas")
        try FileManager.default.removeItem(at: photo)  // the client has its own copy
        gateway.switchToProfile("coder")
        XCTAssertEqual(gateway.activeProfileId, "coder")

        let sent = await waitUntil { self.host.sentFiles.count == 1 }
        XCTAssertTrue(sent)
        XCTAssertEqual(host.received(type: "chat.send").first?["profile_id"] as? String, "atlas")
        let confirmed = await waitUntil { gateway.queuedCount == 0 }
        XCTAssertTrue(confirmed)
        XCTAssertTrue(gateway.timeline.entries(for: "coder").isEmpty)
        let file = try XCTUnwrap(entry("Look", in: gateway)?.files?.first)
        XCTAssertNotNil(gateway.cachedFileURL(file), "still shown without fetching it")
    }

    func testAnUploadCutOffGoesOnOnceConnected() async throws {
        let gateway = await connected()
        host.cutsUploadAfter = 2
        let notes = try tempFile("sixteen letters.", name: "notes.txt")
        try gateway.sendFiles([LKPendingAttachment(url: notes, name: "notes.txt", mime: "text/plain", size: 16)], text: "", to: "atlas")
        _ = await gateway.comesBack()

        let sent = await waitUntil { gateway.queuedCount == 0 }
        XCTAssertTrue(sent)
        let id = try XCTUnwrap(host.sentFiles.first?.first)
        XCTAssertEqual(host.sentFiles.count, 1)
        XCTAssertEqual(host.storedFiles[id]?.data, Data("sixteen letters.".utf8))
    }

    func testAVoiceNoteThatFailsIsKept() async throws {
        let gateway = await connected()
        host.failUploads = true
        let recording = try tempFile("aac audio", name: "Voice note.m4a")
        try gateway.sendVoiceNote(at: recording, duration: 2, waveform: [0.4], to: "atlas")
        try FileManager.default.removeItem(at: recording)
        let failed = await waitUntil { gateway.timeline.entries.last?.status == .failed("Disk full") }
        XCTAssertTrue(failed)
        let note = try XCTUnwrap(gateway.timeline.entries.last)
        XCTAssertNotNil(gateway.cachedFileURL(try XCTUnwrap(note.files?.first)), "it can still be played")

        host.failUploads = false
        await gateway.sendAgain(note.id)
        let sent = await waitUntil { self.host.sentVoice.count == 1 && gateway.queuedCount == 0 }
        XCTAssertTrue(sent)
    }

    func testACatchUpCutOffLeavesNoGap() async throws {
        for recent in [false, true] {
            host.sendsRecent = false
            let gateway = await connected()
            gateway.disconnect()
            for number in 1...3 { host.say(profile: "atlas", text: "missed \(number)") }
            host.sendsRecent = recent
            host.cutsReplayAfter = 1
            await gateway.resumeSavedSession()
            let cut = await waitUntil { !gateway.isOnline }
            XCTAssertTrue(cut)
            XCTAssertEqual(gateway.timeline.entries(for: "atlas").prefix(2).map(\.text), ["Hello", "Hi!"], "what was here stays")

            await gateway.resumeSavedSession()
            let whole = await waitUntil { gateway.timeline.entries(for: "atlas").count == 5 }
            XCTAssertTrue(whole, "recent: \(recent)")
            XCTAssertEqual(gateway.timeline.entries(for: "atlas").map(\.text), ["Hello", "Hi!", "missed 1", "missed 2", "missed 3"])
            gateway.shutDown()
            host.history = Array(host.history.prefix(2))
            try? FileManager.default.removeItem(at: folder)
        }
    }

    func testWhatIsStillHereGoesBelowWhatWasMissed() async throws {
        for recent in [false, true] {
            host.sendsRecent = false
            let gateway = await connected()
            gateway.disconnect()
            await gateway.sendMessage("/approve")  // written offline: stays, not delivered
            await gateway.sendMessage("Later")
            host.say(profile: "atlas", text: "missed")
            host.sendsRecent = recent
            await gateway.resumeSavedSession()
            let answered = await waitUntil { gateway.timeline.entries(for: "atlas").last?.text == "atlas says: Later" }
            XCTAssertTrue(answered, "recent: \(recent)")
            XCTAssertEqual(gateway.timeline.entries(for: "atlas").map(\.text),
                           ["Hello", "Hi!", "missed", "/approve", "Later", "atlas says: Later"], "recent: \(recent)")
            gateway.shutDown()
            host.history = Array(host.history.prefix(2))
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Reached, but it goes no further. A call asks whether to try again a few times a second.
    func testATryThatFailsAtHelloWaitsBeforeTheNext() async throws {
        let gateway = await connected()
        gateway.disconnect()
        XCTAssertTrue(gateway.retryDue)
        host.dropsHello = true
        await gateway.resumeSavedSession()
        guard case .error = gateway.state else { return XCTFail("expected an error, got \(gateway.state)") }
        XCTAssertTrue(gateway.lastTryFailed)
        XCTAssertFalse(gateway.retryDue, "not straight away again")

        host.dropsHello = false
        await gateway.resumeSavedSession()
        XCTAssertTrue(gateway.isOnline)
        XCTAssertFalse(gateway.lastTryFailed)
    }

    func testAHelloNobodyAnswersIsGivenUp() async throws {
        let gateway = await connected()
        gateway.disconnect()
        gateway.helloTimeout = 0.5
        host.ignoresHello = true
        let asked = Date()
        await gateway.resumeSavedSession()
        XCTAssertLessThan(Date().timeIntervalSince(asked), 10)
        guard case .error(let reason) = gateway.state else { return XCTFail("expected an error, got \(gateway.state)") }
        XCTAssertTrue(reason.hasPrefix("Can't reach"), reason)
        XCTAssertFalse(gateway.retryDue)
    }

    func testAMessageWrittenWhileTheOutboxCantBeReadShowsOnce() async throws {
        let first = await connected()
        first.disconnect()
        await first.sendMessage("Before")
        first.saveCacheNow()
        first.shutDown()
        let file = folder.appendingPathComponent("outbox-\(host.instanceId).json").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file)
        let second = launch()
        XCTAssertEqual(second.queuedCount, 0, "it can't be read yet")

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        await second.sendMessage("After", to: "atlas")
        XCTAssertEqual(second.queuedCount, 2)
        XCTAssertEqual(second.timeline.entries(for: "atlas").map(\.text), ["Hello", "Hi!", "Before", "After"])
    }

    func testAnApprovalIsNeverSentLaterByItself() async throws {
        let gateway = await connected()
        host.losesMessages = true
        await gateway.sendMessage("/approve")
        let went = await waitUntil { self.host.received(type: "chat.send").count == 1 }
        XCTAssertTrue(went)
        host.losesMessages = false
        gateway.disconnect()
        await gateway.sendMessage("/approve always")  // written offline
        guard case .failed = entry("/approve always", in: gateway)?.status else { return XCTFail("kept from going later") }
        XCTAssertFalse(gateway.canSendAgain(try XCTUnwrap(entry("/approve always", in: gateway)).id), "not while offline")

        await gateway.resumeSavedSession()
        let asked = await waitUntil { self.entry("/approve", in: gateway)?.status == .unconfirmed }
        XCTAssertTrue(asked)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(host.received(type: "chat.send").count, 1)

        gateway.deleteUnsent(try XCTUnwrap(entry("/approve", in: gateway)).id)
        XCTAssertNil(entry("/approve", in: gateway))
        XCTAssertEqual(gateway.queuedCount, 1)
    }

    /// The plugin lists only the default agent for a moment when Hermes' routing isn't usable.
    func testAnAgentMissingForAMomentKeepsItsMessages() async throws {
        let gateway = await connected()
        gateway.disconnect()
        let photo = try tempFile("a photo", name: "a.jpg")
        try gateway.sendFiles([LKPendingAttachment(url: photo, name: "a.jpg", mime: "image/jpeg", size: 7)], text: "For Coder", to: "coder")
        let all = host.profiles
        host.profiles = [all[0]]
        await gateway.resumeSavedSession()
        let listed = await waitUntil { gateway.profiles.count == 1 }
        XCTAssertTrue(listed)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(gateway.queuedCount, 1, "kept")
        XCTAssertTrue(host.received(type: "chat.send").isEmpty, "but not sent")
        XCTAssertNil(entry("For Coder", in: gateway))

        host.profiles = all
        host.broadcastProfiles()
        let sent = await waitUntil { self.host.sentFiles.count == 1 && gateway.queuedCount == 0 }
        XCTAssertTrue(sent)
        XCTAssertNotNil(entry("For Coder", in: gateway)?.seq, "back in its chat")
        XCTAssertTrue(gateway.enabledProfiles.contains { $0.profile_id == "coder" }, "and still on")
    }

    func testDeletingAnAgentHereDeletesWhatWasWaitingForIt() async throws {
        let gateway = await connected()
        host.losesMessages = true
        await gateway.sendMessage("For Coder", to: "coder")
        XCTAssertEqual(gateway.queuedCount, 1)
        _ = try await gateway.deleteProfile("coder")
        XCTAssertEqual(gateway.queuedCount, 0)
        XCTAssertFalse(gateway.savedHost?.enabledProfileIds?.contains("coder") ?? true)
    }

    func testAMessageThatBreaksTheConnectionStopsAfterThreeTries() async throws {
        let gateway = await connected()
        host.breaksOn = "Trouble"
        await gateway.sendMessage("Trouble")
        for _ in 1...4 { _ = await gateway.comesBack(within: 1) }
        let asked = await waitUntil { self.entry("Trouble", in: gateway)?.status == .unconfirmed }
        XCTAssertTrue(asked, "the user decides now")
        XCTAssertEqual(host.received(type: "chat.send").count, 3)
        XCTAssertTrue(gateway.isOnline, "and the connection holds")
        XCTAssertTrue(gateway.canDeleteUnsent(try XCTUnwrap(entry("Trouble", in: gateway)).id))
    }

    func testAnUploadCutOffThreeTimesSaysSo() async throws {
        let gateway = await connected()
        let notes = try tempFile("sixteen letters.", name: "notes.txt")
        host.cutsUploadAfter = 1
        try gateway.sendFiles([LKPendingAttachment(url: notes, name: "notes.txt", mime: "text/plain", size: 16)], text: "Notes", to: "atlas")
        for _ in 1...2 {
            _ = await waitUntil { !gateway.isOnline }
            host.cutsUploadAfter = 1
            await gateway.resumeSavedSession()
        }
        let failed = await waitUntil { self.entry("Notes", in: gateway)?.status == .failed("the connection is too weak") }
        XCTAssertTrue(failed)
    }

    func testAMessageIsNeverTakenAsTheAnswerToALaterQuestion() async throws {
        let gateway = await connected()
        gateway.disconnect()
        await gateway.sendMessage("Yes, do it")
        let seq = host.ask(profile: "atlas", card: ["kind": "question", "id": "q_1", "status": "pending", "question": "Delete everything?"],
                           role: "question", text: "Asks: Delete everything?")
        await gateway.resumeSavedSession()
        let held = await waitUntil { if case .failed = self.entry("Yes, do it", in: gateway)?.status { return true } else { return false } }
        XCTAssertTrue(held)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(host.received(type: "chat.send").isEmpty)

        host.updateCard(seq: seq, ["status": "answered"])
        let answered = await waitUntil { gateway.timeline.entries.last { $0.card != nil }?.card?.isOpen() == false }
        XCTAssertTrue(answered)
        await gateway.sendAgain(try XCTUnwrap(entry("Yes, do it", in: gateway)).id)
        let sent = await waitUntil { gateway.queuedCount == 0 }
        XCTAssertTrue(sent)
    }

    func testMessagesFromAnotherVersionAreReadOrSetAside() throws {
        let instance = host.instanceId
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("outbox-\(instance).json")
        // One with less in it than this version writes, and one that makes no sense.
        try Data(#"[{"id":"m1","instanceId":"\#(instance)","profileId":"atlas","text":"Older"},{"what":1}]"#.utf8).write(to: file)
        let first = launch()
        XCTAssertEqual(first.outbox.map(\.text), ["Older"])
        XCTAssertEqual(first.outbox.first?.state, .unsure, "it may have gone out: the user decides")
        func setAside() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("unreadable") }
        }
        XCTAssertEqual(try setAside().count, 1, "nothing is thrown away")
        first.shutDown()

        try Data("not json".utf8).write(to: file)
        XCTAssertEqual(launch().queuedCount, 0)
        XCTAssertEqual(try setAside().count, 2)
        DeliveryStore(directory: folder).deleteEverything(instanceId: instance)
        XCTAssertTrue(try setAside().isEmpty, "forgetting the instance deletes them too")
    }

    func testTheOldOfflineQueueIsTakenOverOnce() async throws {
        let key = "lekora.queued.\(host.instanceId)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.set(Data("not json".utf8), forKey: key)
        launch().shutDown()
        XCTAssertNotNil(UserDefaults.standard.data(forKey: key), "kept while it can't be read")

        let old = GatewayClient.makeChatSendEnvelope(text: "From before", instanceId: host.instanceId, profileId: "atlas")
        UserDefaults.standard.set(try JSONEncoder().encode([old]), forKey: key)
        let gateway = launch()
        XCTAssertEqual(gateway.outbox.map(\.id), [old.id])
        XCTAssertNil(UserDefaults.standard.data(forKey: key))
        await gateway.resumeSavedSession()
        let sent = await waitUntil { gateway.queuedCount == 0 }
        XCTAssertTrue(sent)
        XCTAssertEqual(arrived("From before"), 1)
    }

    func testPairingAgainSendsWhatWasWaitingAndForgettingDeletesIt() async throws {
        let first = await connected()
        first.disconnect()
        await first.sendMessage("Still want this")
        first.shutDown()

        let second = launch()
        await second.pairAndConnect(pairingToken: host.validPairingToken, instanceId: host.instanceId,
                                    candidateEndpoints: [host.endpoint])
        let sent = await waitUntil { self.arrived("Still want this") == 1 }
        XCTAssertTrue(sent)

        second.disconnect()
        await second.sendMessage("Never mind", to: "atlas")
        XCTAssertEqual(second.queuedCount, 1)
        XCTAssertTrue(second.forgetWarning.contains("1 message hasn't been sent yet"))
        await second.forgetHost()
        XCTAssertEqual(second.queuedCount, 0)
        XCTAssertEqual(DeliveryStore(directory: folder).messages(instanceId: host.instanceId)?.isEmpty, true)
    }

    func testDraftsSurviveAQuit() async throws {
        let first = launch()
        first.drafts["coder"] = "Half a thou"
        first.saveCacheNow()
        first.shutDown()
        XCTAssertEqual(launch().drafts, ["coder": "Half a thou"])
    }

    func testARecordingThatStoppedByItselfIsKept() {
        XCTAssertNil(VoiceRecorder.length(seen: 0.1, inFile: nil, byItself: false), "a slip of the finger")
        XCTAssertEqual(VoiceRecorder.length(seen: 2, inFile: nil, byItself: false), 2)
        XCTAssertEqual(VoiceRecorder.length(seen: 0, inFile: 600, byItself: true), 600, "the recorder says 0 once it stopped")
        XCTAssertEqual(VoiceRecorder.length(seen: 0.2, inFile: nil, byItself: true), 0.2)
    }
}

/// What setup and Reconnecting say (docs/auto-reconnect.md).
@MainActor
final class SetupWordsTests: XCTestCase {
    private func problem(_ error: any LocalizedError) -> SetupProblem { SetupWords.problem(error.errorDescription ?? "") }

    func testACodeThatIsWrongSaysHowToGetAGoodOne() {
        XCTAssertEqual(problem(PairingLink.ParseError.notALekoraLink).title, "That's Not a Lekora Code")
        XCTAssertEqual(problem(PairingLink.ParseError.incomplete).title, "Part of the Link Is Missing")
        XCTAssertEqual(SetupWords.problem("Pairing code expired; create a new one").title, "This Code Has Expired")
        XCTAssertEqual(SetupWords.problem("Pairing code is invalid or already used").title, "This Code Can't Be Used")
        XCTAssertEqual(SetupWords.problem(GatewayClient.pairingRefused).kind, .wrongCode)
    }

    func testUnreachableOffersTheGuideAndTryAgain() {
        XCTAssertEqual(problem(RouteProberError.allEndpointsFailed).kind, .unreachable)
        XCTAssertEqual(problem(RouteProberError.timeout).kind, .unreachable)
    }

    func testSecurityProblemsKeepSayingWhatIsWrong() {
        let old = problem(PairingLink.ParseError.notEncrypted)
        XCTAssertEqual(old.kind, .oldPlugin)
        XCTAssertTrue(old.words.contains("doesn't encrypt"))
        XCTAssertEqual(old.command, SetupWords.updateCommand)
        let other = problem(RouteProberError.certificateMismatch)
        XCTAssertEqual(other.kind, .notSafe)
        XCTAssertTrue(other.words.contains("security certificate doesn't match"))
    }

    func testWhySetupIsShowingAgainNamesTheInstance() {
        let gone = SetupWords.problem("This iPhone is no longer paired with Pi. Shed. Run the pair command on the machine Hermes runs on and scan the new code.")
        XCTAssertEqual(gone.words, "This iPhone is no longer paired with Pi. Shed. To connect again, scan a new code.")
        XCTAssertEqual(SetupWords.problem("Lekora now encrypts the connection to omacron, so this iPhone needs to pair again. On your Hermes instance, run hermes lekora pair and scan the new code.").kind, .pairAgain)
        // Both places that can say it.
        for reason in ["This iPhone forgot omacron, but couldn't reach it to remove this iPhone from its list. On the machine Hermes runs on, `hermes lekora devices` can revoke it.",
                       "This iPhone forgot omacron, but couldn't reach it to remove this iPhone from its list. Running `hermes lekora devices` where it runs can revoke it."] {
            let forgot = SetupWords.problem(reason)
            XCTAssertTrue(forgot.words.hasPrefix("omacron couldn't be reached"))
            XCTAssertEqual(forgot.command, "hermes lekora devices")
        }
    }

    func testAnythingElseIsShownAsItIs() {
        XCTAssertEqual(SetupWords.problem("The disk is full").words, "The disk is full")
    }

    func testProgressOnlyWhilePairing() {
        XCTAssertNil(SetupWords.progress(.disconnected))
        XCTAssertNil(SetupWords.progress(.error("x")))
        for state in [GatewayConnectionState.probing, .pairing, .connecting] { XCTAssertNotNil(SetupWords.progress(state)) }
    }

    /// The reason the connection really gives is one the Reconnecting page knows.
    func testReconnectingKnowsAnUnreachableInstance() async throws {
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: "i", instanceName: "omacron", deviceId: "d", deviceToken: "t", endpoints: ["ws://127.0.0.1:1"]).save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        let trouble = try XCTUnwrap(ReconnectWords.trouble(gateway.state, name: "omacron"))
        XCTAssertEqual(trouble.title, "Can't Reach It Right Now")
        XCTAssertTrue(trouble.networkMightHelp)
    }

    func testReconnectingTailscaleHelpOnlyWhenTheNetworkCouldBeIt() {
        XCTAssertNil(ReconnectWords.trouble(.probing, name: "omacron"))
        let changed = ReconnectWords.trouble(.error(RouteProberError.certificateMismatch.localizedDescription), name: "omacron")
        XCTAssertEqual(changed?.networkMightHelp, false)
        XCTAssertTrue(changed?.words.contains("security certificate doesn't match") ?? false)
        XCTAssertEqual(ReconnectWords.trouble(.error(GatewayClient.connectionRefused), name: "omacron")?.networkMightHelp, false)
        XCTAssertEqual(ReconnectWords.trouble(.disconnected, name: "omacron")?.networkMightHelp, true)
    }
}
