/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
@testable import TabMail

/// Runs a tool as the tool loop does (`BackendClient.sendCompletionsWithToolsInternal`): one later round of a fresh
/// single-request chain, the tool given the round's recorder, its output split at the round's handles and filtered in
/// the round's one call. Returns the output as the model reads it.
enum PrivacyToolHarness {
    static func output(of tool: any AgentTool, arguments: [String: JSONValue],
                       request: String = "Look this up for me.") async throws -> String {
        let loop = try PrivacyToolLoop(.text, scope: .single())
        _ = try loop.first(CompletionsRequest(messages: [
            CompletionsMessage(role: "user", content: "chat_converse", vars: ["user_message": .string(request)]),
        ], client_timezone: "UTC", disable_tools: nil))
        let recorder = loop.recorder()
        let raw = try await tool.execute(arguments: arguments,
                                         invocation: ToolInvocation.noninteractive.with(privacyRound: loop.roundScope(recorder)))
        let outputs = try loop.round(outputs: [raw], recorder: recorder)
        return outputs[0]
    }

    /// The `error` value of a JSON tool output, decoded (the filter encodes a JSON output again, escaping its slashes).
    static func error(_ output: String) -> String? {
        let object = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
        return object?["error"] as? String
    }
}
