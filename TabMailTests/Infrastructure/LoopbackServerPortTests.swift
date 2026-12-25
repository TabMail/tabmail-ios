/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Network
import Testing
@testable import TabMail

// A test's own server is the only one that gets the test's requests, and leaves no port open behind it.

@Suite("A test's own server keeps its port to itself and gives it back", .serialized)
struct LoopbackServerPortTests {

    /// A socket on `127.0.0.1`, closed again after `body`.
    private static func withSocket<T>(port: Int, _ body: (Int32, UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    /// Whether another program that shares ports could listen on `port` now.
    private static func anotherProgramCanListen(on port: Int, sharing option: Int32) throws -> Bool {
        try withSocket(port: port) { fd, address, length in
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, option, &yes, socklen_t(MemoryLayout<Int32>.size))
            return bind(fd, address, length) == 0
        }
    }

    /// Whether a socket still holds `port`. It asks for the port instead of connecting: connections nobody accepts fill
    /// the listener's queue, and an open port then refuses the next one as a closed one does.
    private static func isHeld(_ port: Int) throws -> Bool {
        try withSocket(port: port) { fd, address, length in bind(fd, address, length) != 0 }
    }

    @Test("Another program that shares ports is refused the port of a test's listener", arguments: [SO_REUSEADDR, SO_REUSEPORT])
    func listenerKeepsItsPort(option: Int32) async throws {
        let listener = try NWListener.onLoopbackAddress()
        defer { listener.cancel() }
        listener.newConnectionHandler = { $0.cancel() }
        let port: Int = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: Int(listener.port?.rawValue ?? 0))
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "loopback-port-test"))
        }
        let taken = try Self.anotherProgramCanListen(on: port, sharing: option)
        #expect(!taken)
    }

    @Test("Another program that shares ports is refused the port of the fake IMAP server", arguments: [SO_REUSEADDR, SO_REUSEPORT])
    func fakeIMAPServerKeepsItsPort(option: Int32) throws {
        let server = FakeIMAPServer(messages: [])
        try server.start()
        defer { server.stop() }
        let taken = try Self.anotherProgramCanListen(on: server.port, sharing: option)
        #expect(!taken)
    }

    @Test("A fake IMAP server that is stopped and released leaves no open port")
    func stoppedServerClosesItsPort() async throws {
        weak var released: FakeIMAPServer?
        // The held queue keeps the socket's closing until the server is gone.
        func stoppedServer() throws -> (port: Int, queue: DispatchQueue) {
            let server = FakeIMAPServer(messages: [])
            try server.start()
            released = server
            server.queue.suspend()
            server.stop()
            return (server.port, server.queue)
        }
        let (port, queue) = try stoppedServer()
        let isGone = released == nil
        let heldBefore = Result { try Self.isHeld(port) }
        queue.resume()
        #expect(isGone, "precondition: something still holds the server")
        let isHeldBefore = try heldBefore.get()
        #expect(isHeldBefore, "precondition: the port was closed before the server was gone")

        let deadline = ContinuousClock.now + .seconds(10)
        while try Self.isHeld(port), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let isHeld = try Self.isHeld(port)
        #expect(!isHeld)
    }
}
