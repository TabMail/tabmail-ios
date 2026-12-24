/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Darwin
import Foundation
import Network
import Testing
@testable import TabMail

/// A WebSocket server on the loopback interface, in this process, that sends a text message when asked.
private final class LoopbackWebSocketServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback-websocket")
    /// Read and written on `queue` only.
    private var connection: NWConnection?
    private var open = false
    /// The text messages the client sent, in order. Read and written on `queue` only.
    private var received: [String] = []

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: parameters, on: .any)
    }

    /// Starts listening; the port it listens on.
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connection = connection
            connection.stateUpdateHandler = { [weak self] state in
                if case .ready = state {
                    self?.open = true
                    self?.receiveNext(on: connection)
                }
            }
            connection.start(queue: self.queue)
        }
        let listener = listener
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func receiveNext(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil else { return }
            if let data, let text = String(data: data, encoding: .utf8) { self.received.append(text) }
            self.receiveNext(on: connection)
        }
    }

    /// The `field` of every `bullet_state` message received so far.
    var bulletFields: [String] {
        queue.sync {
            received.compactMap { text in
                guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], object["type"] as? String == "bullet_state" else { return nil }
                return object["field"] as? String
            }
        }
    }

    /// The text of every `bullet_state` message of `field` received so far, in order.
    func bulletMessages(_ field: String) -> [String] {
        queue.sync {
            received.filter { text in
                guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return false }
                return object["type"] as? String == "bullet_state" && object["field"] as? String == field
            }
        }
    }

    func forgetReceived() {
        queue.sync { received.removeAll() }
    }

    /// Every message of `type` received so far, decoded, in order.
    func messages(ofType type: String) -> [[String: Any]] {
        queue.sync {
            received.compactMap { text in
                guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      object["type"] as? String == type else { return nil }
                return object
            }
        }
    }

    /// Whether a client's handshake has completed.
    var isOpen: Bool { queue.sync { open } }

    func send(_ text: String) {
        queue.async { [self] in
            let context = NWConnection.ContentContext(identifier: "message", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
            connection?.send(content: Data(text.utf8), contentContext: context, isComplete: true, completion: .idempotent)
        }
    }

    func stop() {
        queue.sync { connection?.cancel() }
        listener.cancel()
    }
}

/// A message a socket read after its connection ended never reaches the prompt store (DS-RECEIVE): the
/// connection that replaced it would otherwise take it as its own.
@MainActor
@Suite("Device Sync socket boundary", .serialized, .processGlobalState)
struct DeviceSyncSocketBoundaryTests {
    private static func canonical(_ state: FieldState) -> String {
        let bullets = state.bullets.map { "\($0.section)|\($0.text)|\($0.name)|\($0.n)" }
        let seen = state.seen.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        return (state.head + ["--"] + bullets + ["--"] + seen + ["--"] + state.tail).joined(separator: "\n")
    }

    private func stored(_ text: String) -> Bool {
        PromptStore.shared.rawKB.contains(text)
    }

    @Test("A message the socket received after a disconnect is never applied; a message received afterwards is")
    func receiveAfterDisconnectIsDropped() async throws {
        let defaults = UserDefaults.standard
        let savedAuto = defaults.object(forKey: "device_sync_auto_enabled")
        defer { defaults.set(savedAuto, forKey: "device_sync_auto_enabled") }
        let store = PromptStore.shared
        let sync = DeviceSyncService.shared
        defaults.set(false, forKey: "device_sync_auto_enabled")
        sync.disconnect()
        let tag = PromptStoreTestCleanup.tag()
        let server = try LoopbackWebSocketServer()
        let session = URLSession(configuration: .ephemeral)
        var failure: Error?
        do {
            let port = try await server.start()
            let socket = session.webSocketTask(with: try #require(URL(string: "ws://127.0.0.1:\(port)")))
            sync.webSocket = socket
            socket.resume()
            let receiver = Task { await sync.receiveLoop() }
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !server.isOpen {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(server.isOpen)
            // The loop waits in its receive. The message arrives while the main actor stays busy, so the
            // receive's result is queued behind the disconnect below.
            try await Task.sleep(for: .milliseconds(100))
            server.send(ForeignBulletMessage.kb("\(tag) old socket message after disconnect"))
            usleep(1_000_000)
            sync.disconnect()
            await receiver.value
            try await Task.sleep(for: .milliseconds(300))
            #expect(!stored("\(tag) old socket message after disconnect"))

            // Control: a message received afterwards is applied.
            sync.handleMessage(ForeignBulletMessage.kb("\(tag) message after the disconnect"))
            let applied = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < applied, !stored("\(tag) message after the disconnect") {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(stored("\(tag) message after the disconnect"))
        } catch {
            failure = error
        }
        sync.disconnect()
        session.invalidateAndCancel()
        server.stop()
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
        if let failure { throw failure }
    }

    @Test("Sync Now on a connected device sends all three bullet fields, as on connect, after the ask of a field lacking an entry (DS-NO-REQUEST, DS-ENTRIES-ASK)")
    func syncNowSendsTheBulletFields() async throws {
        let defaults = UserDefaults.standard
        let savedAuto = defaults.object(forKey: "device_sync_auto_enabled")
        defer { defaults.set(savedAuto, forKey: "device_sync_auto_enabled") }
        let sync = DeviceSyncService.shared
        defaults.set(false, forKey: "device_sync_auto_enabled")
        sync.disconnect()
        let store = PromptStore.shared
        let tag = PromptStoreTestCleanup.tag()
        #expect(await store.edit("seed") { try $0.addBullet("\(tag) gate [CODE_k3m9q2x7wd]", to: .knowledgeBase) } == .saved)
        let server = try LoopbackWebSocketServer()
        let session = URLSession(configuration: .ephemeral)
        var failure: Error?
        do {
            let port = try await server.start()
            let socket = session.webSocketTask(with: try #require(URL(string: "ws://127.0.0.1:\(port)")))
            sync.webSocket = socket
            socket.resume()
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !server.isOpen {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(server.isOpen)
            // The relay's greeting: the device is connected, and its three fields go out (the control).
            sync.handleMessage(#"{"type":"connected","userId":"00000000-0000-0000-0000-000000000000"}"#)
            func fieldsSent() async throws -> Set<String> {
                let limit = ContinuousClock.now + .seconds(5)
                while ContinuousClock.now < limit, Set(server.bulletFields).count < 3 {
                    try await Task.sleep(for: .milliseconds(25))
                }
                return Set(server.bulletFields)
            }
            /// The knowledge base goes first: an ask that lists and has seen nothing, then its state.
            func expectAskThenState(_ when: Comment) {
                let sent = server.messages(ofType: "bullet_state").filter { $0["field"] as? String == "kb" }
                #expect(sent.count >= 2, when)
                #expect((sent.first?["bullets"] as? [Any])?.isEmpty == true, when)
                #expect((sent.first?["seen"] as? [String: Any])?.isEmpty == true, when)
                #expect((sent.dropFirst().first?["bullets"] as? [Any])?.isEmpty == false, when)
            }
            #expect(try await fieldsSent() == ["kb", "composition", "action"], "on connect")
            expectAskThenState("on connect")
            server.forgetReceived()
            sync.syncNow()
            #expect(try await fieldsSent() == ["kb", "composition", "action"], "Sync Now")
            expectAskThenState("Sync Now")
        } catch {
            failure = error
        }
        sync.disconnect()
        session.invalidateAndCancel()
        server.stop()
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
        if let failure { throw failure }
    }

    @Test("What Sync Now puts on the socket carries the device's bullets: a separate device that imports it holds them (DS-SEND)")
    func socketPayloadReachesADurablePeer() async throws {
        let defaults = UserDefaults.standard
        let savedAuto = defaults.object(forKey: "device_sync_auto_enabled")
        defer { defaults.set(savedAuto, forKey: "device_sync_auto_enabled") }
        let store = PromptStore.shared
        let sync = DeviceSyncService.shared
        defaults.set(false, forKey: "device_sync_auto_enabled")
        sync.disconnect()
        let tag = PromptStoreTestCleanup.tag()
        let text = "\(tag) socket payload bullet"
        #expect(await store.edit("seed KB bullet") { try $0.addBullet(text, to: .knowledgeBase) } == .saved)
        let senderBefore = store.bullets.engine.state(.kb)
        let ours = senderBefore.bullets.filter { $0.text == text }
        let server = try LoopbackWebSocketServer()
        let session = URLSession(configuration: .ephemeral)
        let peerDefaults = DeviceDefaults()
        var failure: Error?
        do {
            guard ours.count == 1, let bullet = ours.first else {
                Issue.record("the seeded bullet is not in the sender's state")
                throw CancellationError()
            }
            let port = try await server.start()
            let socket = session.webSocketTask(with: try #require(URL(string: "ws://127.0.0.1:\(port)")))
            sync.webSocket = socket
            socket.resume()
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !server.isOpen {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(server.isOpen)
            sync.handleMessage(#"{"type":"connected","userId":"00000000-0000-0000-0000-000000000000"}"#)
            let limit = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < limit, Set(server.bulletFields).count < 3 {
                try await Task.sleep(for: .milliseconds(25))
            }
            server.forgetReceived()
            sync.syncNow()
            let sent = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < sent, server.bulletMessages("kb").isEmpty {
                try await Task.sleep(for: .milliseconds(25))
            }
            let messages = server.bulletMessages("kb")
            #expect(!messages.isEmpty, "Sync Now sent no kb message")

            // A device of its own, on defaults of its own, imports the messages as they came off the socket.
            let peer = BulletDevice(id: "A", store: peerDefaults, relay: BulletRelay(), name: { String(format: "b0b0%04x%08x", 1, $0) },
                                    budget: BulletSyncConfig.messageMaxBytes, catalog: DeviceSyncSharedFiles.catalog)
            peer.start()
            for message in messages { peer.receive(text: message) }
            let received = peer.state(.kb)
            let imported = received.bullets.filter { $0.name == bullet.name }
            #expect(imported.map(\.text) == [text], "the peer holds the sender's bullet under its label")
            #expect(imported.map(\.n) == [bullet.n])
            #expect(received.seen[bullet.name] == senderBefore.seen[bullet.name], "the peer incorporated the sender's seen count")
            #expect(senderBefore.seen[bullet.name] != nil)
            let rendered = peerDefaults.defaults.string(forKey: UserDefaultsBulletStore.renderedKeys[.kb]!) ?? ""
            #expect(rendered.contains(text), "the peer's rendered text carries the bullet")
            #expect(peerDefaults.storedState(.kb)?.bullets.contains { $0.name == bullet.name && $0.text == text } == true, "the peer stored the bullet")
            let senderAfter = store.bullets.engine.state(.kb)
            #expect(Self.canonical(senderAfter) == Self.canonical(senderBefore), "sending changes nothing in the sender")
        } catch {
            failure = error
        }
        sync.disconnect()
        session.invalidateAndCancel()
        server.stop()
        peerDefaults.dispose()
        await PromptStoreTestCleanup.remove(tag: tag, from: store)
        if let failure { throw failure }
    }

    // MARK: - privacy_key

    /// A connected socket on a fresh loopback server, with `keys` as the service's key store; `body` runs with it,
    /// and everything is torn down after.
    private func withConnectedSocket(keys: PrivacyKeyStore,
                                     _ body: (DeviceSyncService, LoopbackWebSocketServer) async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        let savedAuto = defaults.object(forKey: "device_sync_auto_enabled")
        defer { defaults.set(savedAuto, forKey: "device_sync_auto_enabled") }
        let sync = DeviceSyncService.shared
        let savedKeys = sync.privacyKeys
        defer { sync.privacyKeys = savedKeys }
        defaults.set(false, forKey: "device_sync_auto_enabled")
        sync.disconnect()
        sync.privacyKeys = keys
        let server = try LoopbackWebSocketServer()
        let session = URLSession(configuration: .ephemeral)
        var failure: Error?
        do {
            let port = try await server.start()
            let socket = session.webSocketTask(with: try #require(URL(string: "ws://127.0.0.1:\(port)")))
            sync.webSocket = socket
            socket.resume()
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !server.isOpen {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(server.isOpen)
            try await body(sync, server)
        } catch {
            failure = error
        }
        sync.disconnect()
        session.invalidateAndCancel()
        server.stop()
        if let failure { throw failure }
    }

    private func privacyKeys(_ server: LoopbackWebSocketServer, atLeast count: Int) async throws -> [PrivacyKeyStore.Stored] {
        let limit = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < limit, server.messages(ofType: "privacy_key").count < count {
            try await Task.sleep(for: .milliseconds(25))
        }
        return server.messages(ofType: "privacy_key").compactMap(PrivacyKeyExchange.received)
    }

    @Test("On connect the device sends the key of the account the relay named, made first when it has none")
    func connectSendsTheConnectedAccountsKey() async throws {
        let keys = PrivacyKeyStore(service: "ai.tabmail.ios.privacy-key.tests-\(UUID().uuidString)")
        let first = "00000000-0000-0000-0000-0000000000a1", second = "00000000-0000-0000-0000-0000000000b2"
        defer { keys.delete(userId: first); keys.delete(userId: second) }
        let other = try #require(keys.loadOrCreate(userId: second))
        try await withConnectedSocket(keys: keys) { sync, server in
            sync.handleMessage(#"{"type":"connected","userId":"\#(first)"}"#)
            let sent = try await privacyKeys(server, atLeast: 1)
            let made = try #require(keys.load(userId: first))
            #expect(sent == [made])
            #expect(!sent.contains(other))
        }
    }

    @Test("A received older key replaces the account's and nothing is sent back; a newer one is answered once with the account's own")
    func receivedKeysAreAdoptedOrAnswered() async throws {
        let keys = PrivacyKeyStore(service: "ai.tabmail.ios.privacy-key.tests-\(UUID().uuidString)")
        let user = "00000000-0000-0000-0000-0000000000c3"
        defer { keys.delete(userId: user) }
        let own = PrivacyKeyStore.Stored(key: PrivacyKey.generate().data, created: 2_000)
        #expect(keys.replace(userId: user, with: own))
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("devicesync_privacy_key_\(UUID().uuidString).log")
        AppLogStore.fileURLOverride.withLock { $0 = logURL }
        defer {
            AppLogStore._resetForTesting()
            try? FileManager.default.removeItem(at: logURL)
        }
        var seen: [PrivacyKeyStore.Stored] = [own]
        try await withConnectedSocket(keys: keys) { sync, server in
            sync.handleMessage(#"{"type":"connected","userId":"\#(user)"}"#)
            #expect(try await privacyKeys(server, atLeast: 1) == [own])
            server.forgetReceived()

            let newer = PrivacyKeyStore.Stored(key: PrivacyKey.generate().data, created: 3_000)
            seen.append(newer)
            sync.handleMessage(try #require(PrivacyKeyExchange.message(newer)))
            #expect(try await privacyKeys(server, atLeast: 1) == [own], "a losing key is answered with the account's own")
            #expect(keys.load(userId: user) == own)
            server.forgetReceived()

            sync.handleMessage(#"{"type":"privacy_key","key":"not base64!","created":1}"#)
            let older = PrivacyKeyStore.Stored(key: PrivacyKey.generate().data, created: 1_000)
            seen.append(older)
            sync.handleMessage(try #require(PrivacyKeyExchange.message(older)))
            #expect(keys.load(userId: user) == older, "the winning key is adopted with its own created")
            sync.handleMessage(try #require(PrivacyKeyExchange.message(older)))
            try await Task.sleep(for: .milliseconds(300))
            #expect(server.messages(ofType: "privacy_key").isEmpty, "adopting, an equal key and a malformed message send nothing")
        }
        // Every exchange step is logged, and no line carries a key, in base64 or hex.
        let lines = AppLogStore.read(channel: .deviceSync).split(separator: "\n").map(String.init)
        let steps = ["PRIVACY_KEY answer", "PRIVACY_KEY adopt written=true", "PRIVACY_KEY keep"]
        let stepsLogged = steps.allSatisfy { step in lines.contains { $0.contains(step) } }
        #expect(stepsLogged, "\(lines)")
        let spellings = seen.flatMap { [$0.key.base64EncodedString(), $0.key.map { String(format: "%02x", $0) }.joined()] }
        let keyLogged = lines.contains { line in spellings.contains { line.contains($0) } }
        #expect(!keyLogged)
    }
}
