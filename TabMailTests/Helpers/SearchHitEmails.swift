/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
@testable import TabMail

/// The emails behind the search entries a test indexed. The assistant's search lists a hit only when its email is
/// there, so a test of the search itself stores both, as a sync does.
enum SearchHitEmails {
    static func store(_ records: [FTSHeaderRecord], in pool: DatabasePool) async throws {
        try await pool.write { db in
            for record in records {
                let parts = record.headerId.split(separator: ":", maxSplits: 2).map(String.init)
                guard parts.count == 3 else { continue }
                let folderId = MessageIdentity.folderId(accountId: parts[0], folderPath: parts[1])
                if try Account.fetchOne(db, key: parts[0]) == nil {
                    var account = Account(emailAddress: "\(parts[0])@example.com", displayName: "Test", provider: .gmail)
                    account.id = parts[0]
                    try account.insert(db)
                }
                if try Folder.fetchOne(db, key: folderId) == nil {
                    try Folder(name: parts[1], path: parts[1], role: .inbox, accountId: parts[0]).insert(db)
                }
                try MessageHeader(
                    messageId: parts[2], subject: record.subject, from: record.from, fromAddress: record.from, to: record.to,
                    date: Date(timeIntervalSince1970: Double(record.dateMs) / 1000), snippet: "", folderId: folderId,
                    accountId: parts[0], folderPath: parts[1], isInInbox: true).insert(db)
            }
        }
    }
}
