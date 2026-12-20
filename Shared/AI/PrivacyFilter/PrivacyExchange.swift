/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// One request's privacy filter and restore, made fresh by the operation that sends the request and reads its answer
/// (a summary, an action vote, a knowledge base refine, a rule update). It owns a fresh context, so it is never
/// shared between requests: each vote of a multi-vote action makes its own.
struct PrivacyExchange: Sendable {
    /// How the caller reads the answer. A JSON answer is decoded first, by the caller's own reader, and each decoded
    /// string is restored, so a value holding `"` or `\` keeps its exact characters.
    enum Reader: Sendable {
        case text
        /// The caller's own decode of the answer text into a JSON object or array, nil when it is not one.
        case json(@Sendable (String) -> Any?)
    }

    /// What a request sent, which its answer is restored against.
    struct Sent: Sendable {
        let carried: PrivacyRestore.Carried
        /// Whether the request carries a placeholder this exchange issued: the request's flag (one request is flagged
        /// only when it carries one).
        var flagged: Bool { !carried.placeholders.isEmpty }
    }

    /// The filter and restore built once from the bundled config, shared by every exchange, and where a new context's
    /// key comes from.
    struct Engine: Sendable {
        let config: PrivacyFilterConfig
        let filter: PrivacyRequestFilter
        let restore: PrivacyRestore
        /// The signed-in account's key (`PrivacyKeyStore.current`), read when each context starts; tests give a fixed one.
        let key: @Sendable () throws -> PrivacyKey

        init(config: PrivacyFilterConfig, key: @escaping @Sendable () throws -> PrivacyKey) throws {
            self.config = config
            filter = try PrivacyRequestFilter(config: config)
            restore = try PrivacyRestore(config: config)
            self.key = key
        }

        static let bundled: Result<Engine, PrivacyFilterError> = PrivacyFilterConfig.bundled.flatMap { config in
            Result { try Engine(config: config, key: PrivacyKeyStore.current) }
                .mapError { $0 as? PrivacyFilterError ?? .invalidConfig("engine") }
        }

        /// A fresh context on the signed-in account's key; no key is `noKey`, and nothing is sent.
        func context() throws -> PrivacyFilterContext {
            PrivacyFilterContext(config: config, key: try key())
        }
    }

    let reader: Reader
    let engine: Engine
    let context: PrivacyFilterContext
    /// Texts the request does not send but whose cued values it hides wherever the request repeats them: the email
    /// a request's stored summary was written from, when the summary repeats a value without its label.
    let scanOnly: [String]

    init(reader: Reader, engine: Engine, scanOnly: [String] = []) throws {
        self.reader = reader
        self.engine = engine
        self.scanOnly = scanOnly
        context = try engine.context()
    }

    /// A fresh exchange on the bundled engine. A bundled config that cannot be read fails every request.
    static func fresh(_ reader: Reader, scanOnly: [String] = []) throws -> PrivacyExchange {
        try PrivacyExchange(reader: reader, engine: try Engine.bundled.get(), scanOnly: scanOnly)
    }

    /// Filters a request's texts, every one in a single filter call so that a value cued in one is hidden in all,
    /// with this exchange's scan-only texts as further cue sources.
    func filter(texts: [String]) throws -> (texts: [String], sent: Sent) {
        try filter(texts: texts.map(PrivacyRequestText.fresh))
    }

    /// `filter(texts:)` with each text marked fresh or encoded: an encoded text's vouched tokens go out as written and
    /// are carried, so the answer restores them (`PrivacyRequestText`).
    func filter(texts: [PrivacyRequestText]) throws -> (texts: [String], sent: Sent) {
        let filtered = try engine.filter.filter(texts: texts.map(\.text), regions: texts.map(\.regions), scanOnly: scanOnly,
                                                context: context)
        return (filtered.texts, try sent(carrying: Set(filtered.written)))
    }

    /// `filter(texts:)` for a request that marks and cuts its filtered texts before it sends them (a dictation's
    /// cleanup): the filter's whole result, with each text's offset map and every placeholder written. `sent(carrying:)`
    /// then gives what the request carries once cut.
    func filtered(texts: [String]) throws -> PrivacyRequestFilter.Filtered {
        try engine.filter.filter(texts: texts, scanOnly: scanOnly, context: context)
    }

    /// What a request sent that carries exactly `placeholders`, each one this exchange's filter wrote.
    func sent(carrying placeholders: Set<PrivacyPlaceholder>) throws -> Sent {
        Sent(carried: try PrivacyRestore.Carried(placeholders, context: context))
    }

    /// Every original this exchange's context holds, and every value its scan-only texts' detections find, each as
    /// written and as read: what a request leaves out rather than sends where the filter cannot hide it (a dictation's
    /// vocabulary entry that is a word of a value). Reads the context and never changes it.
    func originals() -> Set<String> {
        let map = context.snapshot
        var originals = Set((Array(map.byOriginal.keys) + Array(map.bySpread.keys)).map { String(decoding: $0, as: UTF16.self) })
        for detection in engine.filter.scanned(scanOnly) {
            originals.insert(detection.original)
            if let spread = detection.spread { originals.insert(spread) }
        }
        return originals
    }

    /// Every message's variables with each string variable filtered, structural keys (`PrivacyRequestFields`) and
    /// non-string values untouched, all messages in one filter call.
    func filter<Value>(messages: [[String: Value]], string: (Value) -> String?, value: (String) -> Value) throws
        -> (messages: [[String: Value]], sent: Sent) {
        try filter(messages: messages, text: { string($0).map(PrivacyRequestText.fresh) }, value: value)
    }

    /// `filter(messages:string:value:)` with each string variable marked fresh or encoded by `text`; every variable
    /// `text` gives a text is written back with `value` of its filtered text.
    func filter<Value>(messages: [[String: Value]], text: (Value) -> PrivacyRequestText?, value: (String) -> Value) throws
        -> (messages: [[String: Value]], sent: Sent) {
        var slots: [(message: Int, key: String, text: PrivacyRequestText)] = []
        for (index, variables) in messages.enumerated() {
            for key in variables.keys.sorted() where !PrivacyRequestFields.structural.contains(key) {
                if let text = variables[key].flatMap(text) { slots.append((index, key, text)) }
            }
        }
        let (texts, sent) = try filter(texts: slots.map(\.text))
        var filtered = messages
        for (slot, text) in zip(slots, texts) { filtered[slot.message][slot.key] = value(text) }
        return (filtered, sent)
    }

    /// A text answer restored, or `unresolvedAnswer`.
    func restore(text answer: String, sent: Sent) throws -> String {
        try resolve(text: answer, sent: sent).restored
    }

    /// `restore(text:sent:)` with the stored form beside it.
    func resolve(text answer: String, sent: Sent) throws -> PrivacyRestore.Resolution {
        try engine.restore.resolve(text: answer, carried: sent.carried)
    }

    /// The answer as the caller's reader reads it, restored. A JSON answer comes back re-encoded for the caller's
    /// parser; one the caller's own reader cannot decode comes back nil (no answer), so its placeholders never reach
    /// the caller.
    func restore(answer: String, sent: Sent) throws -> String? {
        try resolve(answer: answer, sent: sent)?.restored
    }

    /// `restore(answer:sent:)` with the stored form beside it: what a caller that stores the answer reads.
    func resolve(answer: String, sent: Sent) throws -> PrivacyRestore.Resolution? {
        try Self.resolve(answer: answer, reader: reader, engine: engine, carried: sent.carried)
    }

    /// `resolve(answer:sent:)` for `reader` on `engine`: a tool loop's answer (`PrivacyToolLoop`), whose chain holds
    /// its own context. A JSON answer's two forms are each re-encoded the same way, so the caller's parser reads both.
    static func resolve(answer: String, reader: Reader, engine: Engine, carried: PrivacyRestore.Carried) throws -> PrivacyRestore.Resolution? {
        switch reader {
        case .text:
            return try engine.restore.resolve(text: answer, carried: carried)
        case .json(let read):
            guard let object = read(answer) else { return nil }
            let resolved = try engine.restore.resolve(jsonObject: object, answer: answer, carried: carried)
            guard let restored = json(resolved.restored), let encoded = json(resolved.encoded) else { return nil }
            return PrivacyRestore.Resolution(restored: restored, encoded: PrivacyEncodedText(text: encoded, values: resolved.values))
        }
    }

    /// A JSON tree as text. Slashes stay as written: a caller may send this text again (a compose edit's history), and
    /// a link the filter must find again reads `https://`, not `https:\/\/`.
    private static func json(_ object: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// The request variables the filter never touches: the structure the backend reads, never a value from the
/// user's mail. Every other string variable is filtered, so a new plain variable is covered without being listed.
enum PrivacyRequestFields {
    static let structural: Set<String> = [
        "role", "content", "mode", "email_date", "email_day_of_week", "is_noreply_address", "has_unsubscribe_link",
        "recipient_status", "time_stamp", "current_time", "related_date",
    ]

    /// The request flag's key: the request carries placeholders the backend's instruction explains.
    static let flagKey = "redacted_placeholders"

    /// The user turns' prompt aliases; every `system_prompt_` name is one too.
    static let userPromptAliases: Set<String> = ["chat_converse", "compose_edit"]
    static let systemPromptPrefix = "system_prompt_"

    /// Whether a message's `content` names a prompt the backend fills (structure, never touched). Any other content
    /// is text, an earlier answer a chat resends, and is filtered.
    static func isPromptAlias(_ content: String) -> Bool {
        content.hasPrefix(systemPromptPrefix) || userPromptAliases.contains(content)
    }
}
