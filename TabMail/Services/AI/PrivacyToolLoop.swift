/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization

/// A chat or compose pill session's filter context: every turn of the session filters with it, so a value keeps one
/// placeholder across the session's turns. A turn that fails the context's bound replaces it, so the next turn starts
/// fresh; the session drops it when it starts over (`ChatPillState.Session.privacy`). Memory only: never stored,
/// logged or sent.
final class PrivacySessionContext: Sendable {
    let engine: PrivacyExchange.Engine
    private let current: Mutex<PrivacyFilterContext>

    init(engine: PrivacyExchange.Engine) throws {
        self.engine = engine
        current = Mutex(try engine.context())
    }

    /// A session context on the bundled engine. A bundled config that cannot be read fails every request.
    static func bundled() throws -> PrivacySessionContext {
        try PrivacySessionContext(engine: try PrivacyExchange.Engine.bundled.get())
    }

    var context: PrivacyFilterContext { current.withLock { $0 } }

    /// Replaces the context with a fresh one and returns it.
    @discardableResult
    func renew() throws -> PrivacyFilterContext {
        let fresh = try engine.context()
        current.withLock { $0 = fresh }
        return fresh
    }
}

/// Where a tool-loop chain's filter context comes from, and how its requests are flagged.
struct PrivacyLoopScope: Sendable {
    let engine: PrivacyExchange.Engine
    let context: PrivacyFilterContext
    /// Every text an enclosing chain sent, for a chain a tool starts inside one of that chain's rounds.
    let outer: [String]
    /// The session the context belongs to: a first round past the bound is filtered once more on a fresh context it
    /// gives, and a later round past it replaces the session's context before it fails.
    let session: PrivacySessionContext?
    /// A scope that continues (a chat session, a reply or compose edit job) flags every request; a single request
    /// only one that carries a placeholder.
    let flagsEveryRequest: Bool

    /// A job's own fresh context: a reply job, or a compose edit whose caller holds no context.
    static func job() throws -> PrivacyLoopScope {
        let engine = try PrivacyExchange.Engine.bundled.get()
        return PrivacyLoopScope(engine: engine, context: try engine.context(), outer: [],
                                session: nil, flagsEveryRequest: true)
    }

    /// A single request's fresh context (a compose text request, the BYOK check).
    static func single() throws -> PrivacyLoopScope {
        let engine = try PrivacyExchange.Engine.bundled.get()
        return PrivacyLoopScope(engine: engine, context: try engine.context(), outer: [],
                                session: nil, flagsEveryRequest: false)
    }

    /// A chat or compose pill session's turn.
    static func session(_ session: PrivacySessionContext) -> PrivacyLoopScope {
        PrivacyLoopScope(engine: session.engine, context: session.context, outer: [], session: session,
                         flagsEveryRequest: true)
    }

    /// A compose edit an agent tool starts: the calling round's context and what its chain sent, so a value keeps its
    /// placeholder and a value found only now fails the outer chain's next round. An edit no tool round starts (the
    /// compose card's recompute, a tool run outside a loop) runs on a job's fresh context.
    static func nested(in round: PrivacyRoundScope?) throws -> PrivacyLoopScope {
        guard let round else { return try job() }
        return PrivacyLoopScope(engine: round.engine, context: round.context, outer: round.sent, session: nil,
                                flagsEveryRequest: true)
    }
}

/// What a filtered tool loop gives each tool call of a round, on its `ToolInvocation`: the round's recorder, and the
/// context and sent texts a request the tool makes filters with (`PrivacyLoopScope.nested`).
struct PrivacyRoundScope: Sendable {
    let recorder: PrivacyToolRound
    let engine: PrivacyExchange.Engine
    let context: PrivacyFilterContext
    let sent: [String]
}

/// One tool-loop request chain's filter and restore: a chat turn, a reply or compose edit job, a compose text request.
/// The request's own texts are filtered once, in the first round, and resent as sent; each later round filters only
/// its tool outputs, split at its recorder's handles, in one call; before a round is sent again (a 429 retry, a
/// resume) the chain's check runs. The answer, its thinking and the status texts the UI shows are restored against
/// every placeholder the chain carried. A connection-lost error carries the loop, so a resumed turn keeps its chain.
final class PrivacyToolLoop: Sendable {
    let reader: PrivacyExchange.Reader
    let scope: PrivacyLoopScope
    let toolCalls: PrivacyToolCall
    private let state: Mutex<State>

    private struct State {
        var context: PrivacyFilterContext
        var chain: HeldChain?
        var written: Set<PrivacyPlaceholder> = []
        var carried: PrivacyRestore.Carried
    }

    /// The chain, held under `state`'s lock. Its first round's parts hold JSON trees (`Any`), so it is not `Sendable`;
    /// it never leaves the loop, every use of it runs under the lock, and each round's parts are built there too.
    private struct HeldChain: @unchecked Sendable {
        var chain: PrivacyFilterChain
    }

    init(_ reader: PrivacyExchange.Reader, scope: PrivacyLoopScope) throws {
        self.reader = reader
        self.scope = scope
        toolCalls = try PrivacyToolCall(config: scope.engine.config)
        state = Mutex(State(context: scope.context, carried: try PrivacyRestore.Carried([], context: scope.context)))
    }

    /// Whether the first round was filtered: the request this loop is given again is a resent one.
    var started: Bool { state.withLock { $0.chain != nil } }

    /// What the chain carried, for preparing a tool call and restoring an answer.
    var carried: PrivacyRestore.Carried { state.withLock { $0.carried } }

    /// Whether the chain's requests carry the flag: every one of a continuing scope, else one with a placeholder.
    var flagged: Bool { scope.flagsEveryRequest || state.withLock { !$0.written.isEmpty } }

    /// The request's own texts filtered, all in one call: each message's `content` that is not a prompt alias, each
    /// string variable outside `PrivacyRequestFields.structural`, and each packed field's values outside its
    /// structural keys (decoded, filtered where they sit, encoded again; an empty one passes unchanged, one that is not
    /// JSON throws `packedField`). A first round past the bound is filtered once more on a fresh session context.
    func first(_ request: CompletionsRequest) throws -> CompletionsRequest {
        let messages = try state.withLock { state -> [CompletionsMessage] in
            precondition(state.chain == nil, "a chain's first round is filtered once")
            let (slots, parts) = try Self.slots(of: request.messages)
            let chain: PrivacyFilterChain
            do {
                chain = try PrivacyFilterChain(filter: scope.engine.filter, context: state.context, parts: parts, outer: scope.outer)
            } catch PrivacyFilterError.contextBound {
                guard let session = scope.session else { throw PrivacyFilterError.contextBound }
                state.context = try session.renew()
                chain = try PrivacyFilterChain(filter: scope.engine.filter, context: state.context, parts: parts, outer: scope.outer)
            }
            let messages = try Self.messages(request.messages, slots: slots, filtered: chain.first.parts)
            state.chain = HeldChain(chain: chain)
            try record(chain.first.filtered.written, in: &state)
            return messages
        }
        return request.replacingMessages(messages)
    }

    private typealias Slot = (message: Int, key: String?)

    /// Where each filtered text of `messages` sits, and the texts as the first round's parts.
    private static func slots(of messages: [CompletionsMessage]) throws -> ([Slot], [PrivacyRequestFilter.Part]) {
        var slots: [Slot] = []
        var parts: [PrivacyRequestFilter.Part] = []
        for (index, message) in messages.enumerated() {
            // An earlier answer the request resends is text whatever it starts with; only another role names a prompt.
            // A stored answer the chat resends (`contentValues`) goes with its tokens carried.
            if let values = message.contentValues {
                slots.append((index, nil))
                parts.append(.encoded(PrivacyEncodedText(text: message.content, values: values)))
            } else if message.role == "assistant" || !PrivacyRequestFields.isPromptAlias(message.content) {
                slots.append((index, nil))
                parts.append(.text(message.content))
            }
            for key in message.vars.keys.sorted() where !PrivacyRequestFields.structural.contains(key) {
                if case .encoded(let stored) = message.vars[key] {
                    // A packed field's stored texts go in its tree (below); a whole field given as one stored text
                    // would be sent unparsed, so it is refused.
                    guard PrivacyPackedFields.structuralKeys[key] == nil else { throw PrivacyFilterError.packedField }
                    slots.append((index, key))
                    parts.append(.encoded(stored))
                    continue
                }
                if let structural = PrivacyPackedFields.structuralKeys[key], let value = message.vars[key],
                   let tree = Self.packedTree(value) {
                    // A packed field its builder gives as a tree (stored texts in it encoded): filtered as the JSON
                    // part it would be parsed into, and serialized below.
                    slots.append((index, key))
                    parts.append(.json(tree, structural: structural))
                    continue
                }
                guard case .string(let text) = message.vars[key] else { continue }
                if let structural = PrivacyPackedFields.structuralKeys[key] {
                    guard !text.isEmpty else { continue }
                    guard let tree = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
                          tree is [Any] || tree is [String: Any] else {
                        throw PrivacyFilterError.packedField
                    }
                    slots.append((index, key))
                    parts.append(.json(tree, structural: structural))
                } else {
                    slots.append((index, key))
                    parts.append(.text(text))
                }
            }
        }
        return (slots, parts)
    }

    /// A packed field's tree (`.array` or `.dictionary`) as the JSON part's tree: plain values as `JSONSerialization`
    /// gives them, a stored text as its `PrivacyEncodedText`. Nil for any other value.
    private static func packedTree(_ value: JSONValue) -> Any? {
        func tree(_ value: JSONValue) -> Any {
            switch value {
            case .string(let text): return text
            case .encoded(let stored): return stored
            case .bool(let flag): return flag
            case .int(let number): return number
            case .double(let number): return number
            case .array(let items): return items.map(tree)
            case .dictionary(let object): return object.mapValues(tree)
            case .null: return NSNull()
            }
        }
        switch value {
        case .array, .dictionary: return tree(value)
        default: return nil
        }
    }

    /// `messages` with each slot's text replaced by its filtered part (a packed field encoded again, sorted keys).
    private static func messages(_ messages: [CompletionsMessage], slots: [Slot],
                                 filtered: [PrivacyRequestFilter.Part]) throws -> [CompletionsMessage] {
        var messages = messages
        for (slot, part) in zip(slots, filtered) {
            let text: String
            switch part {
            case .text(let filtered):
                text = filtered
            case .json(let tree, _):
                text = String(decoding: try JSONSerialization.data(withJSONObject: tree, options: [.sortedKeys]), as: UTF8.self)
            case .pieces, .encoded:
                preconditionFailure("a filtered part is a text or JSON part")
            }
            let message = messages[slot.message]
            if let key = slot.key {
                var vars = message.vars
                vars[key] = .string(text)
                messages[slot.message] = CompletionsMessage(role: message.role, content: message.content, vars: vars)
            } else {
                messages[slot.message] = CompletionsMessage(role: message.role, content: text, vars: message.vars)
            }
        }
        return messages
    }

    /// One later round: the round's outputs, after the ID translator, split at `recorder`'s handles and filtered in
    /// one call, then the chain's check. Returns each output as the model reads it. Throws, and nothing of the round is
    /// sent, on a handle that is missing, repeated or names no piece (`toolRoundHandles`), a bare earlier value
    /// (`frozenPrefix`), or the bound, which also replaces the session's context so its next turn starts fresh.
    func round(outputs: [String], recorder: PrivacyToolRound) throws -> [String] {
        try state.withLock { state in
            guard var held = state.chain else { preconditionFailure("a later round follows the first") }
            let parts = try recorder.parts(outputs: outputs)
            let result: (outputs: [String], filtered: PrivacyRequestFilter.Filtered)
            do {
                result = try held.chain.round(toolParts: parts)
            } catch PrivacyFilterError.contextBound {
                // With no key the old context stays; the next turn's first round renews again and fails `noKey`.
                _ = try? scope.session?.renew()
                throw PrivacyFilterError.contextBound
            }
            state.chain = held
            try record(result.filtered.written, in: &state)
            return result.outputs
        }
    }

    /// The chain's check alone, before a round is sent again (a 429 retry, a resume).
    func check() throws {
        try state.withLock { state in try state.chain?.chain.check() }
    }

    /// What a tool call of the round now starting is given: the round's recorder, and the context and sent texts a
    /// request the tool makes filters with.
    func roundScope(_ recorder: PrivacyToolRound) -> PrivacyRoundScope {
        state.withLock { state in
            PrivacyRoundScope(recorder: recorder, engine: scope.engine, context: state.context,
                              sent: scope.outer + (state.chain?.chain.sent ?? []))
        }
    }

    /// A new recorder for a round, on the scope's config.
    func recorder() -> PrivacyToolRound {
        PrivacyToolRound(config: scope.engine.config)
    }

    /// The chain's answer with its real values back, as `BackendClient.restored` restores a single request's, when the
    /// chain was flagged; an unflagged answer is read as today. The reasoning, which the chat stores and sends back, also
    /// comes in its stored form, whole whether or not it resolves.
    func restored(_ response: CompletionsResponse) throws -> CompletionsResponse {
        guard flagged else { return response }
        let carried = carried
        var restored = try BackendClient.restored(
            response,
            answer: { [reader, engine = scope.engine] in
                try PrivacyExchange.resolve(answer: $0, reader: reader, engine: engine, carried: carried)
            },
            text: { [engine = scope.engine] in try engine.restore.resolve(text: $0, carried: carried) })
        restored.privacyEncoded?.thinking = try response.thinking.map { try scope.engine.restore.encode(text: $0, carried: carried) }
        return restored
    }

    /// A text the UI shows from the stream (a status label, an error line) restored, or nil when it holds an
    /// unresolved match: it is dropped, not shown. Unflagged, it is shown as today.
    func shown(_ text: String?) -> String? {
        guard let text, flagged else { return text }
        return try? scope.engine.restore.restore(text: text, carried: carried)
    }

    /// `handler` with every text it shows restored (`shown`): an error line that does not resolve is not passed on.
    func restoring(_ handler: BackendClient.SSEEventHandler?) -> BackendClient.SSEEventHandler? {
        guard let handler else { return nil }
        return { [self] event in
            switch event {
            case .toolStarted(let status): handler(.toolStarted(restoring(status)))
            case .toolCompleted(let status): handler(.toolCompleted(restoring(status)))
            case .toolFailed(let status): handler(.toolFailed(restoring(status)))
            case .error(let text):
                if let shown = shown(text) { handler(.error(shown)) }
            case .keepalive, .final, .throttled, .throttleEnded:
                handler(event)
            }
        }
    }

    private func restoring(_ status: ToolStatusEvent) -> ToolStatusEvent {
        ToolStatusEvent(execution_id: status.execution_id, call_id: status.call_id,
                        display_label: shown(status.display_label), tool_name: status.tool_name,
                        success: status.success, elapsed_ms: status.elapsed_ms,
                        error: shown(status.error), result: shown(status.result))
    }

    private func record(_ written: [PrivacyPlaceholder], in state: inout State) throws {
        state.written.formUnion(written)
        state.carried = try PrivacyRestore.Carried(state.written, context: state.context)
    }
}
