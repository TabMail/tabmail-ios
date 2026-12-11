/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// One request chain's filtering: a turn's tool rounds, with their retries and resume. The request's own parts are
/// filtered once, in the first round, and resent exactly as they were; each later round filters only its new tool
/// outputs. Before a later round is sent, every text the chain sent before is checked against every value the
/// context holds by then, since a value found in a later tool output may stand bare in an earlier text. A bare one
/// fails the round closed: nothing of it is sent. The values found stay in the context, so the next request in the
/// scope hides them from its first round. The check only reads; a text already sent is never rewritten.
struct PrivacyFilterChain {
    let filter: PrivacyRequestFilter
    let context: PrivacyFilterContext
    /// The first round's parts, filtered.
    let first: PrivacyRequestFilter.FilteredParts
    /// Every text the chain has sent: the first round's texts and string values, then each later round's filtered
    /// tool outputs as read (a JSON output's string values).
    private(set) var sent: [String]

    /// Filters the first round: the request's parts and its scan-only texts, in one call.
    init(filter: PrivacyRequestFilter, context: PrivacyFilterContext, parts: [PrivacyRequestFilter.Part],
         scanOnly: [String] = []) throws {
        self.filter = filter
        self.context = context
        first = try filter.filter(parts: parts, scanOnly: scanOnly, context: context)
        sent = first.filtered.texts
    }

    /// Filters a later round's tool outputs with the round's scan-only texts (the full source of an excerpt a tool
    /// returned), then checks every text of the chain, these included, and throws `frozenPrefix` when one holds a known
    /// value bare. A value cued only in the round's scan-only texts stays in the context when an earlier text holds it
    /// bare, so the round fails and a retry hides it. The outputs join the chain's texts only when the round passes.
    mutating func round(toolOutputs: [String], scanOnly: [String] = []) throws
        -> (outputs: [String], filtered: PrivacyRequestFilter.Filtered) {
        let result = try filter.filter(toolOutputs: toolOutputs, scanOnly: scanOnly, sentBefore: sent, context: context)
        let texts = sent + result.filtered.texts
        guard !filter.holdsKnownValue(in: texts, context: context) else { throw PrivacyFilterError.frozenPrefix }
        sent = texts
        return result
    }

    /// The check alone, before a round is sent again (a retry, a resume): another request on a shared context may
    /// have added values since the round passed.
    func check() throws {
        guard !filter.holdsKnownValue(in: sent, context: context) else { throw PrivacyFilterError.frozenPrefix }
    }
}
