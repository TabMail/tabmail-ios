/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// What the user sees when a dictation starts, for the cleanup: the chat pill's equivalent of
/// TabMail Voice's screen read. Captured once, when the dictation starts. Real text without the cleanup
/// prompt's markers: each send filters it, then marks and cuts it (`DictationCleanup.filtered`).
struct DictationContext: Sendable, Equatable {
    var windowTitle: String
    /// What is on screen above the field being dictated into, one line each, uncut.
    var screen: String
    /// The field being dictated into, as typed: dictation is appended at its end, where the caret is.
    var field: String
    /// All of it, uncut and without the markers, where the terms sent with the dictation are picked
    /// (`DictationContextTerms`).
    var termsText = ""
    /// The email the pill is about (its `messageHeader.id`): its body is read for terms too.
    var emailId: String?

    /// No context: nothing on screen and an empty field.
    static let empty = DictationContext(windowTitle: "", screen: "", field: "")

    /// The chat pill: what it is about (`header`, e.g. the email on screen, and `emailId`, that
    /// email), the latest chat turns, and the input field.
    static func chatPill(title: String, header: [String], messages: [ChatMessage], input: String, emailId: String? = nil) -> DictationContext {
        let turns = messages.suffix(DictationConfig.contextMaxChatMessages).compactMap { message -> String? in
            switch message.role {
            case .user: "Me: \(message.content)"
            case .agent: "TabMail: \(message.content)"
            case .warning, .notice, .providerError: nil
            }
        }
        return DictationContext(
            windowTitle: title, screen: (header + turns).joined(separator: "\n"), field: input,
            termsText: ([title] + header + turns + [input]).joined(separator: "\n"), emailId: emailId
        )
    }
}

/// The backend pass over a transcript: with what was on screen when the dictation started, it
/// fixes speech-recognition errors (names and terms shown on screen, capitalisation that doesn't
/// fit where the text lands) and changes nothing else. It runs in the transcription request
/// (backend ADR-027), under the backend's deadline, with the prompt `system_prompt_dictate_cleanup`
/// shared with TabMail Voice.
enum DictationCleanup {
    /// The text appended: the cleaned-up transcript, or the transcript as heard when the cleanup
    /// came back empty (it failed, or ran past the backend's deadline) or didn't run (a backend
    /// without ADR-027 answers no `cleaned_text`). A failed cleanup never costs the user their
    /// dictation.
    static func pasted(transcript: String, cleanedText: String?) -> String {
        let cleaned = (cleanedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            BackgroundSyncLogger.logDebug("[Dictation] no cleaned text (\(cleanedText == nil ? "none returned" : "empty")); using the transcript as heard")
            return transcript
        }
        BackgroundSyncLogger.logDebug("[Dictation] cleaned up (\(transcript.count) → \(cleaned.count) chars)")
        return cleaned
    }
}

/// `POST /dictation/transcribe`'s answer: the transcript, and with a `cleanup` sent, the cleaned-up
/// text (`""` when the cleanup failed; nil from a backend that doesn't run it).
struct DictationTranscription: Sendable, Equatable {
    let text: String
    let cleanedText: String?
}
