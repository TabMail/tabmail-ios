/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// ios#1902: a sent email is signed as the account it is sent from. An email's AI Suggestion is
/// written ahead of time, signed as the account the email arrived in, so it is used only in a reply
/// sent from that account:
///  1. The chat shows no ghost (and no working bubble) while its From sends from another account,
///     so neither the ghost's card nor the paperclip's carries the suggestion there.
///  2. A compose card that opens sending from another account reads no stored suggestion.
///  3. A compose card's From change from one account to another drops the suggestion it shows,
///     so Send never sends it; the stored suggestion is untouched.
/// Hosted SwiftUI views cannot be driven from a unit test, so the views' wiring is read from the
/// source (the decisions themselves run here).
@Suite("AI Suggestion follows the sending account")
@MainActor
struct SuggestionSendingAccountTests {
    private static let home = "home-account"
    private static let work = "work-account"
    private static let stored = ReplyResult(body: "Hi Alex,\n\nTuesday works.\n\nKim", textMessage: "Tuesday works")

    /// Someone else's email in the Home account with a ready AI Suggestion.
    private static func homeEmail() -> MessageHeader {
        var header = MessageHeader(
            messageId: "1", subject: "Plans", from: "Alex Doe", fromAddress: "alex@example.com",
            to: "kim@example.com", date: Date(), snippet: "snippet", folderId: "\(home):INBOX", accountId: home,
            folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = "<1@example.com>"
        header.cachedReply = stored.body
        header.replyTextMessage = stored.textMessage
        return header
    }

    // MARK: - 1. The chat's ghost

    @Test("The ghost shows only while From sends from the email's own account")
    func ghostFollowsTheSendingAccount() throws {
        let email = Self.homeEmail()
        let own = try #require(ChatReplyField.shown(newest: email, usersTurn: false, onlyTo: nil, sendingAccountId: nil),
                               "control: no pick shows the stored suggestion")
        #expect(own.body == Self.stored.body)
        #expect(ChatReplyField.shown(newest: email, usersTurn: false, onlyTo: nil, sendingAccountId: Self.home)?.body == Self.stored.body,
                "control: a pick of the email's own account shows it as before")
        #expect(ChatReplyField.shown(newest: email, usersTurn: false, onlyTo: nil, sendingAccountId: Self.work) == nil,
                "From: Work shows no suggestion signed as Home, so no card can send it")
    }

    @Test("No working bubble while From sends from another account: the suggestion being written is not for it")
    func noWorkingBubbleUnderAnotherAccount() {
        var email = Self.homeEmail()
        email.cachedReply = nil
        email.replyTextMessage = nil
        email.actionTag = .reply
        func phase(_ sending: String?) -> ChatSuggestionPhase? {
            ChatReplyField.suggestionPhase(newest: email, usersTurn: false, onlyTo: nil, sendingAccountId: sending,
                                           aiSourceEnabled: true, subscribed: true)
        }
        #expect(phase(nil) == .writing, "control: the email's own account waits for its suggestion")
        #expect(phase(Self.home) == .writing, "control: a pick of the email's own account too")
        #expect(phase(Self.work) == nil, "From: Work waits for nothing")
    }

    @Test("The chat passes its From pick to the ghost and the working bubble")
    func chatWiresItsPick() throws {
        let text = try Self.source("TabMail/Views/Chat/ChatThreadView.swift")
        #expect(Self.count("onlyTo: replyTarget.only, sendingAccountId: sender?.id,", in: text) == 2,
                "the ghost and the working bubble both read the pick")
        // The ghost's card and the paperclip's card take only the suggestion the chat shows.
        #expect(Self.count("readyReply = ChatReadyReply(message: newest, suggestion: shown, accounts: context.accounts)", in: text) == 1)
        #expect(Self.count("shown: shownSuggestion(on: newest, thread: thread), accounts: context.accounts)", in: text) == 1)
    }

    // MARK: - 2. A compose card opening from another account

    @Test("A reply card sending from another account reads no stored suggestion")
    func composeOpensWithoutAnotherAccountsSuggestion() throws {
        var read = false
        #expect(ComposeDraftGuards.suggestionToShow(
            given: nil, isReply: true, onlyToChosen: false, sendingAccountId: Self.work, replyAccountId: Self.home,
            freshSuggestion: { read = true; return Self.stored }) == nil,
                "a card sending from Work offers no suggestion signed as Home")
        #expect(!read, "the row is not consulted")
        #expect(ComposeDraftGuards.suggestionToShow(
            given: nil, isReply: true, onlyToChosen: false, sendingAccountId: Self.home, replyAccountId: Self.home,
            freshSuggestion: { Self.stored }) == Self.stored,
                "control: a card sending from the email's own account shows it as today")
        let given = ReplyResult(body: "Hi Alex,\n\nTuesday works.\n\nKim Lee, Acme", textMessage: "Tuesday works")
        #expect(ComposeDraftGuards.suggestionToShow(
            given: given, isReply: true, onlyToChosen: false, sendingAccountId: Self.work, replyAccountId: Self.home,
            freshSuggestion: { Self.stored }) == given,
                "a writer's words for the card's own account still show")

        let text = try Self.source("TabMail/Views/Compose/ComposeView.swift")
        #expect(Self.count("onlyToChosen: onlyToChosen, sendingAccountId: selectedAccount?.id, replyAccountId: replyTo?.accountId, freshSuggestion: {", in: text) == 1,
                "the card opens with its From set first, then decides")
        let from = try #require(text.range(of: "selectedAccount = resolvedAccount ?? navigationStore.accounts.first"))
        let decision = try #require(text.range(of: "sendingAccountId: selectedAccount?.id, replyAccountId: replyTo?.accountId"))
        #expect(from.upperBound < decision.lowerBound, "From is set before the suggestion is decided")
    }

    // MARK: - 3. A compose card's From change

    @Test("A From change from one account to another drops the shown suggestion; the opening From keeps it")
    func fromChangeDropsTheSuggestion() {
        #expect(ComposeDraftGuards.suggestionAfterFromChange(Self.stored, from: Self.home, to: Self.work) == nil,
                "Home to Work: the suggestion signed as Home is no longer shown, so Send cannot send it")
        #expect(ComposeDraftGuards.suggestionAfterFromChange(Self.stored, from: nil, to: Self.home) == Self.stored,
                "control: the From set as the card opens keeps it")
        #expect(ComposeDraftGuards.suggestionAfterFromChange(Self.stored, from: Self.home, to: Self.home) == Self.stored,
                "control: the same account kept")
        #expect(ComposeDraftGuards.suggestionAfterFromChange(nil, from: Self.home, to: Self.work) == nil)
    }

    @Test("The card applies the From change to its suggestion and bubble, and never stores anything there")
    func composeWiresTheFromChange() throws {
        let text = try Self.source("TabMail/Views/Compose/ComposeView.swift")
        #expect(Self.count(".onChange(of: selectedAccount) { old, new in currentSignature = new?.signature ?? \"\" fromChanged(from: old?.id, to: new?.id) }", in: text) == 1)
        let body = try Self.body(of: "private func fromChanged(from old: String?, to new: String?) {", in: text)
        #expect(body.contains("ComposeDraftGuards.suggestionAfterFromChange(shownSuggestion, from: old, to: new) == nil"))
        #expect(body.contains("shownSuggestion = nil"), "the suggestion is gone")
        #expect(body.contains("showingSuggestion = false"), "the bubble is gone: Send sends the body")
        #expect(!body.contains("storeSuggestion"), "the stored suggestion is never rewritten")
        // A recompute that lands after a From change shows only for the account it was written for.
        #expect(Self.count("if resolvedAccount?.id == account.id { shownSuggestion = result writtenEmail = result }", in: text) == 1)
    }

    // MARK: - Source

    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// The text from `signature` to the next `private` declaration in `text`.
    private static func body(of signature: String, in text: String) throws -> String {
        let start = try #require(text.range(of: signature))
        let end = try #require(text[start.upperBound...].range(of: " private "))
        return String(text[start.upperBound..<end.lowerBound])
    }
}
