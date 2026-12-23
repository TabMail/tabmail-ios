/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
@testable import TabMail

/// Runs a tool as the tool loop does (`BackendClient.sendCompletionsWithToolsInternal`): one later round of a fresh
/// single-request chain, the tool given the round's recorder, its output split at the round's handles and filtered in
/// the round's one call. Returns the output as the model reads it.
enum PrivacyToolHarness {
    static func output(of tool: any AgentTool, arguments: [String: JSONValue], forwarded: [String: JSONValue]? = nil,
                       request: String = "Look this up for me.", sink: (any AgentUISink)? = nil) async throws -> String {
        try await round(of: tool, arguments: arguments, forwarded: forwarded, request: request, sink: sink).output
    }

    /// The loop's round for `tool`'s call, and the output as the model reads it: a later call in the same chain
    /// (`BackendClient.preparedCall(_:arguments:privacy:)` with `loop`) gets the placeholders in it restored.
    /// `forwarded` is the model's form of the arguments a restored call forwards (`ToolInvocation.forwardedArguments`).
    static func round(of tool: any AgentTool, arguments: [String: JSONValue], forwarded: [String: JSONValue]? = nil,
                      request: String = "Look this up for me.", sink: (any AgentUISink)? = nil) async throws -> (loop: PrivacyToolLoop, output: String) {
        let loop = try PrivacyToolLoop(.text, scope: .single())
        _ = try loop.first(CompletionsRequest(messages: [
            CompletionsMessage(role: "user", content: "chat_converse", vars: ["user_message": .string(request)]),
        ], client_timezone: "UTC", disable_tools: nil))
        let recorder = loop.recorder()
        let raw = try await tool.execute(arguments: arguments,
                                         invocation: ToolInvocation(uiSink: sink).with(privacyRound: loop.roundScope(recorder))
                                             .with(forwardedArguments: forwarded, stored: nil))
        let outputs = try loop.round(outputs: [raw], recorder: recorder)
        return (loop, outputs[0])
    }

    /// `output(of:)` with every placeholder the filter wrote restored to what it hid, as the app reads the model's
    /// words back. A tool's own numbers can look like a card (a 13-digit epoch-millisecond timestamp that passes the
    /// Luhn check), so a test that compares the values a tool listed reads them here.
    static func restoredOutput(of tool: any AgentTool, arguments: [String: JSONValue],
                               forwarded: [String: JSONValue]? = nil) async throws -> String {
        let (loop, output) = try await round(of: tool, arguments: arguments, forwarded: forwarded)
        return try loop.scope.engine.restore.restore(text: output, carried: loop.carried)
    }

    /// The `error` value of a JSON tool output, decoded (the filter encodes a JSON output again, escaping its slashes).
    static func error(_ output: String) -> String? {
        let object = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
        return object?["error"] as? String
    }
}
