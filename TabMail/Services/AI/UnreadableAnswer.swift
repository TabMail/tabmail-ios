/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The model answered, but the app can't read the answer: no summary, tag or reply in it. The backend has already asked
/// again by itself, so a job ends with it (`ActiveAIQueue.unreadableJobs`).
struct UnreadableAnswerError: Error, LocalizedError {
    var errorDescription: String? { "The AI's answer could not be read" }
}

extension CompletionsResponse {
    /// Ends the call when an answer came that its caller can't read. Returns when none came (an error, a limit, a
    /// rejected key): asking again can still bring one.
    func refuseUnreadable() throws {
        if assistant != nil, error == nil, error_code == nil { throw UnreadableAnswerError() }
    }
}

/// The emails whose tag, summary text or reply the AI queue no longer asks for in this process, or not while their key is
/// rejected (`ActiveAIQueue.givenUp`): the views show no work on them. A value: a view takes it with the email it shows,
/// so nothing changes under a finger.
struct AIGivenUp: Equatable, Sendable {
    private(set) var tags: Set<String> = []
    private(set) var texts: Set<String> = []
    private(set) var replies: Set<String> = []

    /// `job` is over. `summarized`: its email's summary is stored, only the text message is missing: the tag still comes.
    mutating func add(_ job: ActiveAIQueue.AIJob, summarized: Bool = false) {
        switch job.jobType {
        case .summary:
            texts.insert(job.headerId)
            // A tag is chosen from the summary: without one no tag comes either.
            if !summarized { tags.insert(job.headerId) }
        case .action: tags.insert(job.headerId)
        case .reply: replies.insert(job.headerId)
        }
    }

    var ids: Set<String> { tags.union(texts).union(replies) }
}
