/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// Invariant (ios#1890): a reply or forward card sends from the account it is given, and with none
/// from the account of the email it answers. The chat view gives its cards the account picked in
/// From, so the outgoing email and its Sent copy are that account's; compose's own From shows the
/// account the email goes out from.
///
/// `.processGlobalState`: the compose reads the app's installed database, which each test installs
/// and puts back.
@Suite("A reply or forward card sends from the account it is given", .serialized, .processGlobalState)
@MainActor
struct ComposeSendingAccountHostedTests {
    private static let home = (id: "acc-send-home", email: "home@example.com")
    private static let work = (id: "acc-send-work", email: "work@example.com")

    @Test("A reply or forward of Home's email given Work shows From Work; given no account, From Home",
          arguments: [false, true], [true, false])
    func cardSendsFromTheAccountGiven(isForward: Bool, givenWork: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await cardSendsFromTheAccountGivenBody(isForward: isForward, givenWork: givenWork) }
    }

    private func cardSendsFromTheAccountGivenBody(isForward: Bool, givenWork: Bool) async throws {
        try await withInstalledPool { pool in
            var home = Account(emailAddress: Self.home.email, displayName: "Home", provider: .gmail)
            home.id = Self.home.id
            var work = Account(emailAddress: Self.work.email, displayName: "Work", provider: .gmail)
            work.id = Self.work.id
            let rows = [home, work]
            try await pool.write { db in
                for row in rows { try row.insert(db) }
            }
            // The email's value, built in a scratch database: the compose reads only its account.
            let scratch = try TestDatabase.make()
            try TestDatabase.insertAccount(scratch, id: Self.home.id, email: Self.home.email)
            try TestDatabase.insertFolder(scratch, accountId: Self.home.id)
            let email = try TestDatabase.insertMessageHeader(
                scratch, messageId: "send-home", subject: "Offsite", from: "sam@example.com", fromAddress: "sam@example.com",
                to: Self.home.email, folderId: "\(Self.home.id):INBOX", accountId: Self.home.id)

            let navigationStore = NavigationStore()
            navigationStore.accounts = [home, work]
            let compose = ComposeView(replyTo: email, account: givenWork ? work : nil, isForward: isForward)
            let window = try Self.host(compose.environment(navigationStore))
            defer {
                window.rootViewController?.dismiss(animated: false)
                window.isHidden = true
                window.rootViewController = nil
            }
            let expected = givenWork ? Self.work.email : Self.home.email
            let other = givenWork ? Self.home.email : Self.work.email
            let shows = { (address: String) in HostedAccessibility.labels(in: window).contains { $0.contains(address) } }
            _ = await Self.waitUntil { shows(expected) }
            #expect(shows(expected), "From shows \(expected): \(HostedAccessibility.labels(in: window).prefix(16))")
            #expect(!shows(other), "and never \(other)")
        }
    }

    /// #1622: with the email's account gone, the card opened on the first account left and sent from it.
    @Test("A reply or forward of an email whose account is gone opens on no account, says so and lets the user choose, also with one account left",
          arguments: [false, true], [1, 2])
    func goneAccountIsNeverReplaced(isForward: Bool, accountsLeft: Int) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await goneAccountIsNeverReplacedBody(isForward: isForward, accountsLeft: accountsLeft) }
    }

    private func goneAccountIsNeverReplacedBody(isForward: Bool, accountsLeft: Int) async throws {
        try await withInstalledPool { pool in
            let left = (0..<accountsLeft).map { index in
                var row = Account(emailAddress: "left\(index)@example.com", displayName: "Left", provider: .gmail)
                row.id = "acc-send-left\(index)"
                return row
            }
            try await pool.write { db in for row in left { try row.insert(db) } }
            let navigationStore = NavigationStore()
            navigationStore.accounts = left
            let compose = ComposeView(replyTo: try Self.homeEmail(), isForward: isForward)
            let window = try Self.host(compose.environment(navigationStore))
            defer { Self.takeDown(window) }
            let alert = { window.rootViewController?.presentedViewController as? UIAlertController }
            _ = await Self.waitUntil { alert() != nil }
            let notice = try #require(alert(), "the card says so")
            #expect(notice.message?.contains("Choose the account to send from") == true, "\(String(describing: notice.message))")
            // The card's rows are read only once the user has answered the alert.
            try ChatAISummariesNoticeHostedTests.pressOK(on: notice)
            let shows = { (text: String) in HostedAccessibility.labels(in: window).contains { $0.contains(text) } }
            _ = await Self.waitUntil { shows("To:") }
            #expect(shows("To:"), "control: the card's rows can be read: \(HostedAccessibility.labels(in: window).prefix(16))")
            #expect(shows("Choose an account"), "From asks: \(HostedAccessibility.labels(in: window).prefix(16))")
            #expect(!left.contains { shows($0.emailAddress) }, "and names no account left")
        }
    }

    /// A chat opened before the account was removed still hands its suggestion to the card, which then
    /// goes out from the account the user picks.
    @Test("A suggestion signed as a removed account is not shown in the reply card; with the account there it is",
          arguments: [true, false])
    func goneAccountShowsNoSuggestion(isGone: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await goneAccountShowsNoSuggestionBody(isGone: isGone) }
    }

    private func goneAccountShowsNoSuggestionBody(isGone: Bool) async throws {
        try await withInstalledPool { pool in
            var home = Account(emailAddress: Self.home.email, displayName: "Home", provider: .gmail)
            home.id = Self.home.id
            var work = Account(emailAddress: Self.work.email, displayName: "Work", provider: .gmail)
            work.id = Self.work.id
            let rows = isGone ? [work] : [work, home]
            try await pool.write { db in for row in rows { try row.insert(db) } }
            let navigationStore = NavigationStore()
            navigationStore.accounts = rows
            let signed = "Tuesday works. Kim at Home"
            let compose = ComposeView(replyTo: try Self.homeEmail(), suggestion: ReplyResult(body: signed, textMessage: "Tuesday works"))
            let window = try Self.host(compose.environment(navigationStore))
            defer { Self.takeDown(window) }
            let shows = { (text: String) in HostedAccessibility.labels(in: window).contains { $0.contains(text) } }
            if isGone {
                let alert = { window.rootViewController?.presentedViewController as? UIAlertController }
                _ = await Self.waitUntil { alert() != nil }
                try ChatAISummariesNoticeHostedTests.pressOK(on: try #require(alert(), "the card says the account is gone"))
                _ = await Self.waitUntil { shows("Choose an account") }
                #expect(shows("Choose an account"), "control: the card has loaded")
                #expect(!shows(signed), "the suggestion signed as Home: \(HostedAccessibility.labels(in: window).prefix(24))")
            } else {
                _ = await Self.waitUntil { shows(signed) }
                #expect(shows(signed), "control: \(HostedAccessibility.labels(in: window).prefix(24))")
            }
        }
    }

    /// #1240: the card's draft key is new, so there is no draft to read; a read that failed lost the pick.
    @Test("A card opened with a photo keeps it when the draft table cannot be read")
    func pickSurvivesAnUnreadableDraft() async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await pickSurvivesAnUnreadableDraftBody() }
    }

    private func pickSurvivesAnUnreadableDraftBody() async throws {
        try await withInstalledPool { pool in
            var home = Account(emailAddress: Self.home.email, displayName: "Home", provider: .gmail)
            home.id = Self.home.id
            let row = home
            try await pool.write { db in
                try row.insert(db)
                try db.execute(sql: "ALTER TABLE draft RENAME TO draftUnreadable")
            }
            await #expect(throws: (any Error).self, "control: a draft read fails") {
                _ = try await pool.read { try Draft.fetchOne($0, key: "any") }
            }
            let navigationStore = NavigationStore()
            navigationStore.accounts = [home]
            let email = try Self.homeEmail()
            let photo = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
                UIColor.red.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
            }
            let compose = ComposeView(
                replyTo: email, attachmentPick: .camera(photo),
                prefillDraftId: Draft.separateReplyKey(replyTo: "\(email.accountId):\(email.stableId)"))
            let window = try Self.host(compose.environment(navigationStore))
            defer { Self.takeDown(window) }
            let shows = { HostedAccessibility.labels(in: window).contains { $0.contains("photo_1.jpg") } }
            _ = await Self.waitUntil { shows() }
            #expect(shows(), "the photo is attached: \(HostedAccessibility.labels(in: window).prefix(30))")
            #expect(window.rootViewController?.presentedViewController == nil, "and nothing failed")
        }
    }

    /// An email of Home's, built in a scratch database: the compose reads only its value.
    private static func homeEmail() throws -> MessageHeader {
        let scratch = try TestDatabase.make()
        try TestDatabase.insertAccount(scratch, id: home.id, email: home.email)
        try TestDatabase.insertFolder(scratch, accountId: home.id)
        return try TestDatabase.insertMessageHeader(
            scratch, messageId: "send-home", subject: "Offsite", from: "sam@example.com", fromAddress: "sam@example.com",
            to: home.email, folderId: "\(home.id):INBOX", accountId: home.id)
    }

    private static func takeDown(_ window: UIWindow) {
        window.rootViewController?.dismiss(animated: false)
        window.isHidden = true
        window.rootViewController = nil
    }

    private func withInstalledPool(_ body: (DatabasePool) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("compose-sending-account-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(
            path: directory.appendingPathComponent("test.sqlite").path, configuration: configuration)
        let appDatabase = try AppDatabase(dbPool: pool)
        let previous = AppDatabase.shared.withLock { current -> AppDatabase? in
            let saved = current
            current = appDatabase
            return saved
        }
        defer {
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        try await body(pool)
    }

    private struct HostingFailure: Error {}

    private static func host<V: View>(_ view: V) throws -> UIWindow {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw HostingFailure()
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    /// Bounded: a view that never shows the label fails the test rather than hanging it.
    private static func waitUntil(seconds: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
}
