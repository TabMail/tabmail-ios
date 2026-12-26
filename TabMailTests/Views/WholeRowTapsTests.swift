/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// A `.plain` button takes no tap where its label is empty, unless the label has a content shape. Only a real touch
/// shows it, so these checks hold the shape in place: the last thing on the label, inside the button.
@Suite("Rows that take a tap on their whole width (ios#2252)")
@MainActor
struct WholeRowTapsTests {
    @Test("the label filter's, an email's labels', the template list's and Search's rows take a tap on their empty part", arguments: [
        ("LabelFilterPickerView", "Text(label.name) .foregroundStyle(.primary) Spacer() } "),
        ("UserLabelMenuView", "Text(label.name) .foregroundStyle(.primary) Spacer() } "),
        ("UserLabelMenuView", "Spacer() if isCreating { ProgressView() .controlSize(.small) } } "),
        ("SearchView", "Text(\"Search older emails\") .font(.subheadline) .foregroundStyle(Theme.accent) Spacer() } "),
        ("SearchView", "SearchResultRow(result: result, query: query) "),
        ("TemplatesListView", ".labelsHidden() } "),
    ])
    func theWholeRowTakesTheTap(view: String, end: String) throws {
        let folder = view == "TemplatesListView" ? "Settings" : "Inbox"
        let source = try ChatNewEmailRequestTests.source("TabMail/Views/\(folder)/\(view).swift")
        let rows = ChatNewEmailRequestTests.count(end, in: source)
        let whole = ChatNewEmailRequestTests.count(end + ".contentShape(Rectangle()) } .buttonStyle(.plain)", in: source)
        #expect(rows == 1)
        #expect(whole == 1)
    }
}
