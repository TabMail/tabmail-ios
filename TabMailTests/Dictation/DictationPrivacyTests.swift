/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
@testable import TabMail

/// The privacy filter on dictation's requests: the transcription upload and the long-dictation polish.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. A value the filter hides leaves in no field of either request: not in the cleanup's variables, not in the
///     vocabulary, not in the polish's joined text, wherever it was cued (any sent text, or the email's body, which is
///     never sent).
///  2. The cleanup prompt's markers sit around the filtered field: no marker lands inside a placeholder.
///  3. Each field's limit holds on the filtered text, and a cut never splits a placeholder; the request is flagged only
///     when what it sends, once cut, carries one.
///  4. A vocabulary or dictionary entry that equals, holds or is a word of a hidden value is left out.
///  5. A cleaned-up text holding a placeholder counts as no cleanup; the polish's reply comes back with its real values,
///     and one that cannot be restored is an error.
///  6. A filter failure sends nothing.
/// The request bodies a fake endpoint received.
private final class Bodies: Sendable {
    let data = Mutex<[Data]>([])
}

struct DictationPrivacyTests {
    static let codeText = "Your verification code is 482193."
    static let code = "482193"
    private let flac = FLACEncoder.encode(pcm16Mono: Data(repeating: 1, count: 320), sampleRate: 16_000)

    static func placeholders(in text: String) -> [String] {
        PrivacySingleShotTests.placeholders(in: text)
    }

    /// A transcription endpoint that records each request's body and answers `answer(body)`.
    private static func backend(_ bodies: Bodies, answer: @escaping @Sendable ([String: Any]) -> String = { _ in #"{"text":"send it"}"# })
        -> FakeHTTP.Scenario {
        let http = FakeHTTP.Scenario()
        http.register(path: "/dictation/transcribe", method: "POST") { request in
            let body = request.body ?? Data()
            bodies.data.withLock { $0.append(body) }
            let object = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            return .json(raw: answer(object))
        }
        return http
    }

    static func object(_ data: Data?) throws -> [String: Any] {
        let bytes = try #require(data)
        let parsed = try JSONSerialization.jsonObject(with: bytes)
        return try #require(parsed as? [String: Any])
    }

    // MARK: - 1. What leaves

    /// A code cued on screen is hidden in every field it appears in, the request is flagged, and the field's markers
    /// sit around the placeholder.
    @Test func aCuedCodeLeavesInNoFieldOfTheUpload() async throws {
        let bodies = Bodies()
        let http = Self.backend(bodies)
        let prepared = DictationCleanup.Prepared.test(
            context: DictationContext(windowTitle: "Code \(Self.code)", screen: "Me: \(Self.codeText)", field: "send \(Self.code) to"),
            dictionary: ["Xyvora"], vocabulary: ["Xyvora", Self.code], sendsCleanup: true)

        _ = try await BackendClient(llmSession: http.session, isAIOff: { false }).transcribeDictation(flac: flac, language: nil, prepared: prepared)

        let data = try #require(bodies.data.withLock { $0.first })
        #expect(!String(decoding: data, as: UTF8.self).contains(Self.code))
        let body = try Self.object(data)
        #expect(body["redacted_placeholders"] as? Bool == true)
        #expect(body["vocabulary"] as? [String] == ["Xyvora"])
        let cleanup = try #require(body["cleanup"] as? [String: String])
        let title = try #require(cleanup["window_title"])
        let screen = try #require(cleanup["screen_text"])
        let placeholder = try #require(Self.placeholders(in: screen).first)
        #expect(title == "Code \(placeholder)")
        #expect(screen == "Me: Your verification code is \(placeholder).\n» send \(placeholder) to‸")
        #expect(cleanup["dictionary"] == "Xyvora")
    }

    /// The email's body is never sent, but a value cued there is hidden where the field repeats it bare, and a term
    /// that is that value is left out of the vocabulary.
    @Test func aValueCuedInTheEmailBodyIsHiddenInTheField() throws {
        let sent = try DictationCleanup.sent(.test(
            context: DictationContext(windowTitle: "Chat", screen: "", field: "the number is \(Self.code)"),
            vocabulary: [Self.code, "Brevalle"], emailBody: "Hello. \(Self.codeText)", sendsCleanup: true))

        let screen = try #require(sent.cleanup?["screen_text"])
        #expect(!screen.contains(Self.code))
        #expect(Self.placeholders(in: screen).count == 1)
        #expect(sent.vocabulary == ["Brevalle"])
        #expect(sent.sent.flagged)
    }

    /// The upload is checked against the email's body, which it never sends: a code cued only there leaves in no
    /// field.
    @Test func theUploadIsCheckedAgainstTheEmailBody() async throws {
        let bodies = Bodies()
        let http = Self.backend(bodies)
        let prepared = DictationCleanup.Prepared.test(
            context: DictationContext(windowTitle: "Chat", screen: "", field: "the number is \(Self.code)"),
            vocabulary: [Self.code, "Xyvora"], emailBody: Self.codeText, sendsCleanup: true)

        _ = try await BackendClient(llmSession: http.session, isAIOff: { false }).transcribeDictation(flac: flac, language: nil, prepared: prepared)

        let data = try #require(bodies.data.withLock { $0.first })
        #expect(!String(decoding: data, as: UTF8.self).contains(Self.code))
        let body = try Self.object(data)
        #expect(body["redacted_placeholders"] as? Bool == true)
        #expect(body["vocabulary"] as? [String] == ["Xyvora"])
    }

    /// The polish is checked against the email's body too, and its reply comes back with the value.
    @Test func thePolishIsCheckedAgainstTheEmailBody() async throws {
        let http = FakeHTTP.Scenario()
        let bodies = Bodies()
        http.register(path: "/completions/chat", method: "POST") { request in
            bodies.data.withLock { $0.append(request.body ?? Data()) }
            let message = ((try? JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: Any])?["messages"] as? [[String: Any]])?.first
            let placeholder = Self.placeholders(in: (message?["dictation"] as? String) ?? "").first ?? ""
            return PrivacySingleShotTests.finalEvent(["assistant": "Send \(placeholder) now."])
        }
        let polish = await DictationController.backendPolish(BackendClient(llmSession: http.session, isAIOff: { false }))
        let prepared = DictationCleanup.Prepared.test(
            context: DictationContext(windowTitle: "Chat", screen: "", field: ""), emailBody: Self.codeText, sendsCleanup: true)

        let reply = try await polish("send \(Self.code) now", prepared)

        #expect(reply == "Send \(Self.code) now.")
        let data = try #require(bodies.data.withLock { $0.first })
        #expect(!String(decoding: data, as: UTF8.self).contains(Self.code))
    }

    /// A flagged upload's cleaned-up text with no placeholder in it is pasted as the backend wrote it.
    @Test func aCleanCleanedTextFromAFlaggedUploadIsKept() async throws {
        let bodies = Bodies()
        let http = Self.backend(bodies) { _ in #"{"text":"send the code","cleaned_text":"Send the code now."}"# }
        let prepared = DictationCleanup.Prepared.test(
            context: DictationContext(windowTitle: "Chat", screen: "Me: \(Self.codeText)", field: ""), sendsCleanup: true)

        let transcription = try await BackendClient(llmSession: http.session, isAIOff: { false }).transcribeDictation(flac: flac, language: nil, prepared: prepared)

        let data = try #require(bodies.data.withLock { $0.first })
        let body = try Self.object(data)
        #expect(body["redacted_placeholders"] as? Bool == true)
        #expect(transcription == DictationTranscription(text: "send the code", cleanedText: "Send the code now."))
    }

    /// With nothing to hide the cleanup is today's, byte for byte, and the request is not flagged.
    @Test func nothingToHideSendsTheCleanupAsBefore() throws {
        let sent = try DictationCleanup.sent(.test(
            context: DictationContext(windowTitle: "Weekly sync", screen: "Me: hi", field: "Thanks\nsee you"),
            dictionary: ["Xyvora"], vocabulary: ["Xyvora", "Brevalle"], sendsCleanup: true))

        #expect(sent.cleanup?["screen_text"] == "Me: hi\n» Thanks\n» see you‸")
        #expect(sent.cleanup?["window_title"] == "Weekly sync")
        #expect(sent.vocabulary == ["Xyvora", "Brevalle"])
        #expect(!sent.sent.flagged)
    }

    // MARK: - 2. Markers

    /// The markers are placed through the filter's offset map: a line start right after a hidden value gets its `» `
    /// after the placeholder, and the caret after a value at the field's end follows its placeholder.
    @Test func theMarkersSitAroundTheFilteredField() throws {
        let sent = try DictationCleanup.sent(.test(
            context: DictationContext(windowTitle: "Chat", screen: "", field: "\(Self.codeText)\nresend \(Self.code)"), sendsCleanup: true))

        let screen = try #require(sent.cleanup?["screen_text"])
        let placeholder = try #require(Self.placeholders(in: screen).first)
        #expect(screen == "» Your verification code is \(placeholder).\n» resend \(placeholder)‸")
    }

    // MARK: - 3. Limits and the flag

    /// A placeholder straddling a field's limit is dropped whole, and a request whose only placeholder was cut away is
    /// not flagged.
    @Test func aCutNeverSplitsAPlaceholderAndTheFlagFollowsWhatIsKept() throws {
        let limit = DictationConfig.cleanupFieldMaxUTF16
        let prefix = String(repeating: "t", count: limit - Self.codeText.utf16.count + 2) + " "
        let sent = try DictationCleanup.sent(.test(
            context: DictationContext(windowTitle: prefix + Self.codeText, screen: "", field: ""), sendsCleanup: true))

        let title = try #require(sent.cleanup?["window_title"])
        #expect(title.utf16.count <= limit)
        #expect(!title.contains(Self.code))
        #expect(!title.contains("["))
        #expect(title == prefix + "Your verification code is ")
        #expect(!sent.sent.flagged)
    }

    /// The screen text is cut after filtering, keeping its end: a placeholder longer than its value stays whole, and the
    /// text stays within the window.
    @Test func theScreenIsCutAfterFilteringKeepingTheCaret() throws {
        let filler = String(repeating: "a", count: DictationConfig.contextMaxScreenChars)
        let sent = try DictationCleanup.sent(.test(
            context: DictationContext(windowTitle: "Chat", screen: filler + " " + Self.codeText, field: "ok"), sendsCleanup: true))

        let screen = try #require(sent.cleanup?["screen_text"])
        #expect(screen.count <= DictationConfig.contextMaxScreenChars)
        #expect(screen.hasSuffix("\n» ok‸"))
        let placeholder = try #require(Self.placeholders(in: screen).first)
        #expect(screen.contains("code is \(placeholder)."))
        #expect(sent.sent.flagged)
    }

    // MARK: - 4. Vocabulary and dictionary

    /// An entry equal to a hidden value, holding one, or a word of one is left out of the vocabulary and the cleanup's
    /// dictionary; the others stay, in order.
    @Test func entriesThatAreOrHoldOrArePartOfAValueAreLeftOut() throws {
        let password = "Xk7/mQ2p9"
        let words = ["Xyvora", Self.code, "AB\(Self.code)", "mQ2p9", "Brevalle"]
        let sent = try DictationCleanup.sent(.test(
            context: DictationContext(windowTitle: "Chat", screen: "Me: \(Self.codeText)", field: ""),
            dictionary: words, vocabulary: words, emailBody: "Password: \(password)", sendsCleanup: true))

        #expect(sent.vocabulary == ["Xyvora", "Brevalle"])
        #expect(sent.cleanup?["dictionary"] == "Xyvora\nBrevalle")
    }

    /// With Smart Dictation off no cleanup is sent, but the vocabulary is still judged against the context and the
    /// email's body.
    @Test func smartDictationOffStillLeavesOutHiddenValues() throws {
        let sent = try DictationCleanup.sent(.test(vocabulary: [Self.code, "Xyvora"], emailBody: Self.codeText))

        #expect(sent.cleanup == nil)
        #expect(sent.vocabulary == ["Xyvora"])
        #expect(!sent.sent.flagged)
    }

    @Test(arguments: [
        ("mQ2p9", "Xk7/mQ2p9", true),
        ("Xk7", "Xk7/mQ2p9", true),
        ("AB482193", "482193", true),
        ("Q2p", "Xk7/mQ2p9", false),
        ("Xyvora", "482193", false),
        ("", "482193", false),
    ])
    func anEntryIsAWordOfAValueOnlyAtItsEdges(entry: String, original: String, holds: Bool) {
        #expect(DictationCleanup.holds(entry, original) == holds)
    }

    // MARK: - 5. Answers

    /// A cleaned-up text holding the placeholder the upload carried, or one the upload never carried, is no cleanup:
    /// `""`, so the transcript is pasted.
    @Test(arguments: [true, false])
    func aCleanedTextHoldingAPlaceholderIsNoCleanup(carried: Bool) async throws {
        let bodies = Bodies()
        let http = Self.backend(bodies) { body in
            let screen = ((body["cleanup"] as? [String: String])?["screen_text"]) ?? ""
            let placeholder = carried ? (Self.placeholders(in: screen).first ?? "") : "[CODE_zz9zz]"
            return #"{"text":"send the code","cleaned_text":"Send \#(placeholder) now."}"#
        }
        let prepared = DictationCleanup.Prepared.test(
            context: DictationContext(windowTitle: "Chat", screen: "Me: \(Self.codeText)", field: ""), sendsCleanup: true)

        let transcription = try await BackendClient(llmSession: http.session, isAIOff: { false }).transcribeDictation(flac: flac, language: nil, prepared: prepared)

        #expect(transcription == DictationTranscription(text: "send the code", cleanedText: ""))
        #expect(DictationCleanup.pasted(transcript: transcription.text, cleanedText: transcription.cleanedText) == "send the code")
    }

    /// The polish's request is filtered and flagged, its joined text too, and its reply comes back with the real value.
    @Test func thePolishIsFilteredAndItsReplyRestored() async throws {
        let http = FakeHTTP.Scenario()
        let bodies = Mutex<[Data]>([])
        http.register(path: "/completions/chat", method: "POST") { request in
            bodies.withLock { $0.append(request.body ?? Data()) }
            let message = ((try? JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: Any])?["messages"] as? [[String: Any]])?.first
            let placeholder = Self.placeholders(in: (message?["dictation"] as? String) ?? "").first ?? ""
            return PrivacySingleShotTests.finalEvent(["assistant": "Send \(placeholder) now."])
        }
        let polish = await DictationController.backendPolish(BackendClient(llmSession: http.session, isAIOff: { false }))
        let prepared = DictationCleanup.Prepared.test(
            context: DictationContext(windowTitle: "Chat", screen: "Me: \(Self.codeText)", field: ""), sendsCleanup: true)

        let reply = try await polish("send \(Self.code) now", prepared)

        #expect(reply == "Send \(Self.code) now.")
        let data = try #require(bodies.withLock { $0.first })
        #expect(!String(decoding: data, as: UTF8.self).contains(Self.code))
        let body = try Self.object(data)
        #expect(body["redacted_placeholders"] as? Bool == true)
    }

    /// A polish reply holding a placeholder its request never carried is an error: the chunks' cleanups are pasted.
    @Test func anUnresolvedPolishReplyIsAnError() async throws {
        let http = FakeHTTP.Scenario()
        http.register(path: "/completions/chat", method: "POST") { _ in
            PrivacySingleShotTests.finalEvent(["assistant": "Send [CODE_zz9zz] now."])
        }
        let polish = await DictationController.backendPolish(BackendClient(llmSession: http.session, isAIOff: { false }))

        await #expect(throws: PrivacyFilterError.unresolvedAnswer) {
            _ = try await polish("send \(Self.code) now", .test(
                context: DictationContext(windowTitle: "Chat", screen: "Me: \(Self.codeText)", field: ""), sendsCleanup: true))
        }
    }

    // MARK: - 6. Failure

    /// A filter failure (here, more values than one request's context holds) throws before the upload: nothing is
    /// sent.
    @Test func aFilterFailureSendsNothing() async throws {
        let bodies = Bodies()
        let http = Self.backend(bodies)
        let entries = PrivacyFilterConfig.bundled.map(\.context.maximumEntries)
        let field = (0...(try entries.get())).map { "Your verification code is \(100_000 + $0)." }.joined(separator: " ")

        await #expect(throws: PrivacyFilterError.contextBound) {
            _ = try await BackendClient(llmSession: http.session, isAIOff: { false }).transcribeDictation(
                flac: flac, language: nil,
                prepared: .test(context: DictationContext(windowTitle: "Chat", screen: "", field: field), sendsCleanup: true))
        }
        #expect(bodies.data.withLock { $0.isEmpty })
    }
}
