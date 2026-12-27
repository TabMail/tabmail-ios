/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing

/// Source fence (#2294): no screen puts `.receive(on:)` on the publisher of an `.onReceive`. The
/// signal would arrive a step later, and a redraw in between can replace the subscription and
/// drop it. `View.onSignal` hears it as it is posted.
///
/// Reads the working tree at run time.
@Suite("No screen delays the signals it listens to")
struct SignalReceiveOnFenceTests {

    /// The listeners not moved to `onSignal` yet, by file and signal. This list only gets shorter.
    private static let open: [String] = [
        "TabMail/App/TabMailApp.swift: ASAuthorizationAppleIDProvider.credentialRevokedNotification",
        "TabMail/Views/Chat/ChatThreadView.swift: .aiQueueRebuilt",
        "TabMail/Views/Components/SyncStatusSubtitle.swift: .previewFreezeReleased",
        "TabMail/Views/Inbox/DynamicIslandChatButton.swift: .remindersDidChange",
        "TabMail/Views/MailNavigationView.swift: .pushConsentErrorsDetected",
        "TabMail/Views/MailNavigationView.swift: .pushConsentExplainerNeeded",
        "TabMail/Views/Message/MessageCardView.swift: .inboxDataDidChange",
        "TabMail/Views/Message/MessageCardView.swift: .previewFreezeReleased",
        "TabMail/Views/Message/SummaryBubbleView.swift: .aiDidFailForMessage",
        "TabMail/Views/RootView.swift: .tabMailDidSignIn",
        "TabMail/Views/RootView.swift: .tabMailDidSignOut",
        "TabMail/Views/RootView.swift: .tabMailSessionEnded",
        "TabMail/Views/Settings/TabMailSettingsView.swift: UserDefaults.didChangeNotification",
    ]

    /// Every listener on `onSignal`, by file and signal: one that is dropped or hears another signal
    /// would leave a tap without an answer.
    private static let heard: [String] = [
        "TabMail/Views/Chat/ChatNewEmailCover.swift: .contactPillComposeTapped",
        "TabMail/Views/Chat/ChatThreadView.swift: .contactPillComposeTapped",
        "TabMail/Views/Chat/ChatThreadView.swift: .emailPillTapped",
        "TabMail/Views/Chat/ChatThreadView.swift: .openMessageWithChat",
        "TabMail/Views/Inbox/InboxView.swift: .agentSessionDidFinish",
        "TabMail/Views/Inbox/InboxView.swift: .contactPillComposeTapped",
        "TabMail/Views/Inbox/InboxView.swift: .emailPillTapped",
        "TabMail/Views/Inbox/InboxView.swift: .messageDismissedFromDetail",
        "TabMail/Views/Inbox/InboxView.swift: .messagesStaged",
        "TabMail/Views/Inbox/InboxView.swift: .messagesUndone",
        "TabMail/Views/Inbox/InboxView.swift: .navigateToAccount",
        "TabMail/Views/Inbox/InboxView.swift: .proactiveNotificationTapped",
        "TabMail/Views/Inbox/InboxView.swift: .templatePillOpenTapped",
        "TabMail/Views/MailNavigationView.swift: .emailPillTapped",
        "TabMail/Views/MailNavigationView.swift: .navigateToAIProvider",
        "TabMail/Views/MailNavigationView.swift: .navigateToAccount",
        "TabMail/Views/MailNavigationView.swift: .navigateToPlanPicker",
        "TabMail/Views/MailNavigationView.swift: .navigateToSettings",
        "TabMail/Views/MailNavigationView.swift: .notificationTapUnresolved",
        "TabMail/Views/MailNavigationView.swift: .proactiveNotificationTapped",
        "TabMail/Views/MailNavigationView.swift: .templatePillOpenTapped",
        "TabMail/Views/Message/MessageDetailView.swift: .agentSessionDidFinish",
        "TabMail/Views/Message/MessageDetailView.swift: .contactPillComposeTapped",
        "TabMail/Views/Message/MessageDetailView.swift: .emailPillTapped",
        "TabMail/Views/Message/MessageDetailView.swift: .openMessageWithChat",
        "TabMail/Views/Previews/Inbox/UsageThrottleBanner+Preview.swift: .navigateToAIProvider",
        "TabMail/Views/Previews/Inbox/UsageThrottleBanner+Preview.swift: .navigateToPlanPicker",
        "TabMail/Views/RootView.swift: .proactiveNotificationTapped",
    ]

    /// The signals of the `.onReceive` calls in `source` whose publisher has a `.receive(on:`,
    /// comments left out; "?" for one without a `publisher(for:`.
    static func delayed(in source: String) -> [String] {
        let code = source.components(separatedBy: "\n")
            .map { line in line.range(of: #"(^|\s)//.*$"#, options: .regularExpression).map { String(line[..<$0.lowerBound]) } ?? line }
            .joined(separator: "\n")
        return code.components(separatedBy: ".onReceive(").dropFirst().flatMap { rest -> [String] in
            var depth = 1
            let argument = rest.prefix { character in
                if character == "(" { depth += 1 }
                if character == ")" { depth -= 1 }
                return depth > 0
            }
            guard argument.contains(".receive(on:") else { return [] }
            let names = argument.components(separatedBy: "publisher(for: ").dropFirst().map { String($0.prefix { $0 != ")" && $0 != "," }) }
            return names.isEmpty ? ["?"] : names
        }
    }

    @Test("Every listener with a delay is one of those still to move, and every other signal has its listeners")
    func onlyTheOpenOnes() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
        let walker = try #require(FileManager.default.enumerator(at: root.appendingPathComponent("TabMail"), includingPropertiesForKeys: nil))
        var files = 0
        var found: [String] = []
        var heard: [String] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            files += 1
            let path = String(url.standardizedFileURL.path.dropFirst(root.path.count + 1))
            let source = try String(contentsOf: url, encoding: .utf8)
            found += Self.delayed(in: source).map { "\(path): \($0)" }
            heard += source.components(separatedBy: "\n").filter { !$0.drop { $0 == " " }.hasPrefix("//") }.flatMap { line in
                line.components(separatedBy: ".onSignal(").dropFirst().map { "\(path): \($0.prefix { $0 != ")" && $0 != "," })" }
            }
        }
        #expect(files > 100, "control: the app's files were read: \(files)")
        #expect(found.sorted() == Self.open)
        #expect(heard.sorted() == Self.heard)
    }

    @Test("The check sees a delay on one line, over several lines and on merged signals, and no other")
    func seesEveryForm() {
        #expect(Self.delayed(in: ".onReceive(NotificationCenter.default.publisher(for: .a).receive(on: DispatchQueue.main)) { _ in }") == [".a"])
        #expect(Self.delayed(in: """
            content.onReceive(
                NotificationCenter.default.publisher(for: .a)
                    .merge(with: NotificationCenter.default.publisher(for: .b))
                    .receive(on: RunLoop.main)
            ) { _ in }
            """) == [".a", ".b"])
        #expect(Self.delayed(in: ".onReceive(timer.receive(on: DispatchQueue.main)) { _ in }") == ["?"])
        #expect(Self.delayed(in: ".onReceive(NotificationCenter.default.publisher(for: .a)) { _ in x.receive(on: y) }").isEmpty)
        #expect(Self.delayed(in: "// .onReceive(p.receive(on: q))").isEmpty)
        #expect(Self.delayed(in: ".onSignal(.a) { _ in }").isEmpty)
    }
}
