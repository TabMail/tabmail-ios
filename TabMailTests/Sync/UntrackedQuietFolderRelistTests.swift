/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// An untracked IMAP folder nothing changed in is listed once, then left alone:
/// a second change pass reads its STATUS and sends no listing.
@Suite("A quiet untracked folder is not listed again", .serialized)
struct UntrackedQuietFolderRelistTests {
    private typealias E = IMAPChangeEngineTests

    /// The server shapes that leave every folder untracked (no change reader).
    /// - `enableNotAcknowledged`: CONDSTORE and ENABLE advertised, ENABLE
    ///   CONDSTORE answered with an empty `* ENABLED`.
    /// - `noUidPlus`: CONDSTORE and ENABLE advertised and acknowledged, no UIDPLUS.
    static let shapes = ["enableNotAcknowledged", "noUidPlus"]

    static func capabilities(_ shape: String) -> [String] {
        let base = FakeIMAPServer.defaultCapabilities + ["ENABLE", "CONDSTORE"]
        return shape == "noUidPlus" ? base.filter { $0 != "UIDPLUS" } : base
    }

    @Test("A second change pass over a quiet untracked folder lists nothing", arguments: shapes)
    func quietFolderIsListedOnce(_ shape: String) async throws {
        try await E.withWorld("quiet-relist-\(shape)", capabilities: Self.capabilities(shape),
                              serverUIDs: [1, 2, 3], localUIDs: [1, 2, 3]) { w in
            if shape == "enableNotAcknowledged" { w.server.setIgnoresEnableCondStore(true) }
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            let first = try w.folder()
            #expect(first.changeCursor == nil, "precondition: the folder is untracked")
            let start = w.server.recordedCommands().count
            _ = try await w.engine.performDeltaSync(account: w.account, provider: w.provider)
            let fetches = w.server.recordedCommands().dropFirst(start).filter { $0.uppercased().contains("FETCH") }
            let stored = try w.folder().lastKnownHighestModSeq
            #expect(fetches.isEmpty, "nothing changed, yet the folder was listed again (stored MODSEQ \(String(describing: stored))): \(Array(fetches))")
            #expect(try w.uids() == ["1", "2", "3"])
        }
    }
}
