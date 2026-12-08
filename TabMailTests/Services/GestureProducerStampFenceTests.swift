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
/// - The label sheet admits only under the stamp it was opened with.
/// - InboxView opens its Move and label sheets only through the helpers that take
///   the list's stamp first.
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

    @Test("Each wrapper binds the view's own stamp: the list's displayStamp (or a sheet's), the detail's openStamp")
    func wrappersBindTheViewStamp() throws {
        let sources = try Self.screenSources()
        let inbox = try #require(sources[Self.inboxVM])
        #expect(inbox.contains("$gestureStamp.withValue(stamp ?? displayStamp)"))
        #expect(inbox.contains("$gestureStamp.withValue(displayStamp)"))
        let detail = try #require(sources[Self.detailVM])
        #expect(detail.contains("let openStamp = FolderResetGeneration.current()"))
        #expect(Self.hits("$gestureStamp.withValue(openStamp)", in: [Self.detailVM: detail]) == [Self.detailVM: 3],
                "the producer check and the two wrappers")
        #expect(Self.hits("FolderResetGeneration.current()", in: sources)
                == [Self.inboxVM: 3, Self.detailVM: 1, "TabMail/Views/Settings/SettingsView.swift": 1],
                "a screen takes a fresh stamp only before its read: the list's full reads, the detail's open, the Archive old messages sweep")
    }

    @Test("The label sheet admits only under the stamp it was opened with")
    func labelSheetAdmitsUnderItsOpenStamp() throws {
        let sources = try Self.screenSources()
        #expect(Self.hits("admittedOrdinaryActionTargets(", in: sources) == [Self.labelSheet: 2])
        #expect(Self.hits("$gestureStamp.withValue(resetStamp)", in: sources) == [Self.labelSheet: 2])
    }

    @Test("InboxView opens its Move and label sheets only through the helpers that take the list's stamp")
    func inboxSheetsOpenOnlyThroughTheStampHelpers() throws {
        let view = try #require(try Self.screenSources()[Self.inboxView])
        for state in ["moveMessageId", "moveThreadGroup", "labelMenuMessage"] {
            let sets = view.components(separatedBy: "\(state) = ").dropFirst()
                .filter { !$0.hasPrefix("nil") }
            #expect(sets.count == 1, "\(state) is set outside its open helper (\(sets.count) sites)")
        }
        #expect(Self.hits("sheetStamp = viewModel.displayStamp", in: [Self.inboxView: view]) == [Self.inboxView: 3])
    }
}
