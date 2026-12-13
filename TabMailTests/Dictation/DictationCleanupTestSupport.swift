/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
@testable import TabMail

extension DictationCleanup {
    /// What one upload of `prepared` sends, filtered with a fresh exchange as `BackendClient.transcribeDictation`
    /// filters it: the fakes that stand in for the backend record this.
    static func sent(_ prepared: Prepared) throws -> Filtered {
        try filtered(prepared, by: PrivacyExchange.fresh(.text, scanOnly: prepared.scanOnly))
    }

    /// The cleanup's variables an upload of `context` and `dictionary` sends, Smart Dictation on.
    static func sentVariables(context: DictationContext, dictionary: [String] = []) throws -> [String: String] {
        let prepared = Prepared(context: context, dictionary: dictionary, vocabulary: dictionary, emailBody: nil, sendsCleanup: true)
        return try sent(prepared).cleanup ?? [:]
    }
}

extension DictationCleanup.Prepared {
    /// A dictation's inputs for a test: by default no context, no words, and no cleanup.
    static func test(
        context: DictationContext = .empty, dictionary: [String] = [], vocabulary: [String] = [], emailBody: String? = nil,
        sendsCleanup: Bool = false
    ) -> Self {
        Self(context: context, dictionary: dictionary, vocabulary: vocabulary, emailBody: emailBody, sendsCleanup: sendsCleanup)
    }
}
