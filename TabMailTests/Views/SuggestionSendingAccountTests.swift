/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ios#1902: a sent email is signed as the account it is sent from. An email's AI Suggestion is
/// written ahead of time, signed as the account the email arrived in, so it is used only in a reply
/// sent from that account:
///  1. The chat shows no ghost (and no working bubble) while its From sends from another account,
///     so neither the ghost's card nor the paperclip's carries the suggestion there.
///  2. A compose card that opens sending from another account reads no stored suggestion.
///  3. A compose card's From change from one account to another drops the suggestion it shows,
///     so Send never sends it; the stored suggestion is untouched.
/// The rows inside compose's scroll view cannot be read reliably from a hosted test (memory 128), so the
/// views' wiring is read from the source (the decisions themselves run here).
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
                                           aiSourceEnabled: true, subscribed: true, givenUp: AIGivenUp())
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
        #expect(ComposeDraftGuards.suggestionToShow(
            given: given, isReply: true, onlyToChosen: false, sendingAccountId: nil, replyAccountId: Self.home,
            freshSuggestion: { Self.stored }) == nil,
                "Home is gone: the suggestion signed as Home is not offered to the account the user will pick")

        let text = try Self.source("TabMail/Views/Compose/ComposeView.swift")
        #expect(Self.count("onlyToChosen: onlyToChosen, sendingAccountId: selectedAccount?.id, replyAccountId: replyTo?.accountId, freshSuggestion: {", in: text) == 1,
                "the card opens with its From set first, then decides")
        let from = try #require(text.range(of: "selectedAccount = ComposeDraftGuards.openingAccount( resolved: resolvedAccount, replyAccountId: replyTo?.accountId, accounts: navigationStore.accounts)"))
        let decision = try #require(text.range(of: "sendingAccountId: selectedAccount?.id, replyAccountId: replyTo?.accountId"))
        #expect(from.upperBound < decision.lowerBound, "From is set before the suggestion is decided")
    }

    /// #1622: a reply never opens on another account than its email's; only a new email takes the first.
    @Test("A card given no account opens on its email's own account, a new email on the first; with the email's account gone, on none")
    func openingAccount() {
        var home = Account(emailAddress: "home@example.com", displayName: "Home", provider: .imap)
        home.id = Self.home
        var work = Account(emailAddress: "work@example.com", displayName: "Work", provider: .imap)
        work.id = Self.work
        func opens(_ resolved: Account?, reply: String?, _ accounts: [Account]) -> String? {
            ComposeDraftGuards.openingAccount(resolved: resolved, replyAccountId: reply, accounts: accounts)?.id
        }
        #expect(opens(nil, reply: Self.home, [work]) == nil, "the email's account is gone: never Work")
        #expect(opens(nil, reply: Self.home, [work, home]) == Self.home, "the email's account, not the first")
        #expect(opens(work, reply: Self.home, [home, work]) == Self.work, "the account given wins")
        #expect(opens(nil, reply: nil, [work, home]) == Self.work, "a new email: the first")
        #expect(opens(nil, reply: nil, []) == nil)
    }

    /// #1904: the answer is signed as the account it was asked from. No test can drive the compose
    /// card's SwiftUI controls here (`ghostCardRecompute`), so the wiring is pinned.
    @Test("From cannot change while the AI edits or recomputes")
    func fromIsHeldWhileTheAIWrites() throws {
        let url = FixedDateFormatFenceTests.repositoryRoot().appendingPathComponent("TabMail/Views/Compose/ComposeView.swift")
        let code = String(FixedDateFormatFenceTests.codeOnly(try String(contentsOf: url, encoding: .utf8), keepStrings: true))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(Self.count("fromPickerButton .disabled(aiWorking || isRecomputing)", in: code) == 1)
        #expect(Self.count("fromPickerButton", in: code) == 2, "declared once, shown once")
    }

    /// #1904: a From that takes no tap says so by its look.
    @Test("From is drawn fainter while it takes no tap", arguments: [UIUserInterfaceStyle.light, .dark])
    func heldFromLooksInactive(_ style: UIUserInterfaceStyle) throws {
        var home = Account(emailAddress: "home@example.com", displayName: "Home", provider: .imap)
        home.id = Self.home
        let free = try Self.strongestInk(of: home, held: false, style)
        let held = try Self.strongestInk(of: home, held: true, style)
        #expect(free > 0.8, "control: the address is drawn in full strength, \(free)")
        #expect(held > 0.05, "control: the address is still drawn, \(held)")
        #expect(held < free * 0.7, "held \(held), free \(free)")
    }

    /// How far the strongest pixel of a drawn From is from its background, 0 to 1.
    private static func strongestInk(of account: Account, held: Bool, _ style: UIUserInterfaceStyle) throws -> CGFloat {
        let picker = AccountFromPicker(accounts: [account], selection: .constant(account)) { Text(account.emailAddress) }
            .disabled(held)
            .environment(\.colorScheme, style == .dark ? .dark : .light)
        let image = try #require(ImageRenderer(content: picker.padding(8).background(style == .dark ? Color.black : .white)).cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height)
        let context = try #require(CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.flush()
        let strongest = try #require(style == .dark ? pixels.max() : pixels.min().map { 255 - $0 })
        return CGFloat(strongest) / 255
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
