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
