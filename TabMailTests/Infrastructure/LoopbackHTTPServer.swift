/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Network

/// A plain HTTP/1.1 server on the loopback interface, in this process, that answers every request with
/// one fixed response and records the method, target and body of each request it received.
final class LoopbackHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback-http")
    /// Set before `start`; read on `queue` only afterwards, and changed by `answer(with:)`.
    var response = ""
    /// Read and written on `queue` only.
    private var requests: [(method: String, target: String, body: Data)] = []

    init() throws {
        listener = try .onLoopbackAddress()
    }

    /// Starts listening; the port it listens on.
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.readRequest(on: connection, received: Data())
        }
        let listener = listener
        let queue = queue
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

    /// Reads one request (its header block, then the body its Content-Length names), then answers and
    /// closes the connection.
    private func readRequest(on connection: NWConnection, received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var received = received
            if let data { received.append(data) }
            if let request = Self.completeRequest(in: received) {
                self.requests.append(request)
                connection.send(content: Data(self.response.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } else if error == nil, !isComplete {
                self.readRequest(on: connection, received: received)
            } else {
                connection.cancel()
            }
        }
    }

    /// The method, target (the path and query as they arrived) and body of the request in `received`, or nil while part of it has not arrived.
    private static func completeRequest(in received: Data) -> (method: String, target: String, body: Data)? {
        guard let end = received.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: received[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = lines.first?.split(separator: " ").map(String.init) ?? []
        let method = start.first ?? ""
        let target = start.dropFirst().first ?? ""
        var length = 0
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "content-length" {
                length = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        let body = received[end.upperBound...]
        guard body.count >= length else { return nil }
        return (method, target, Data(body.prefix(length)))
    }

    /// Every request from now on gets `response`.
    func answer(with response: String) { queue.sync { self.response = response } }

    var requestCount: Int { queue.sync { requests.count } }

    /// The method, target and body of the last request received.
    var lastRequest: (method: String, target: String, body: Data)? { queue.sync { requests.last } }

    func stop() { listener.cancel() }
}
