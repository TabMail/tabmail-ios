/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import UIKit

extension View {
    /// For a `TextEditor` that shows `text`: it does not scroll, and is as tall as the text.
    @ViewBuilder func growsWithText(_ text: String) -> some View {
        if #available(iOS 26.5, *) {
            scrollDisabled(true)
        } else {
            scrollDisabled(true).modifier(MeasuredAfterEachChange(text: text))
        }
    }
}

/// Works around a SwiftUI bug in iOS 26.0: a `TextEditor` that does not scroll is measured once and not again when its
/// text changes, so new lines, and the cursor on them, stay out of view (ios#2103). Measured on simulators: 26.0 has
/// the bug, 26.5 and 27.2 do not; the versions between were not tested and get the workaround too.
/// Delete this file, and use `scrollDisabled(true)` again, once the app's lowest version is iOS 26.5 or later.
private struct MeasuredAfterEachChange: ViewModifier {
    let text: String
    /// The text the last typing left in the editor; `text` differs from it when the app put in another one.
    @State private var typed: String?
    @State private var replacements = 0
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .focused($isFocused)
            // After typing, a new `contentSize` makes SwiftUI measure the editor again. It is set in the same turn as
            // the typing: the scroll to the cursor that follows needs the new height.
            .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidChangeNotification)) { note in
                guard isFocused, let editor = note.object as? UITextView, !editor.isScrollEnabled else { return }
                editor.contentSize.height = editor.sizeThatFits(
                    CGSize(width: editor.bounds.width, height: .greatestFiniteMagnitude)).height
                typed = editor.text
            }
            // After the app put in another text, the same step does not work: the editor's height stays one text behind,
            // at whatever moment it is done. A new editor is measured afresh. It does not have the keyboard, nor
            // VoiceOver's place; the undo history and the selection are lost on every iOS version when the app
            // replaces the text.
            .id(replacements)
            .onChange(of: text) {
                guard text != typed else { return }
                typed = nil
                replacements += 1
            }
    }
}
