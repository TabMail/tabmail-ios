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
