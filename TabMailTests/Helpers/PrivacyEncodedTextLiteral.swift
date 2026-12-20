/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

@testable import TabMail

/// Tests write a stored knowledge base, rules or writing style with no hidden values as a plain literal: an encoded text
/// with no entries. Test target only: the app builds every stored text from its store, with its entries.
extension PrivacyEncodedText: @retroactive ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self.init(text: value, values: .empty)
    }
}
