/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Provider-agnostic attachment reference. Maps 1:1 to main app's `AttachmentInfo`.
struct AttachmentRef: Sendable, Codable {
    let filename: String
    let contentType: String
    /// Provider-specific locator: IMAP MIME section number / Gmail attachment ID / Graph attachment ID.
    let section: String
    let size: Int
    /// Content-Transfer-Encoding for IMAP decoding (e.g. "base64", "quoted-printable"). Nil for REST.
    let encoding: String?
    /// The section of the attached email this file is inside; `nil` for a file of the email itself. The app reads the
    /// notification's stored list as `AttachmentInfo`, whose key this is. `nil` is not encoded.
    var parentEmlSection: String? = nil

    /// The files of an attached email read from its own bytes, which are the attachment at `section`. `encoding` is
    /// that attachment's, not the file's: a tap on one of them fetches the attachment again and takes the file out of it.
    static func files(of email: EmlParsing.Parsed, section: String, encoding: String?) -> [AttachmentRef] {
        email.nested.map {
            AttachmentRef(
                filename: $0.filename, contentType: $0.contentType,
                section: EmlParsing.nestedSection(parent: section, index: $0.index),
                size: $0.size, encoding: encoding, parentEmlSection: section)
        }
    }
}

/// A downloaded inline image, for `BodyRenderer.render` to show where the body
/// references its Content-ID.
struct InlineImageRef: Sendable {
    let contentId: String   // e.g. "image001.png@01D12345" (no angle brackets)
    let contentType: String // e.g. "image/png"
    let data: Data
    /// The image as a file: `BodyRenderer.render` lists it when the body does not
    /// show it, so every inline image is shown or listed, never neither. nil for
    /// a part that is not an image (the provider decides).
    let file: AttachmentRef?

    init(contentId: String, contentType: String, data: Data, file: AttachmentRef? = nil) {
        self.contentId = contentId
        self.contentType = contentType
        self.data = data
        self.file = file
    }
}
