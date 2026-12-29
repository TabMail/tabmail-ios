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

/// An uploaded `.eml` with one HTML text and a file of every kind its sender's program can make of it (#2331). A file's
/// bytes are its name. The files SwiftMail leaves out of its list stand before the ones it lists.
enum EveryFileEmlFixture {
    typealias File = (name: String, type: String, disposition: String?, contentId: String?)
    /// What the app listed before #2331, in the order of the places it stored.
    static let listedBefore: [File] = [
        ("attached.pdf", "application/pdf", "attachment", nil), ("attached-id.pdf", "application/pdf", "attachment", "a1@example.com"),
        ("named.pdf", "application/pdf", nil, nil), ("inline.pdf", "application/pdf", "inline", nil),
        ("attached.png", "image/png", "attachment", nil), ("inline.txt", "text/plain", "inline", nil),
        ("named.png", "image/png", nil, nil)]
    static let leftOut: [File] = [
        ("id.pdf", "application/pdf", nil, "b1@example.com"), ("inline-id.pdf", "application/pdf", "inline", "b2@example.com"),
        ("id.txt", "text/plain", nil, "b3@example.com"), ("in-the-text.png", "image/png", nil, "shown@example.com"),
        ("inline-in-the-text.png", "image/png", "inline", "shown2@example.com"), ("unused.png", "image/png", nil, "b4@example.com"),
        ("inline-unused.png", "image/png", "inline", "b5@example.com"), ("inline.png", "image/png", "inline", nil)]
    static var names: [String] { (listedBefore + leftOut).map(\.name) }

    static func message(text: String) -> String {
        "From: Sam <sam@example.com>\r\nSubject: Inner\r\nDate: Wed, 01 Oct 2025 12:00:00 +0000\r\nMIME-Version: 1.0\r\n"
            + "Content-Type: multipart/mixed; boundary=\"in\"\r\n\r\n--in\r\nContent-Type: text/html; charset=utf-8\r\n\r\n"
            + "<p>\(text)</p><img src=\"cid:shown@example.com\"><img src=\"cid:shown2@example.com\">\r\n"
            + (leftOut + listedBefore).map(part).joined() + "--in--\r\n"
    }

    static func part(_ file: File) -> String {
        "--in\r\nContent-Type: \(file.type); name=\"\(file.name)\"\r\n"
            + (file.disposition.map { "Content-Disposition: \($0); filename=\"\(file.name)\"\r\n" } ?? "")
            + (file.contentId.map { "Content-ID: <\($0)>\r\n" } ?? "")
            + "Content-Transfer-Encoding: base64\r\n\r\n\(Data(file.name.utf8).base64EncodedString())\r\n"
    }
}
