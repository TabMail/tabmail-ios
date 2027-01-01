/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ios#2433: the links in a chat bubble's text.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. A web address shows as its whole site, never cut, with "/…" for the rest; the site is the one that opens, and it
///     stands apart from the words beside it.
///  2. An address that could read as another stays plain text, and so does one the email's own screen would not open.
///  3. A tap opens an address of the email itself, whole, that leads to the shown site; without one it opens the email.
///  4. Nothing opens once the user left the chat or tapped something else while the email was being read.
@Suite("Links in a chat bubble")
struct ChatBubbleLinksTests {
    private static let long = "https://accounts.example.com/confirm?user=1042&token=9f86d081884c7d659a2feaa0c55ad015"

    /// What is drawn, with the two marks around each site.
    private static func drawn(_ text: String, linkColor: Color? = nil) -> String {
        String(ChatBubbleLinks(text).shown(linkColor: linkColor).characters)
    }

    /// The words of it, without those marks.
    private static func shown(_ text: String) -> String { drawn(text).filter { !"\u{2066}\u{2069}".contains($0) } }

    // MARK: - What shows

    @Test("A bubble shows the site of an address, and every other word as written", arguments: [
        ("Confirm here: \(long) by Friday.", "Confirm here: accounts.example.com/… by Friday."),
        ("See https://example.com", "See example.com"),
        ("See https://example.com/", "See example.com"),
        ("See http://example.com:8080/a.", "See example.com:8080/…."),
        ("See https://example.com?a=1", "See example.com/…"),
        ("See https://example.com#top", "See example.com/…"),
        // The site that opens is what follows the last "@".
        ("Go to https://bank.example.com@other.example.net/login", "Go to other.example.net/…"),
        ("Go to https://bank.example.com:443@other.example.net", "Go to other.example.net"),
        ("Go to https://xn--bnk-ela.example.com/a", "Go to xn--bnk-ela.example.com/…"),
        ("Write to mailto:sam@example.com?subject=Hi", "Write to sam@example.com"),
        // A link with its own words keeps them, with the site behind.
        ("[Confirm](https://accounts.example.com/a) today", "Confirm (accounts.example.com/…) today"),
        ("[bank.example.com](https://other.example.net/a)", "bank.example.com (other.example.net/…)"),
        ("[other.example.net](https://other.example.net/a)", "other.example.net/…"),
        ("[Other.example.net](https://Other.example.net/a)", "other.example.net/…"),
        ("[Sam@Example.com](mailto:Sam@Example.com)", "Sam@example.com"),
        // In lower case a capital "I" does not pass for a small "l"; a recipient's own name stays as written.
        ("See https://maiI.example.com/a", "See maii.example.com/…"),
        ("See https://EXAMPLE.com:8080", "See example.com:8080"),
        ("Write to mailto:Sam.Lee@ExampIe.com", "Write to Sam.Lee@exampie.com"),
        ("Lunch at 12:30?", "Lunch at 12:30?"),
        // A link whose own words are its address, or that has none, shows its site once.
        ("See [https://example.com/a?token=1](https://example.com/a?token=1)", "See example.com/…"),
        ("[](https://example.com/a)", "example.com/…"),
        ("Write to mailto:sam+news@example.com or mailto:sam_lee@example.com", "Write to sam+news@example.com or sam_lee@example.com"),
        ("Write to mailto:sam%25lee@example.com", "Write to sam%lee@example.com"),
        // Signs that end a sentence are not the address's.
        ("请访问 https://example.com/pay。", "请访问 (example.com/…)。"),
        ("See \u{201C}https://example.com/a\u{201D} now", "See \u{201C}example.com/…\u{201D} now"),
    ])
    func showsTheSite(text: String, expected: String) {
        #expect(Self.shown(text) == expected)
        #expect(Self.drawn(text) == Self.drawn(text, linkColor: .blue), "a live link reads the same")
    }

    @Test("A site is set apart from the words around it, so it reads left to right in any language", arguments: [nil, Color.blue])
    func readsLeftToRight(linkColor: Color?) {
        let hebrew = "\u{05D0}\u{05D1}"
        let text = "\(hebrew) https://5-bank.example.com/a \(hebrew) mailto:5@example.com \(hebrew)"
        #expect(Self.drawn(text, linkColor: linkColor)
            == "\(hebrew) \u{2066}5-bank.example.com/…\u{2069} \(hebrew) \u{2066}5@example.com\u{2069} \(hebrew)")
        let links = ChatBubbleLinks(text)
        let read = [links.spoken] + links.links.map(\.target.actionTitle)
        #expect(read == ["\(hebrew) 5-bank.example.com \(hebrew) 5@example.com \(hebrew)", "Open 5-bank.example.com", "Email 5@example.com"])
        // Both marks belong to the link itself: its whole run is one.
        let runs = links.shown(linkColor: .blue)
        #expect(runs.runs.filter { $0.link != nil }.map { String(runs[$0.range].characters) }
            == ["\u{2066}5-bank.example.com/…\u{2069}", "\u{2066}5@example.com\u{2069}"])
    }

    @Test("A site that other words touch stands in parentheses, for VoiceOver too", arguments: [
        ("bank.example.com/https://other.example.net/x", "bank.example.com/(other.example.net/…)"),
        ("bank.https://example.net/x", "bank.(example.net/…)"),
        ("my-https://example.net", "my-(example.net)"),
        ("bank.example.com\u{200B}https://other.example.net", "bank.example.com\u{200B}(other.example.net)"),
        ("bank.example.com\u{200A}https://other.example.net", "bank.example.com\u{200A}(other.example.net)"),
        ("[other.example.net](https://other.example.net).bank.example.com/login", "(other.example.net).bank.example.com/login"),
        ("[other.example.net](https://other.example.net)-bank", "(other.example.net)-bank"),
        ("https://other.example.net\\.bank.example.com", "(other.example.net)\\.bank.example.com"),
        ("[one.example.com](https://one.example.com)[two.example.net](https://two.example.net)", "(one.example.com)(two.example.net)"),
        ("[one.example.com](https://one.example.com).[two.example.net](https://two.example.net)", "(one.example.com).(two.example.net)"),
        ("sam.mailto:pat@example.com", "sam.(pat@example.com)"),
        // Also over a space or a new line.
        ("bank.example.com/\nhttps://other.example.net/x", "bank.example.com/\n(other.example.net/…)"),
        ("bank.example.com/ https://other.example.net/x", "bank.example.com/ (other.example.net/…)"),
        ("https://other.example.net\n.bank.example.com/login", "(other.example.net)\n.bank.example.com/login"),
        ("https://other.example.net .bank.example.com", "(other.example.net) .bank.example.com"),
        ("bank.example.com/\u{200B} https://other.example.net/x", "bank.example.com/\u{200B} (other.example.net/…)"),
        ("https://other.example.net \u{200B}.bank.example.com", "(other.example.net) \u{200B}.bank.example.com"),
        // The address before the space stays plain text: a Cyrillic letter in its site.
        ("https://b\u{0430}nk.example.com/ https://other.example.com/x", "https://b\u{0430}nk.example.com/ (other.example.com/…)"),
        // Set apart as it is: nothing changes.
        ("https://one.example.com/\nhttps://two.example.net/", "one.example.com\ntwo.example.net"),
        ("Either/or: https://example.com. More ...", "Either/or: example.com. More ..."),
        ("https://example.com\nThanks", "example.com\nThanks"),
        ("Here (https://example.com/a). Thanks", "Here (example.com/…). Thanks"),
        ("\"https://example.com/a\", he said", "\"example.com/…\", he said"),
        ("[example.com](https://example.com)!", "example.com!"),
    ])
    func standsApart(text: String, expected: String) {
        #expect(Self.shown(text) == expected)
        #expect(ChatBubbleLinks(text).spoken == expected.replacingOccurrences(of: "/…", with: ""))
    }

    @Test("A space, a bracket or a quote sets a site apart", arguments: [" ", "\n", "\r\n", "\t", "\u{A0}", "\u{3000}", "(", "[", "<", "\"", "\u{201C}", "\u{AB}"])
    func setApartBefore(sign: String) {
        #expect(Self.shown("See\(sign)https://example.com/a now") == "See\(sign)example.com/… now")
    }

    @Test("A space, or a closing sign before one, sets a site apart", arguments: [
        ["\n", "\r\n", "\t", "\u{A0}", "\u{3000}"],
        [".", ",", ";", ":", "!", "?", "\u{2026}", ")", "]", ">", "\"", "\u{201D}", "\u{2019}", "\u{BB}"].map { $0 + " " },
    ].flatMap { $0 })
    func setApartBehind(signs: String) {
        #expect(Self.shown("See [example.com](https://example.com)\(signs)now") == "See example.com\(signs)now")
    }

    @Test("An address with a character outside ASCII, as in words written right behind it, stays as it is", arguments: [
        "请访问https://example.com/pay，然后输入代码。",
        "See https://example.com/a—it closes Friday",
        "https://example.com/a…then",
        "Write to mailto:sam@example.com?subject=Hi—it closes Friday",
    ])
    func keepsWordsBehind(text: String) {
        let links = ChatBubbleLinks(text)
        #expect(links.links.isEmpty && Self.drawn(text) == text && links.spoken == text)
    }

    @Test("A very long site is never cut")
    func wholeSite() {
        let site = "bank.example.com." + String(repeating: "a-long-part.", count: 12) + "example.net"
        #expect(Self.shown("https://\(site)/x") == site + "/…")
    }

    @Test("An address that could read as another, or that the email's own screen would not open, stays plain text", arguments: [
        "https://bаnk.example.com/a",              // a Cyrillic letter in the site
        "https://bank.example.com\u{2215}login.example.net/a", // a slash that is none
        "https://example.com/a\u{200B}b",
        "https://example.com/a\u{2571}b",          // a drawn line that passes for a slash
        "https://bank_a.example.com/a",
        "https://example.com%2Eother.example.net/a",
        "https:///a",
        "https://example.com:/a",                  // a port with no number, and one in another spelling
        "https://example.com:080/a",
        "https://[::1]/a",
        "tabmail://open/1",
        "ftp://example.com/a",
        "javascript:alert(1)",
        "[Email](1)",
        "[Open](tabmail://open/1)",
        "[Open](javascript:alert)",
        "mailto:sаm@example.com",                  // a Cyrillic letter in the address
        "mailto:s%D0%B0m@example.com",            // the same letter, encoded, and an encoded mark that turns the direction
        "mailto:sam%E2%80%AE@example.com",
        "mailto:sam@example.com,pat@example.com",
        "mailto:?subject=Hi",
        "mailto:sam@example.com?to=pat@example.net", // two people
        "[Open](https://bank.example.com\\\\@other.example.net/a)", // a backslash
    ])
    func staysPlain(address: String) {
        let text = "See \(address) now"
        #expect(ChatBubbleLinks(text).links.isEmpty)
        #expect(Self.drawn(text) == text)
    }

    @Test("A text that turns its reading direction has no link", arguments: ["\u{202A}", "\u{202E}", "\u{2066}", "\u{2069}"])
    func turnedText(mark: String) {
        let text = "See \(mark)https://example.com/a"
        #expect(ChatBubbleLinks(text).links.isEmpty && Self.drawn(text) == text)
        #expect(ChatBubbleLinks("See https://example.com/a").links.count == 1, "control")
    }

    @Test("A live link is underlined and carries its place, never an address; a text that is not live has none")
    func liveLinks() throws {
        let links = ChatBubbleLinks("One https://one.example.com/a, two https://two.example.net/b")
        let runs = links.shown(linkColor: .blue).runs.filter { $0.link != nil }
        #expect(runs.count == 2 && runs.allSatisfy { $0.underlineStyle == .single && $0.foregroundColor == .blue })
        let tapped = runs.compactMap(\.link)
        #expect(tapped.allSatisfy { !$0.absoluteString.contains("example") }, "\(tapped)")
        #expect(tapped.compactMap { links.link(for: $0)?.target.spoken } == ["one.example.com", "two.example.net"])
        #expect(try links.link(for: #require(URL(string: "https://example.com/0"))) == nil)
        #expect(links.shown().runs.allSatisfy { $0.link == nil && $0.underlineStyle == nil })
    }

    @Test("VoiceOver reads the site, and names what each link does")
    func spoken() {
        let links = ChatBubbleLinks("Confirm: \(Self.long) or mailto:sam@example.com")
        #expect(links.spoken == "Confirm: accounts.example.com or sam@example.com")
        #expect(links.links.map(\.target.actionTitle) == ["Open accounts.example.com", "Email sam@example.com"])
    }

    // MARK: - What a tap opens

    private static func opened(_ bubble: String, email: String) throws -> String? {
        let link = try #require(ChatBubbleLinks(bubble).links.first, "control: the bubble has a link")
        return ChatBubbleLinks.url(for: link, in: email)?.absoluteString
    }

    @Test("A tap opens the email's own address, whole", arguments: [
        long,
        "https://example.com/a(1)/b",
        "https://shop.example.com/r;id=7?t=1&u=2",
        "https://example.com/a_b*c~d",
        "http://example.com:8080/a?b=%20c#d",
        "mailto:sam@example.com?subject=Hi",
    ])
    func opensTheEmailsAddress(address: String) throws {
        let html = "<p>Hello</p><p><a href=\"\(address.replacingOccurrences(of: "&", with: "&amp;"))\">Here</a></p>"
        let email = try #require(EmailFilter.extractPlainText(htmlBody: html, textBody: nil))
        #expect(try Self.opened("Here: \(address)", email: email) == address, "written as it is")
        let marked = try #require(email.range(of: "](").map { String(email[$0.upperBound...].dropLast()) })
        #expect(try Self.opened("[Here](\(marked))", email: email) == address, "with the marks the AI read it in")
        #expect(try Self.opened("Here: \(address)", email: "Go to \(address) now") == address, "a plain email")
    }

    @Test("An address the email does not have opens nothing of its own, however near", arguments: [
        "https://accounts.example.com/confirm?user=1043",
        "https://accounts.example.com/confirm",
        "https://accounts.example.com/confirm?user=1042&x=1",
        "https://accounts.example.com/Confirm?user=1042",
        "https://ACCOUNTS.example.com/confirm?user=1042",
        "http://accounts.example.com/confirm?user=1042",
        "https://other.example.net/confirm?user=1042",
        "https://accounts.example.com:444/confirm?user=1042",
    ])
    func neverGuesses(address: String) throws {
        let email = "[Confirm](https://accounts.example.com/confirm?user=1042)"
        #expect(try Self.opened("Confirm: \(address)", email: email) == nil)
        #expect(try Self.opened("https://accounts.example.com/confirm?user=1042", email: email) != nil, "control")
    }

    @Test("An address that is the same letters in another spelling is not the email's own")
    func sameBytesOnly() throws {
        let kelvin = "https://example.com/\u{212A}", plain = "https://example.com/K"
        #expect(kelvin == plain, "control: Swift takes the two for equal")
        #expect(try Self.opened(plain, email: kelvin) == nil)
        #expect(try Self.opened(plain, email: "\(kelvin) and \(plain)") == plain)
    }

    @Test("What opens stays as the email has it, capitals too")
    func opensAsWritten() throws {
        #expect(try Self.opened("https://Accounts.Example.com/A", email: "https://Accounts.Example.com/A") == "https://Accounts.Example.com/A")
        #expect(try Self.opened("mailto:Sam@Example.com", email: "mailto:Sam@Example.com") == "mailto:Sam@Example.com")
    }

    @Test("With several near addresses only the equal one opens")
    func onlyTheEqualOne() throws {
        let email = "https://example.com/a?x=1&y=2 and https://example.com/a?x=1&y=3 and https://example.com/a?x=1&amp;y=4"
        #expect(try Self.opened("https://example.com/a?x=1&y=3", email: email) == "https://example.com/a?x=1&y=3")
        #expect(try Self.opened("https://example.com/a?x=1", email: email) == nil, "several begin so, none is equal")
    }

    @Test("What opens leads to the shown site, also when the email holds both forms of an address")
    func opensOnlyTheShownSite() throws {
        let bubble = "https://bank.example.com@other.example.net/login"
        let link = try #require(ChatBubbleLinks(bubble).links.first)
        #expect(link.target.shown == "other.example.net/…")
        #expect(ChatBubbleLinks.url(for: link, in: bubble)?.host() == "other.example.net")
        #expect(ChatBubbleLinks.url(for: link, in: "https://bank.example.com/login") == nil)
        // A link whose words are an address: the address behind it counts, never the words.
        let words = "[https://bank.example.com/a](https://other.example.net/a)"
        #expect(Self.shown(words) == "https://bank.example.com/a (other.example.net/…)")
        #expect(try Self.opened("https://bank.example.com/a", email: words) == nil)
    }
}

/// The same in the chat opened for real in a window, each link used through its bubble's VoiceOver action, which takes
/// the tap's own way (`ChatThreadView.openLink`); the finger's tap is tried in the simulator.
@Suite("A link in a chat bubble opens", .serialized, .processGlobalState)
@MainActor
struct ChatBubbleLinkOpenTests {
    private static let account = "acc-chat-links"
    private static let own = "https://one.example.com/confirm;v=2?user=1042&token=abc"

    @MainActor
    private final class Opened { var urls: [URL] = [] }

    private struct Chat {
        let window: UIWindow
        let controller: UIHostingController<AnyView>
        let opened: Opened
        let pool: DatabasePool
        let headers: [MessageHeader]

        @MainActor func open(_ site: String) -> Bool { HostedAccessibility.perform(site, in: controller.view) }
        @MainActor var card: UIViewController? { controller.presentedViewController }
    }

    /// Each email's bubble text and its body: the first names its own link, stored with the marks the AI read it in (a
    /// backslash before ";", "&amp;" for "&"), the second one it does not have, the third
    /// a mail address, the fourth has no text on this device, the fifth names its own link as the first does.
    private static let emails: [(text: String, html: String?)] = [
        ("Confirm at https://one.example.com/confirm\\;v=2?user=1042&amp;token=abc", "<p><a href=\"\(own.replacingOccurrences(of: "&", with: "&amp;"))\">Confirm</a></p>"),
        ("See https://two.example.com/a", "<p><a href=\"https://two.example.com/b\">Look</a></p>"),
        ("Write to mailto:sam@example.com", "<p><a href=\"mailto:sam@example.com\">Sam</a></p>"),
        ("See https://four.example.com/a", nil),
        ("Book at https://five.example.com/b", "<p><a href=\"https://five.example.com/b\">Book</a></p>"),
    ]

    private static func insert(into pool: DatabasePool) throws -> [MessageHeader] {
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
        return try emails.enumerated().map { index, email in
            var header = MessageHeader(
                messageId: "link\(index)", subject: "Links \(index)", from: "Sam Lee", fromAddress: "sam@example.com",
                to: "me@example.com", date: Date().addingTimeInterval(TimeInterval(index - emails.count) * 600), snippet: "Note",
                folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
                accountId: account, folderPath: "INBOX", isInInbox: true)
            header.rfc822MessageId = "<link-\(index)@example.com>"
            header.inReplyTo = index == 0 ? nil : "<link-\(index - 1)@example.com>"
            header.headerComplete = true
            header.bodyComplete = email.html != nil
            header.isRead = true
            header.summaryBlurb = "A note."
            header.summaryTextMessage = email.text
            let row = header
            try pool.write { db in
                try row.insert(db)
                if let html = email.html {
                    try MessageBody(contentKey: ContentKey(rawValue: row.id), htmlContent: html).insert(db)
                }
            }
            return row
        }
    }

    private static func waitUntil(_ condition: @MainActor () -> Bool) async throws -> Bool {
        for _ in 0..<60 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return condition()
    }

    /// Long enough for a lookup that would still open something.
    private static func settle() async throws { try await Task.sleep(for: .milliseconds(800)) }

    private func withChat(_ body: @MainActor (Chat) async throws -> Void) async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can use the hosted chat")
        let saved = ChatSummaryQueueTests.SavedChatViewState()
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let queue = ActiveAIQueue.shared
        await queue.setDispatchSuppressedForTesting(true)
        await queue.clearForTesting()
        defer {
            saved.restore()
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        saved.setChatView(on: true)
        let headers = try Self.insert(into: pool)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let opened = Opened()
        let controller = UIHostingController(rootView: AnyView(NavigationStack {
            ChatThreadView(messageId: headers[headers.count - 1].id)
        }
        .environment(NavigationStore())
        .environment(\.scenePhase, .active)
        .environment(\.openURL, OpenURLAction { opened.urls.append($0); return .handled })))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        var thrown: (any Error)?
        do {
            try await HostedAccessibility.withAutomation {
                let ready = try await Self.waitUntil {
                    let names = HostedAccessibility.actionNames(in: controller.view)
                    return names.contains("Open one.example.com") && names.contains("Open five.example.com")
                }
                #expect(ready, "control: the bubbles offer their links: \(HostedAccessibility.actionNames(in: controller.view))")
                try await Self.settle()
                try await body(Chat(window: window, controller: controller, opened: opened, pool: pool, headers: headers))
            }
        } catch { thrown = error }
        await queue.clearForTesting()
        await queue.setDispatchSuppressedForTesting(false)
        if let thrown { throw thrown }
    }

    @Test("A link opens its email's address, whole, and not the email; the bubble reads the short name")
    func opensTheAddress() async throws {
        try await withChat { chat in
            let labels = HostedAccessibility.labels(in: chat.controller.view)
            #expect(labels.contains { $0.hasSuffix("said: Confirm at one.example.com") }, "\(labels)")
            #expect(!labels.contains { $0.contains("token") })
            #expect(chat.open("Open one.example.com"))
            let done = try await Self.waitUntil { !chat.opened.urls.isEmpty }
            try await Self.settle()
            #expect(done && chat.opened.urls.map(\.absoluteString) == [Self.own])
            #expect(chat.card == nil, "the email stays closed")
        }
    }

    @Test("A link the email does not have, or whose text is not on this device, opens the email",
          arguments: ["Open two.example.com", "Open four.example.com"])
    func opensTheEmail(action: String) async throws {
        try await withChat { chat in
            #expect(chat.open(action))
            let card = try await Self.waitUntil { chat.card != nil }
            #expect(card && chat.opened.urls.isEmpty)
            let subject = action.contains("two") ? "Links 1" : "Links 3"
            let own = try await Self.waitUntil {
                chat.card.map { HostedAccessibility.labels(in: $0.view).contains { $0.contains(subject) } } ?? false
            }
            #expect(own, "its own email")
            chat.controller.dismiss(animated: false)
        }
    }

    @Test("A mail address opens a new email in the app, not another app")
    func opensANewEmail() async throws {
        try await withChat { chat in
            #expect(chat.open("Email sam@example.com"))
            // A new email has a "To" field; the email's own card has none.
            let to = try await Self.waitUntil {
                chat.card.map { card in
                    HostedAccessibility.elements(under: card.view).contains {
                        HostedAccessibility.identifier(of: $0) == "recipientInput-to" && $0.accessibilityLabel?.contains("sam@example.com") == true
                    }
                } ?? false
            }
            #expect(to && chat.opened.urls.isEmpty, "\(chat.card.map { HostedAccessibility.labels(in: $0.view) } ?? [])")
            chat.controller.dismiss(animated: false)
        }
    }

    @Test("Another link tapped while the email is read: only that one opens")
    func laterTapWins() async throws {
        try await withChat { chat in
            // Both before the lookup can end: it answers on the main actor, which this holds until the next `await`.
            // Each would open its own page, so whichever lookup ends first, only the count of taps stops the earlier one.
            #expect(chat.open("Open one.example.com") && chat.open("Open five.example.com"))
            let done = try await Self.waitUntil { !chat.opened.urls.isEmpty }
            try await Self.settle()
            #expect(done && chat.opened.urls.map(\.absoluteString) == ["https://five.example.com/b"], "\(chat.opened.urls)")
        }
    }

    @Test("An email opened while the link's email is read: the link does not open over it")
    func openedEmailWins() async throws {
        try await withChat { chat in
            let bubble = HostedAccessibility.elements(under: chat.controller.view).first {
                $0.accessibilityLabel?.contains("two.example.com") == true
            }
            #expect(chat.open("Open one.example.com") && bubble?.accessibilityActivate() == true)
            let card = try await Self.waitUntil { chat.card != nil }
            try await Self.settle()
            #expect(card && chat.opened.urls.isEmpty, "\(chat.opened.urls)")
            chat.controller.dismiss(animated: false)
        }
    }

    enum Away: CaseIterable { case covered, left, forward }

    @Test("Something over the chat, the chat left, or its own next screen asked for, while the email is read: nothing opens",
          arguments: Away.allCases)
    func nothingOpensOnceAway(how: Away) async throws {
        try await withChat { chat in
            #expect(chat.open("Open one.example.com"))
            switch how {
            case .covered:
                // Over the chat, which stays in its window.
                let cover = UIViewController()
                cover.modalPresentationStyle = .overFullScreen
                chat.controller.present(cover, animated: false)
            case .left:
                chat.window.rootViewController = UIViewController()
            case .forward:
                #expect(HostedAccessibility.activate(labelled: "Forward", in: chat.controller.view), "control: Forward takes a tap")
            }
            try await Self.settle()
            #expect(chat.opened.urls.isEmpty, "\(chat.opened.urls)")
            if how != .left {
                #expect(chat.card != nil, "control: the other screen is up")
                chat.controller.dismiss(animated: false)
            }
        }
    }

    @Test("Nothing of the email's text is read before the tap")
    func readsOnlyAtTheTap() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = { try String(contentsOf: root.appendingPathComponent($0), encoding: .utf8) }
        let bubble = try source("TabMail/Views/Chat/ChatBubbleView.swift")
        let chat = try source("TabMail/Views/Chat/ChatThreadView.swift")
        #expect(!bubble.contains("ChatBubbleLinks.url("))
        #expect(chat.components(separatedBy: "ChatBubbleLinks.url(for: link, emailId: email.id)").count == 2)
        #expect(chat.components(separatedBy: "openLink(").count == 3, "its declaration and the bubble's tap")
        // Each condition alone stops a link in a moment the others can miss; the hosted tests meet them together.
        #expect(chat.components(separatedBy: "guard tap == bubbleTaps, canBeSeen, presentedOver.anchor?.window != nil, !isAnyPresentation else { return }").count == 2)
    }
}
