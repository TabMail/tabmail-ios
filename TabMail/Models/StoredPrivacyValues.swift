/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// A stored row whose AI texts keep each hidden value as its token (`[KIND_id]`), with the entries for those tokens in
/// one `privacyValues` column (JSON, NULL when there are none). The message header and the AI cache hold the same AI
/// fields, so one rule serves both: after every write, the row keeps its own entries plus the request's, cut to the ids
/// that stand in its AI texts as written. Every writer of these fields goes through `keepValues(adding:patterns:)`.
protocol StoredPrivacyValues {
    var privacyValues: String? { get set }
    /// The AI texts whose tokens the entries serve. The user's own words are left out: they are stored decoded.
    var privacyValueTexts: [String?] { get }
}

extension StoredPrivacyValues {
    var storedPrivacyValues: PrivacyValues { PrivacyValues(json: privacyValues) }

    /// One of this row's AI texts as a screen shows it: each token with an entry in the row's entries decoded, then each
    /// address as the email has it (`EmailFilter.exactAddresses`). Every
    /// display read of a stored AI text goes through here or `suggestionAsShown` (the readers fence).
    func shown(_ text: String?) -> String? {
        text.map { EmailFilter.exactAddresses(PrivacyStoredText.decode($0, values: storedPrivacyValues), inMarkdownLinks: false) }
    }

    /// The row's entries after a write: the request's entries (`adding`) and the row's own, an id both hold keeping the
    /// request's, then only those whose token stands in the row's AI texts now. A rewrite that drops a token drops its
    /// entry; a later write to another field keeps the entries the earlier one stored.
    mutating func keepValues(adding: PrivacyValues, patterns: PrivacyPlaceholderPatterns) {
        let texts = privacyValueTexts.compactMap { $0 }
        privacyValues = adding.merging(storedPrivacyValues).kept(in: texts, patterns: patterns).json
    }

    /// The token grammar of the bundled filter config: the one rule restore and the answer check read tokens with. A
    /// config that cannot load fails the write (ADR-IOS-123: a broken config is a filter failure, never replaced).
    static func storedPatterns() throws -> PrivacyPlaceholderPatterns {
        if let failure = StoredPatternsLoad.failure { throw failure }
        return try PrivacyExchange.Engine.bundled.get().restore.check.patterns
    }
}

/// Tests only: the bundled config's load failing, for one task. The bundled config's checksum is pinned, so no build
/// under test can fail to load it otherwise; a test sets this to prove a path does not depend on that load.
enum StoredPatternsLoad {
    @TaskLocal static var failure: PrivacyFilterError?
}

extension MessageAICache: StoredPrivacyValues {
    var privacyValueTexts: [String?] {
        [summaryBlurb, summaryTodos, reminderContent, summaryTextMessage, suggestion?.body, suggestion?.textMessage, suggestion?.changeCommand]
    }
}

extension MessageHeader: StoredPrivacyValues {
    var privacyValueTexts: [String?] {
        [summaryBlurb, summaryTodos, reminderContent, summaryTextMessage, suggestion?.body, suggestion?.textMessage, suggestion?.changeCommand]
    }
}

extension ReplyResult {
    /// This reply as shown: each token with an entry in `values` decoded, in the body, text version and change command,
    /// then its addresses exact (`withExactAddresses`).
    func decoded(with values: PrivacyValues) -> ReplyResult {
        ReplyResult(
            body: PrivacyStoredText.decode(body, values: values),
            textMessage: textMessage.map { PrivacyStoredText.decode($0, values: values) },
            changeCommand: changeCommand.map { PrivacyStoredText.decode($0, values: values) }).withExactAddresses
    }

    /// This reply, as the AI wrote it, with each address as the email has it: the body leaves as raw characters, the
    /// text version is a bubble's. The change command stays as written: a few words, no place for an address.
    var withExactAddresses: ReplyResult {
        ReplyResult(
            body: EmailFilter.exactAddresses(body, inMarkdownLinks: true),
            textMessage: textMessage.map { EmailFilter.exactAddresses($0, inMarkdownLinks: false) },
            changeCommand: changeCommand)
    }
}
