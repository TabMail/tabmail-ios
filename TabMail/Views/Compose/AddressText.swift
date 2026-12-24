/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import UIKit

/// Text with whole email addresses in it, on as many lines as it needs, that shows exactly its
/// characters (ADR-IOS-130). `Text` hyphenates a word too long for its line, and "exam-ple.net" is
/// another domain than "example.net", so this is a `UILabel` whose text has no language to hyphenate by. An
/// address goes to the next line before a dot, a hyphen or its "@", and inside a part only when that
/// part alone is longer than a line. A line never ends right after a hyphen of the address itself,
/// which would read as an added one.
struct AddressText: UIViewRepresentable {
    let text: String
    let style: UIFont.TextStyle

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        let size = UIContentSizeCategory(context.environment.dynamicTypeSize)
        let font = UIFont.preferredFont(
            forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: size))
        label.attributedText = Self.shown(text, font: font)
        label.accessibilityLabel = text
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView label: UILabel, context: Context) -> CGSize? {
        let width = proposal.width ?? .greatestFiniteMagnitude
        // The least a stack may give it: a label asked for no width answers with its full width.
        guard width > 0 else { return .zero }
        let fitting = label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: min(fitting.width.rounded(.up), width), height: fitting.height.rounded(.up))
    }

    static func shown(_ text: String, font: UIFont) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineBreakStrategy = []
        // "zxx" is the code for no language, which has no rules for hyphens. Without it a label shown in a SwiftUI view
        // hyphenates a part longer than a line, whatever its paragraph style says.
        return NSAttributedString(
            string: withBreaks(text),
            attributes: [.font: font, .foregroundColor: UIColor.label, .paragraphStyle: paragraph,
                         .languageIdentifier: "zxx"])
    }

    /// `text` with a zero-width space (a place to break) before each dot, "@" and hyphen, and a word
    /// joiner (no break) after each hyphen. Neither is drawn. The break before a hyphen keeps a part longer than a
    /// line from being cut right after it: such a cut heeds no joiner.
    static func withBreaks(_ text: String) -> String {
        text.replacingOccurrences(of: ".", with: "\u{200B}.")
            .replacingOccurrences(of: "@", with: "\u{200B}@")
            .replacingOccurrences(of: "-", with: "\u{200B}-\u{2060}")
    }
}
