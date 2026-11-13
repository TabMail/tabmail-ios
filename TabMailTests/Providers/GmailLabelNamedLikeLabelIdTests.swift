/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Testing
@testable import TabMail

/// THE PROPERTY: a Gmail user label is shown under the name the user gave it,
/// whatever that name is. Gmail's own label ids look like `Label_42`, and a
/// name of that shape hides a label only when the name is not a name at all
/// but the raw id standing in for one. `labels.list` always returns the
/// label's display name, so a user label it lists as `Label_5` is a folder in
/// the folder list and a label in the label menu, while Gmail's auto-created
/// labels (`Notes`, ...) and the legacy `tm_*` labels stay hidden.
///
/// Driven end to end on `FakeHTTP` through production `GmailProvider.fetchFolders`
/// / `findLabelByName` and `SyncEngine.applyFolderList` on a real `DatabasePool`.
@Suite("A Gmail user label named like a label id is shown", .serialized, .processGlobalState)
struct GmailLabelNamedLikeLabelIdTests {
    private static let accountId = "label-shaped-name-gmail"

    /// `Label_77` is a user label the user named `Label_5`; `Label_8` is one
    /// whose name happens to equal its own id (the shape test fixtures that
    /// serve `name = id` produce). `Label_3` is Gmail's auto-created `Notes`.
    private static let labelsJSON = #"""
    { "labels": [
      { "id": "INBOX", "name": "INBOX", "type": "system" },
      { "id": "Label_77", "name": "Label_5", "type": "user" },
      { "id": "Label_8", "name": "Label_8", "type": "user" },
      { "id": "Label_100", "name": "Work", "type": "user" },
      { "id": "Label_3", "name": "Notes", "type": "user" },
      { "id": "Label_9", "name": "tm_reply", "type": "user" }
    ] }
    """#

    private static func makeProvider(_ scenario: FakeHTTP.Scenario) -> GmailProvider {
        scenario.register(path: "/labels", method: "GET", response: .json(raw: labelsJSON))
        return GmailProvider(
            userEmail: "\(accountId)@example.com", accessToken: { _ in "fake-access-token" }, session: scenario.session)
    }

    @Test("A user label named Label_N is a folder, a label, and found by name; system and tm_ labels stay hidden")
    func labelShapedNameIsShown() async throws {
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let scenario = FakeHTTP.Scenario()
        defer { scenario.close() }
        let provider = Self.makeProvider(scenario)
        let account = try FolderEpochTestFixture.makeAccount(id: Self.accountId, provider: .gmail, pool: pool)

        let folders = try await provider.fetchFolders()
        let customFolders = Set(folders.filter { $0.role == .custom }.map(\.path))
        #expect(customFolders == ["Label_77", "Label_8", "Label_100"],
                "every user label the user named is a folder; Notes and tm_reply are not")
        #expect(folders.first { $0.path == "Label_77" }?.name == "Label_5")

        _ = try await pool.write { db in
            try SyncEngine.applyFolderList(folders, account: account, db: db)
        }
        let storedFolderPaths = try await pool.read { db in
            try Set(Folder.filter(Column("accountId") == Self.accountId).fetchAll(db).map(\.path))
        }
        #expect(storedFolderPaths.isSuperset(of: ["Label_77", "Label_8", "Label_100"]))

        let labelNames = try await pool.read { db in
            try UserLabelStore.allLabels(accountId: Self.accountId, in: db).map(\.name)
        }
        #expect(labelNames.contains("Label_5"), "the user's label named Label_5 is in the label menu")
        #expect(labelNames.contains("Work"))
        #expect(!labelNames.contains("Notes"))
        #expect(!labelNames.contains("tm_reply"))

        let found = try await provider.findLabelByName("label_5")
        #expect(found?.id == "Label_77")
        #expect(found?.name == "Label_5")
    }

    /// The name hides a label only where it IS the raw id: a stored label row
    /// named after its own id, or a bare keyword. A provider display name of the
    /// same shape belongs to the user.
    @Test("The Label_N shape hides only a raw id standing in for a name")
    func labelShapeHidesOnlyRawIds() {
        #expect(UserLabelStore.shouldExcludeLabel(id: "Label_77", name: "Label_5") == false)
        #expect(UserLabelStore.shouldExcludeLabel(id: "Label_46", name: "Label_46") == true)
        #expect(UserLabelStore.shouldExcludeLabel(name: "Label_46") == true)
        #expect(UserLabelStore.isGmailSystemLabel(id: "Label_77", name: "Label_5") == false)
        #expect(UserLabelStore.isGmailSystemLabel(id: "Label_46") == true)
    }
}
