/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// Source fence (ADR-IOS-115): every gesture a screen records reaches the write
/// queue, the intent register or an admission under the folder-reset stamp of the
/// view the user acted on, never under a stamp taken when the gesture runs. A
/// screen holds rows it read earlier, so a stamp taken later can postdate a reset
/// that re-seated a different email at a shown id.
///
/// - The list and the detail view enqueue and register only through their stamp
///   wrappers: the raw calls appear once each, inside the wrapper.
/// - The list's one other enqueue is `markAllAsRead`, which reads its rows when it
///   runs and so needs no stamp.
/// - The list's producers take a required stamp and never read `displayStamp`:
///   InboxView reads it in the same body evaluation as the rows and carries it
///   into every closure and deferred task, so a gesture deferred past a reload
///   keeps the stamp of the row the user saw.
/// - The label sheet admits only under the stamp it was opened with.
/// - InboxView opens its Move and label sheets only through the helpers that take
///   the row's stamp first, and the sheets' gestures run under it.
/// - No screen calls the account manager's read, flag, tag or move directly
///   (unstamped); the Archive old messages sweep in Settings takes its own stamp.
///   The view models' own `manager.` calls are counted, so a new one outside the
///   stamped closures fails here.
///
/// Reads the working tree at run time.
@Suite("Gesture producers run under the stamp of the view shown")
struct GestureProducerStampFenceTests {

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Services
            .deletingLastPathComponent() // TabMailTests
            .deletingLastPathComponent() // repo root
    }

    private static let inboxVM = "TabMail/ViewModels/InboxViewModel.swift"
    private static let detailVM = "TabMail/ViewModels/MessageDetailViewModel.swift"
    private static let labelSheet = "TabMail/Views/Inbox/UserLabelMenuView.swift"
    private static let inboxView = "TabMail/Views/Inbox/InboxView.swift"

    /// Every Swift file under `TabMail/Views` and `TabMail/ViewModels`, comment
    /// lines dropped, path relative to the repository root.
    private static func screenSources() throws -> [String: String] {
        var out: [String: String] = [:]
        for dir in ["TabMail/Views", "TabMail/ViewModels"] {
            let base = repoRoot.appendingPathComponent(dir)
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let rel = String(url.path.dropFirst(repoRoot.path.count + 1))
                out[rel] = try String(contentsOf: url, encoding: .utf8)
                    .components(separatedBy: "\n")
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    .joined(separator: "\n")
            }
        }
        return out
    }

    private static func hits(_ token: String, in sources: [String: String]) -> [String: Int] {
        sources.compactMapValues { text in
            let count = text.components(separatedBy: token).count - 1
            return count > 0 ? count : nil
        }
    }

    @Test("The raw enqueue and intent calls appear only inside the two view models' stamp wrappers")
    func rawCallsOnlyInsideTheWrappers() throws {
        let sources = try Self.screenSources()
        #expect(Self.hits("enqueueWriteFromSynchronousContext(", in: sources) == [Self.inboxVM: 1, Self.detailVM: 1])
        #expect(Self.hits("enqueueWriteFromSynchronousContext {", in: sources).isEmpty)
        #expect(Self.hits("registerGestureIntent(", in: sources) == [Self.inboxVM: 1, Self.detailVM: 1])
        #expect(Self.hits("enqueueWriteAfterPriorAdmissions", in: sources).isEmpty)
        #expect(Self.hits("performCoordinatedRoleMove(", in: sources).isEmpty)
        #expect(Self.hits(".enqueueWrite {", in: sources).merging(
            Self.hits(".enqueueWrite(", in: sources), uniquingKeysWith: +) == [Self.inboxVM: 1],
                "the list's only unstamped enqueue is markAllAsRead's sweep")
        let inbox = try #require(sources[Self.inboxVM])
        #expect(inbox.contains("func markAllAsRead()"))
    }

    @Test("Each wrapper binds the view's own stamp: the one the list's caller passes, the detail's openStamp")
    func wrappersBindTheViewStamp() throws {
        let sources = try Self.screenSources()
        let inbox = try #require(sources[Self.inboxVM])
        #expect(Self.hits("$gestureStamp.withValue(stamp)", in: [Self.inboxVM: inbox]) == [Self.inboxVM: 2],
                "the list's two wrappers bind the stamp their caller passes")
        #expect(inbox.contains("private func enqueueAsShown(stamp: UInt64, "))
        #expect(inbox.contains("private func registerIntentAsShown(stamp: UInt64, "))
        let detail = try #require(sources[Self.detailVM])
        #expect(detail.contains("let openStamp = FolderResetGeneration.current()"))
        #expect(Self.hits("$gestureStamp.withValue(openStamp)", in: [Self.detailVM: detail]) == [Self.detailVM: 3],
                "the producer check and the two wrappers")
        #expect(Self.hits("FolderResetGeneration.current()", in: sources)
                == [Self.inboxVM: 5, Self.detailVM: 1, "TabMail/Views/Settings/SettingsView.swift": 1],
                "a screen takes a fresh stamp only before its read: the list's initial stamp and full reads, its AI refresh read and the check after it, the detail's open, the Archive old messages sweep")
    }

    @Test("The list's producers require the caller's stamp and never read the list's own")
    func listProducersRequireTheCallersStamp() throws {
        let inbox = try #require(try Self.screenSources()[Self.inboxVM])
        for signature in [
            "func archive(_ messageId: String, stamp: UInt64)",
            "func archiveThread(_ messageIds: [String], stamp: UInt64)",
            "func delete(_ messageId: String, stamp: UInt64)",
            "func deleteThread(_ messageIds: [String], stamp: UInt64)",
            "func toggleRead(_ messageId: String, stamp: UInt64)",
            "func markRead(_ messageIds: [String], stamp: UInt64)",
            "func toggleFlag(_ messageId: String, stamp: UInt64)",
            "func applyManualTag(_ messageId: String, tag: ActionTag?, stamp: UInt64)",
            "func move(_ messageId: String, toFolderPath: String, stamp: UInt64)",
            "_ messageIds: [String], toFolderPath: String, accountId: String, stamp: UInt64\n",
        ] {
            #expect(inbox.contains(signature), "producer signature changed: \(signature)")
        }
        #expect(!inbox.contains("stamp: UInt64?"), "a producer's stamp is optional, so it can fall back to a later one")
        let reads = inbox.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.contains("displayStamp") }
        #expect(reads == [
            "private(set) var displayStamp = FolderResetGeneration.current()",
            "if displayStamp != readStamp { displayStamp = readStamp }",
            "if displayStamp != readStamp { displayStamp = readStamp }",
        ], "the list reads its own stamp only where a full read is applied: \(reads)")
        // resetMessages is synchronous: the stamp is the line before its read.
        #expect(inbox.contains("let readStamp = FolderResetGeneration.current()\n        loadedMessages = fetchPage(before: nil) ?? []\n"),
                "resetMessages takes its stamp somewhere other than immediately before its read")
    }

    @Test("The label sheet admits only under the stamp it was opened with")
    func labelSheetAdmitsUnderItsOpenStamp() throws {
        let sources = try Self.screenSources()
        #expect(Self.hits("admittedOrdinaryActionTargets(", in: sources) == [Self.labelSheet: 2])
        #expect(Self.hits("$gestureStamp.withValue(resetStamp)", in: sources) == [Self.labelSheet: 2])
    }

    @Test("InboxView reads the list's stamp with its rows, opens its sheets with the row's stamp and runs their gestures under it")
    func inboxViewCarriesTheRenderedStamp() throws {
        let view = try #require(try Self.screenSources()[Self.inboxView])
        let hits = { (token: String) in Self.hits(token, in: [Self.inboxView: view])[Self.inboxView] ?? 0 }
        // normalListView and triageView, each in the evaluation that reads its rows.
        #expect(hits("viewModel.displayStamp") == 2)
        #expect(hits("let listStamp = viewModel.displayStamp") == 2)
        for state in ["moveMessageId", "moveThreadGroup", "labelMenuMessage"] {
            let sets = view.components(separatedBy: "\(state) = ").dropFirst()
                .filter { !$0.hasPrefix("nil") }
            #expect(sets.count == 1, "\(state) is set outside its open helper (\(sets.count) sites)")
        }
        #expect(hits("sheetStamp = ") == 3, "sheetStamp is set outside the three open helpers")
        #expect(hits("sheetStamp = stamp") == 3, "an open helper takes a stamp other than the row's")
        #expect(hits("resetStamp: sheetStamp)") == 1, "the label sheet runs under a stamp other than its own")
        #expect(hits("stamp: sheetStamp)") == 2, "a Move sheet move runs under a stamp other than its own")
    }

    @Test("No screen calls the account manager's read, flag, tag or move directly; Settings' stamped sweep is the one exception")
    func noDirectUnstampedManagerGestures() throws {
        let sources = try Self.screenSources()
        var found: [String: Int] = [:]
        for name in ["markRead", "markUnread", "markFlagged", "move", "applyManualTag"] {
            found.merge(Self.hits("AccountManager.shared.\(name)(", in: sources), uniquingKeysWith: +)
        }
        #expect(found == ["TabMail/Views/Settings/SettingsView.swift": 1], "direct unstamped gesture calls: \(found)")
    }

    /// The view models reach the account manager through `manager`. Every such
    /// gesture call today sits inside an `enqueueAsShown` closure (the list's
    /// archive, delete, move, thread moves and markRead; the detail's one queued
    /// move) or in `markAllAsRead`'s sweep; a new one outside them would run with
    /// no stamp bound. A changed count means a call was added or moved: put it
    /// behind a wrapper, then update the count here.
    @Test("The view models call the account manager's read, flag, tag and move only from their stamped closures")
    func viewModelManagerGesturesStayInsideTheWrappers() throws {
        let sources = try Self.screenSources()
        let inbox = try #require(sources[Self.inboxVM])
        let detail = try #require(sources[Self.detailVM])
        func counts(_ text: String) -> [String: Int] {
            var out: [String: Int] = [:]
            for name in ["move", "markRead", "markUnread", "markFlagged", "applyManualTag", "markReadBeforeRoleMove"] {
                let count = text.components(separatedBy: "manager.\(name)(").count - 1
                if count > 0 { out[name] = count }
            }
            return out
        }
        let inboxCounts = counts(inbox)
        let detailCounts = counts(detail)
        #expect(inboxCounts == ["move": 5, "markRead": 2, "markReadBeforeRoleMove": 3],
                "the list's manager gesture calls changed: \(inboxCounts)")
        #expect(detailCounts == ["move": 1, "markReadBeforeRoleMove": 1],
                "the detail's manager gesture calls changed: \(detailCounts)")
    }
}
