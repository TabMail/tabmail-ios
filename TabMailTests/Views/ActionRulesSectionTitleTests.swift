/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
@testable import TabMail

/// The Action Rules title names the section with the most of its height inside the list's
/// visible band. Section frames are window coordinates (a `List` row does not see a coordinate
/// space named on the `List`), and the band is the list's window frame less its safe areas, so
/// a section scrolled up under the navigation bar does not count for the part the bar hides.
@Suite("Action Rules section title")
struct ActionRulesSectionTitleTests {

    /// A list filling the window, under a 100-point status and navigation bar and above a 34-point home indicator.
    private let band = MessageDetailView.ListBand(top: 100, bottom: 800)

    @Test("A section mostly under the navigation bar loses to the one being read")
    func sectionUnderTheBarLoses() {
        // delete: 700 high, 300 of it below the bar; archive: 350, all of it in view.
        let vis = [
            SectionVisibility(id: "delete", minY: -300, maxY: 400),
            SectionVisibility(id: "archive", minY: 400, maxY: 750),
            SectionVisibility(id: "reply", minY: 750, maxY: 1200),
        ]
        #expect(ActionRulesView.dominantSection(vis, in: band) == "archive")
    }

    @Test("A section wholly under the navigation bar counts nothing")
    func sectionWhollyUnderTheBarCountsNothing() {
        let vis = [
            SectionVisibility(id: "delete", minY: -200, maxY: 100),
            SectionVisibility(id: "archive", minY: 100, maxY: 120),
        ]
        #expect(ActionRulesView.dominantSection(vis, in: band) == "archive")
    }

    @Test("The part below the list's visible band does not count")
    func partBelowTheBandDoesNotCount() {
        // reply runs far below the band: only its 100 points inside count.
        let vis = [
            SectionVisibility(id: "archive", minY: 100, maxY: 250),
            SectionVisibility(id: "reply", minY: 700, maxY: 2000),
        ]
        #expect(ActionRulesView.dominantSection(vis, in: band) == "archive")
    }

    @Test("The settings area's rows are summed into one section")
    func settingsRowsAreSummed() {
        let vis = [
            SectionVisibility(id: "settings", minY: 100, maxY: 200),
            SectionVisibility(id: "settings", minY: 200, maxY: 300),
            SectionVisibility(id: "delete", minY: 300, maxY: 450),
        ]
        #expect(ActionRulesView.dominantSection(vis, in: band) == "settings")
    }

    @Test("No section reported names none")
    func noSectionNamesNone() {
        #expect(ActionRulesView.dominantSection([], in: band) == nil)
    }

    @Test("A row wholly under the bar takes nothing away from its section")
    func rowUnderTheBarSubtractsNothing() {
        // settings: one row under the bar, one 200 points in view; delete: 190 in view.
        let vis = [
            SectionVisibility(id: "settings", minY: 0, maxY: 60),
            SectionVisibility(id: "settings", minY: 60, maxY: 300),
            SectionVisibility(id: "delete", minY: 300, maxY: 490),
        ]
        #expect(ActionRulesView.dominantSection(vis, in: band) == "settings")
    }
}
