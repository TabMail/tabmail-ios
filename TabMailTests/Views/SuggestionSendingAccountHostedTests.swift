/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// Invariant (ios#1902): a sent email is signed as the account it is sent from. A reply card of
/// Home's email that sends from Work never shows Home's stored AI Suggestion (signed as Home), so
/// its Send cannot send it; given no account it sends from Home and shows it as before.
///
/// `.processGlobalState`: the compose reads the app's installed database, which each test installs
/// and puts back.
@Suite("A reply card shows the AI Suggestion only when it sends from the email's own account", .serialized, .processGlobalState)
@MainActor
struct SuggestionSendingAccountHostedTests {
    nonisolated private static let home = (id: "acc-sugg-home", email: "home@example.com")
    nonisolated private static let work = (id: "acc-sugg-work", email: "work@example.com")
    nonisolated private static let suggestion = ReplyResult(body: "Tuesday works for the offsite.\n\nKim", textMessage: "Tuesday works")

    @Test("A reply of Home's email given Work shows no suggestion; given no account, it shows Home's", arguments: [true, false])
    func replyCardShowsOnlyItsOwnAccountsSuggestion(givenWork: Bool) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation { try await body(givenWork: givenWork) }
    }

    private func body(givenWork: Bool) async throws {
        try await withInstalledPool { pool in
            var home = Account(emailAddress: Self.home.email, displayName: "Home", provider: .gmail)
            home.id = Self.home.id
            var work = Account(emailAddress: Self.work.email, displayName: "Work", provider: .gmail)
            work.id = Self.work.id
            var email = MessageHeader(
                messageId: "sugg-home", subject: "Offsite", from: "Sam", fromAddress: "sam@example.com",
                to: Self.home.email, date: Date(), snippet: "Does Tuesday work?", folderId: "\(Self.home.id):INBOX",
                accountId: Self.home.id, folderPath: "INBOX", isInInbox: true)
            email.rfc822MessageId = "<sugg-home@example.com>"
            let rows = (home, work, email)
            let stored = try await pool.write { db -> AIWriteOutcome in
                try rows.0.insert(db)
                try rows.1.insert(db)
                try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: Self.home.id).insert(db)
                try rows.2.insert(db)
                let target = try #require(try AIWriteTarget.capture(message: rows.2, db: db))
                return try AccountManager.storeSuggestion(Self.suggestion, replacing: nil, target: target, db: db)
            }
            #expect(stored == .written, "control: Home's email holds its suggestion")

            let navigationStore = NavigationStore()
            navigationStore.accounts = [home, work]
            let compose = ComposeView(replyTo: email, account: givenWork ? work : nil)
            let window = try Self.host(compose.environment(navigationStore))
            defer {
                window.rootViewController?.dismiss(animated: false)
                window.isHidden = true
                window.rootViewController = nil
            }
            let labels = { HostedAccessibility.labels(in: window) }
            let fromShown = givenWork ? Self.work.email : Self.home.email
            _ = await Self.waitUntil { labels().contains { $0.contains(fromShown) } }
            #expect(labels().contains { $0.contains(fromShown) }, "control: the card sends from \(fromShown)")
            let showsSuggestion = { labels().contains { $0.contains("Tuesday works for the offsite") } }
            if givenWork {
                // Give a wrongly shown bubble the time to appear before saying it never did.
                _ = await Self.waitUntil(seconds: 1) { showsSuggestion() }
                #expect(!showsSuggestion(), "From Work never shows Home's suggestion: \(labels().prefix(16))")
            } else {
                _ = await Self.waitUntil { showsSuggestion() }
                #expect(showsSuggestion(), "control: From Home shows it as before: \(labels().prefix(16))")
            }
        }
    }

    private func withInstalledPool(_ body: (DatabasePool) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("suggestion-sending-account-\(UUID().uuidString)")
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
