/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
@testable import TabMail

/// A refused Drafts deletion is EXPLAINED, and explained exactly once per gesture
/// (#147). Pins the decision in `DraftDeleteRefusalNotice.text`, the pure hop
/// between `InboxViewModel.delete` / `deleteThread` reporting a refusal and the
/// view showing a notice.
///
/// Same reach caveat as `InboxErrorBannerTests`: no test here constructs
/// `InboxView`, so the wiring from the four un-hide sites to this function is
/// covered by inspection, not assertion.
struct DraftDeleteRefusalNoticeTests {

    @Test("a refused single-row deletion in the Drafts list produces the notice")
    func singleRefusalIsExplained() {
        #expect(DraftDeleteRefusalNotice.text(refused: ["d1"], outboxHeld: [], isDraftsContext: true)
            == DraftDeleteRefusalNotice.message)
    }

    @Test("a thread gesture with several refused members produces ONE notice, identical to the single-row one — no per-member duplicates")
    func threadRefusalCollapsesToOneNotice() {
        let single = DraftDeleteRefusalNotice.text(refused: ["d1"], outboxHeld: [], isDraftsContext: true)
        let many = DraftDeleteRefusalNotice.text(refused: ["d1", "d2", "d3", "d4", "d5"], outboxHeld: [], isDraftsContext: true)
        #expect(many != nil)
        #expect(many == single)
    }

    @Test("a refused draft that waits in the Outbox is named as such, also as one of several; another's doesn't count")
    func outboxHeldDraftIsNamed() {
        func text(_ refused: [String]) -> String? {
            DraftDeleteRefusalNotice.text(refused: refused, outboxHeld: ["d2"], isDraftsContext: true)
        }
        #expect(text(["d2"]) == DraftDeleteRefusalNotice.inOutboxMessage)
        #expect(text(["d1", "d2"]) == DraftDeleteRefusalNotice.inOutboxMessage)
        #expect(text(["d1"]) == DraftDeleteRefusalNotice.message)
        #expect(text([]) == nil)
    }

    @Test("a successful deletion (nothing refused) produces no notice")
    func successProducesNoNotice() {
        #expect(DraftDeleteRefusalNotice.text(refused: [], outboxHeld: [], isDraftsContext: true) == nil)
    }

    @Test("a refused deletion outside the Drafts list keeps its existing silent un-hide")
    func nonDraftsRefusalIsSilent() {
        #expect(DraftDeleteRefusalNotice.text(refused: ["d1"], outboxHeld: [], isDraftsContext: false) == nil)
        #expect(DraftDeleteRefusalNotice.text(refused: ["d1", "d2", "d3"], outboxHeld: [], isDraftsContext: false) == nil)
    }

    @Test("the copy names no identifiers and says the draft is still available")
    func copyIsPlainLanguage() {
        let text = DraftDeleteRefusalNotice.message
        #expect(text.contains("still in Drafts"))
        #expect(!text.contains(":"))
        #expect(!text.contains("UID"))
    }
}
