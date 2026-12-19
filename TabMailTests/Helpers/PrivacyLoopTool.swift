/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
@testable import TabMail

/// A client tool registered in the shared registry under its own name: it answers with `body` and records the
/// arguments it ran with.
final class LoopTool: AgentTool, Sendable {
    let name: String
    private let body: @Sendable ([String: JSONValue], ToolInvocation) async throws -> String
    private let calls = Mutex<[[String: JSONValue]]>([])

    /// `name`: a production tool's name for a case that needs that tool's filter rules (the caller puts the tool back).
    init(name: String? = nil, _ body: @escaping @Sendable ([String: JSONValue], ToolInvocation) async throws -> String) {
        // Letters only: a name mixing letters and digits is a random-looking id the filter hides in a tool result.
        self.name = name ?? "test_privacy_loop_tool_" + String(UUID().uuidString.lowercased().filter(\.isLetter).prefix(8))
        self.body = body
    }

    var received: [[String: JSONValue]] { calls.withLock { $0 } }

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        calls.withLock { $0.append(arguments) }
        return try await body(arguments, invocation)
    }

    func register() async -> LoopTool {
        await ToolRegistry.shared.ensureDefaultToolsRegistered()
        await ToolRegistry.shared.register(self)
        return self
    }
}

/// Counts the requests a fake backend answered, so a handler answers each round in turn.
final class Rounds: Sendable {
    private let count = Mutex(0)
    func next() -> Int { count.withLock { $0 += 1; return $0 } }
}
