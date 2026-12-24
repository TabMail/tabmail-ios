/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

struct DictationContextTests {
    private func message(_ role: ChatMessage.Role, _ content: String) -> ChatMessage {
        ChatMessage(role: role, content: content, timestamp: Date())
    }

    /// The screen text as one upload sends it.
    private func screenText(_ context: DictationContext) throws -> String {
        let variables = try DictationCleanup.sentVariables(context: context)
        return try #require(variables["screen_text"])
    }

    /// The prompt's markers: plain lines for what is on screen, `» ` lines for the field being
    /// dictated into, `‸` where the dictation lands (the end: it is appended). The context keeps
    /// the text without them; each upload adds them after filtering.
    @Test func laysOutThePillAsTheCleanupPromptReadsAScreen() throws {
        let context = DictationContext.chatPill(
            title: "Quarterly planning",
            header: ["From: Jordan Example <jordan@example.com>", "Subject: Quarterly planning"],
            messages: [
                message(.user, "Summarise this"),
                message(.warning, "Indexing is still running"),
                message(.agent, "Jordan asks about the roadmap."),
            ],
            input: "Reply that I'll send\nthe draft to"
        )

        #expect(context.windowTitle == "Quarterly planning")
        #expect(context.screen == """
        From: Jordan Example <jordan@example.com>
        Subject: Quarterly planning
        Me: Summarise this
        TabMail: Jordan asks about the roadmap.
        """)
        #expect(context.field == "Reply that I'll send\nthe draft to")
        let screen = try screenText(context)
        #expect(screen == """
        From: Jordan Example <jordan@example.com>
        Subject: Quarterly planning
        Me: Summarise this
        TabMail: Jordan asks about the roadmap.
        » Reply that I'll send
        » the draft to‸
        """)
    }

    /// The terms are picked from all of the pill, uncut: its title, the email's header, the chat and
    /// the input, past the cleanup's window.
    @Test func theTermsAreFromAllOfThePillUncut() throws {
        let long = String(repeating: "and so on ", count: DictationConfig.contextMaxScreenChars / 5)
        let context = DictationContext.chatPill(
            title: "Planning with Xyvora",
            header: ["From: Kaelthorne Drake"],
            messages: [message(.user, "ask Brevalle " + long)],
            input: "cc Quill"
        )

        let everyday: Set<String> = ["Planning", "with", "From", "ask", "and", "so", "on"]
        let frequencies = Dictionary(uniqueKeysWithValues: DictationContextTerms.candidates(in: context.termsText).map {
            ($0, everyday.contains($0) ? WordSeen.tenths(60) : .tenths(0))
        })
        #expect(DictationContextTerms.terms(in: context.termsText, frequencies: frequencies, excluding: [], max: DictationConfig.vocabularyMaxTerms)
            .sorted() == ["Brevalle", "Drake", "Kaelthorne", "Quill", "Xyvora"])
        let screen = try screenText(context)
        #expect(!screen.contains("Brevalle"))
    }

    @Test func anEmptyInputIsStillTheFieldWithItsCaret() throws {
        let context = DictationContext.chatPill(title: "Chat", header: [], messages: [], input: "")
        let screen = try screenText(context)
        #expect(screen == "» ‸")
    }

    /// A field ending in a new line has its caret on a line of its own.
    @Test func aFieldEndingInANewLineHasItsCaretOnTheNextLine() throws {
        let context = DictationContext.chatPill(title: "Chat", header: ["Subject: Update"], messages: [], input: "Thanks\n")
        let screen = try screenText(context)
        #expect(screen == "Subject: Update\n» Thanks\n» ‸")
    }

    @Test func theAppsLineAboutASavedTextStaysOut() {
        let context = DictationContext.chatPill(title: "Chat", header: [], messages: [
            message(.user, "Remind me"), message(.notice, "Reminder saved: Call Brevalle."), message(.agent, "Done."),
        ], input: "")
        #expect(context.screen == "Me: Remind me\nTabMail: Done.")
        #expect(!context.termsText.contains("Brevalle"))
    }

    @Test func keepsOnlyTheLatestChatTurns() {
        let messages = (0..<(DictationConfig.contextMaxChatMessages + 5)).map { message(.user, "turn \($0)") }
        let context = DictationContext.chatPill(title: "Chat", header: [], messages: messages, input: "")
        let lines = context.screen.components(separatedBy: "\n")

        #expect(lines.count == DictationConfig.contextMaxChatMessages)
        #expect(lines.first == "Me: turn 5")
    }

    /// A long chat is cut from the start: the text nearest the caret is what the cleanup needs.
    @Test func aLongScreenKeepsTheTextNearestTheCaret() throws {
        let long = String(repeating: "a", count: DictationConfig.contextMaxScreenChars)
        let context = DictationContext.chatPill(title: "Chat", header: [long], messages: [], input: "hello")

        let screen = try screenText(context)
        #expect(screen.count == DictationConfig.contextMaxScreenChars)
        #expect(screen.hasSuffix("\n» hello‸"))
    }

    /// Owner, 2026-09-28, as in TabMail Voice: the cleanup is a light pass, so it gets only about
    /// a paragraph before the caret (and at most 1.5 s, which the backend enforces, ADR-027).
    @Test func theCleanupStaysLight() throws {
        let draft = String(repeating: "Quarterly numbers are in. ", count: 200)
        let context = DictationContext.chatPill(title: "Edit draft", header: ["Subject: Update", draft], messages: [], input: "hello")

        let screen = try screenText(context)
        #expect(screen.count <= 500)
        #expect(screen.hasSuffix("\n» hello‸"))
    }
}

struct DictationCleanupTests {
    private let transcript = "ask jordan about the road map"

    /// The prompt's variables other than the transcript, which the backend adds (ADR-027): exactly
    /// the keys it accepts, all strings.
    @Test func sendsWhereTheDictationGoesAndWhatIsOnScreen() throws {
        let variables = try DictationCleanup.sentVariables(
            context: DictationContext(windowTitle: "Weekly sync", screen: "Me: hi", field: ""),
            dictionary: ["Xyvora", "Kaelthorne Drake"]
        )

        #expect(variables == [
            "app_name": "TabMail",
            "web_host": "",
            "terminal_program": "",
            "window_title": "Weekly sync",
            "screen_text": "Me: hi\n» ‸",
            // The user's dictionary, one word per line (ADR-IOS-086).
            "dictionary": "Xyvora\nKaelthorne Drake",
        ])
    }

    /// Smart Dictation off: no cleanup is sent, only the words.
    @Test func noCleanupIsSentWithSmartDictationOff() throws {
        let sent = try DictationCleanup.sent(.test(
            context: DictationContext(windowTitle: "Weekly sync", screen: "Me: hi", field: ""), dictionary: ["Xyvora"], vocabulary: ["Xyvora"]))
        #expect(sent.cleanup == nil)
        #expect(sent.vocabulary == ["Xyvora"])
        #expect(!sent.sent.flagged)
    }

    /// The backend refuses the whole dictation when a cleanup field is over its limit (ADR-027),
    /// counted in UTF-16 code units. The window title is the email's subject, which its sender
    /// chooses, so every field is cut to the limit, between characters: a title keeps its start.
    @Test func everyFieldStaysWithinTheBackendsLimit() throws {
        let limit = DictationConfig.cleanupFieldMaxUTF16
        // An emoji is two code units: one straddling the limit is left out whole.
        let title = String(repeating: "t", count: limit - 1) + "😀" + "tail"
        let words = (0..<(limit / 4)).map { "w\($0)" }
        let variables = try DictationCleanup.sentVariables(context: DictationContext(windowTitle: title, screen: "", field: ""), dictionary: words)

        #expect(variables["window_title"] == String(repeating: "t", count: limit - 1))
        #expect(variables["dictionary"]?.hasPrefix("w0\nw1\n") == true)
        for (key, value) in variables {
            #expect(value.utf16.count <= limit, "\(key)")
        }
    }

    /// A title one code unit over the limit keeps exactly the limit, its start.
    @Test func aTitleOverTheLimitKeepsExactlyTheLimit() throws {
        let limit = DictationConfig.cleanupFieldMaxUTF16
        let variables = try DictationCleanup.sentVariables(
            context: DictationContext(windowTitle: String(repeating: "t", count: limit + 1), screen: "", field: ""))
        #expect(variables["window_title"] == String(repeating: "t", count: limit))
    }

    @Test func aFieldAtTheLimitIsSentWhole() throws {
        let limit = DictationConfig.cleanupFieldMaxUTF16
        let title = String(repeating: "t", count: limit)
        let variables = try DictationCleanup.sentVariables(context: DictationContext(windowTitle: title, screen: "", field: ""))

        #expect(variables["window_title"] == title)
    }

    /// The screen text is cut to `contextMaxScreenChars` characters, but a character can be many
    /// code units: 500 letters with 40 combining marks each are 20,500.
    @Test func aScreenOfLongCharactersStaysWithinTheLimit() throws {
        let heavy = "a" + String(repeating: "\u{0301}", count: 40)
        let context = DictationContext.chatPill(title: heavy, header: [String(repeating: heavy, count: DictationConfig.contextMaxScreenChars)], messages: [], input: "")
        #expect(context.screen.utf16.count > DictationConfig.cleanupFieldMaxUTF16)

        let variables = try DictationCleanup.sentVariables(context: context)
        #expect(variables.values.allSatisfy { $0.utf16.count <= DictationConfig.cleanupFieldMaxUTF16 })
        #expect(variables["screen_text"]?.hasSuffix("» ‸") == true)
    }

    @Test func appendsTheCleanedUpTextTrimmed() {
        #expect(DictationCleanup.pasted(transcript: transcript, cleanedText: " Ask Jordan about the roadmap.\n") == "Ask Jordan about the roadmap.")
    }

    /// The backend answers `""` when its cleanup failed or ran past its deadline, and nothing from
    /// a backend without the cleanup: the transcript is appended as heard.
    @Test(arguments: ["", " \n", nil] as [String?])
    func withoutCleanedTextTheTranscriptIsAppendedAsHeard(cleanedText: String?) {
        #expect(DictationCleanup.pasted(transcript: transcript, cleanedText: cleanedText) == transcript)
    }
}
