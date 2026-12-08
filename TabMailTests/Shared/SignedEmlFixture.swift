/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The RFC 822 text of an uploaded `.eml` for the nested-attachment tests
/// (ios#1731). `signed: false` gives `multipart/mixed { body, file }`;
/// `signed: true` gives `multipart/mixed { multipart/signed { body, smime.p7s }, file }`,
/// where the file comes after the signature among SwiftMail's attachments, so
/// it is listed without the signature and still opens from `fileIndex(signed:)`.
/// `headers` and both parts are CRLF lines without a trailing CRLF.
enum SignedEmlFixture {
    static func message(headers: String, bodyPart: String, filePart: String, signed: Bool) -> String {
        let content = signed
            ? "--outer\r\nContent-Type: multipart/signed; protocol=\"application/pkcs7-signature\"; micalg=sha-256; boundary=\"signed\"\r\n\r\n"
                + "--signed\r\n\(bodyPart)\r\n--signed\r\n"
                + "Content-Type: application/pkcs7-signature; name=\"smime.p7s\"\r\n"
                + "Content-Disposition: attachment; filename=\"smime.p7s\"\r\n\r\nSIGNATURE-BYTES\r\n--signed--\r\n\r\n"
            : "--outer\r\n\(bodyPart)\r\n"
        return "\(headers)\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=\"outer\"\r\n\r\n"
            + content + "--outer\r\n\(filePart)\r\n--outer--\r\n"
    }

    /// The file's position among SwiftMail's attachments of the `.eml`:
    /// after `smime.p7s` when signed.
    static func fileIndex(signed: Bool) -> Int { signed ? 1 : 0 }
}
