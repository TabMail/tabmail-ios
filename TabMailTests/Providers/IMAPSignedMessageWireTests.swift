/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
import SwiftMail
@testable import TabMail

/// A signed email (`multipart/signed`, RFC 1847) read through the fake IMAP
/// server by the main app and by the notification extension: the signature
/// part (S/MIME `smime.p7s`) is not an attachment, and the files of the signed
/// content are listed and open as in an unsigned email (ios#1731).
@Suite("IMAP signed email attachments", .serialized)
struct IMAPSignedMessageWireTests {

    private static let pdf = Data("%PDF-1.4 report bytes".utf8)
    private static let signature = Data([0x30, 0x82, 0x05, 0x59, 0x06, 0x09])

    /// Where the signed body sits: the whole message, or the first part of an
    /// outer mixed body whose second part is the file (the signature is then
    /// section 1.2, as in the reported log).
    enum Shape: String, CaseIterable, Sendable {
        case signedMessageWithMixedContent, signedPartInMixedMessage
    }

    @Test("The PDF is listed and opens; smime.p7s is not listed, in the app and the extension",
          arguments: Shape.allCases)
    func signatureIsNotAnAttachment(_ shape: Shape) async throws {
        let text = Data("Signed body".utf8)
        let pdfWire = Data(Self.pdf.base64EncodedString().utf8)
        let sigWire = Data(Self.signature.base64EncodedString().utf8)
        let textPart = Data("Content-Type: text/plain; charset=utf-8\r\n\r\n".utf8) + text
        let pdfPart = Data(("Content-Type: application/pdf; name=\"report.pdf\"\r\n"
            + "Content-Disposition: attachment; filename=\"report.pdf\"\r\n"
            + "Content-Transfer-Encoding: base64\r\n\r\n").utf8) + pdfWire
        let sigPart = Data(("Content-Type: application/pkcs7-signature; name=\"smime.p7s\"\r\n"
            + "Content-Disposition: attachment; filename=\"smime.p7s\"\r\n"
            + "Content-Transfer-Encoding: base64\r\n\r\n").utf8) + sigWire
        let textStructure = "(\"TEXT\" \"PLAIN\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(text.count) 1)"
        let pdfStructure = "(\"APPLICATION\" \"PDF\" (\"NAME\" \"report.pdf\") NIL NIL \"BASE64\" \(pdfWire.count) NIL "
            + "(\"ATTACHMENT\" (\"FILENAME\" \"report.pdf\")) NIL)"
        let sigStructure = "(\"APPLICATION\" \"PKCS7-SIGNATURE\" (\"NAME\" \"smime.p7s\") NIL NIL \"BASE64\" \(sigWire.count) NIL "
            + "(\"ATTACHMENT\" (\"FILENAME\" \"smime.p7s\")) NIL)"
        let signedType = "multipart/signed; protocol=\"application/pkcs7-signature\"; micalg=sha-256; boundary=s"

        let contentType: String, body: Data, bodystructure: String
        let partBodies: [String: Data], pdfSection: String
        switch shape {
        case .signedMessageWithMixedContent:
            let mixed = Data("Content-Type: multipart/mixed; boundary=m\r\n\r\n--m\r\n".utf8) + textPart
                + Data("\r\n--m\r\n".utf8) + pdfPart + Data("\r\n--m--\r\n".utf8)
            contentType = signedType
            body = Data("--s\r\n".utf8) + mixed + Data("\r\n--s\r\n".utf8) + sigPart + Data("\r\n--s--\r\n".utf8)
            bodystructure = "((\(textStructure)\(pdfStructure) \"MIXED\")\(sigStructure) \"SIGNED\")"
            partBodies = ["1.1": text, "1.2": pdfWire, "2": sigWire]
            pdfSection = "1.2"
        case .signedPartInMixedMessage:
            let signed = Data("Content-Type: \(signedType)\r\n\r\n--s\r\n".utf8) + textPart
                + Data("\r\n--s\r\n".utf8) + sigPart + Data("\r\n--s--\r\n".utf8)
            contentType = "multipart/mixed; boundary=b"
            body = Data("--b\r\n".utf8) + signed + Data("\r\n--b\r\n".utf8) + pdfPart + Data("\r\n--b--\r\n".utf8)
            bodystructure = "((\(textStructure)\(sigStructure) \"SIGNED\")\(pdfStructure) \"MIXED\")"
            partBodies = ["1.1": text, "1.2": sigWire, "2": pdfWire]
            pdfSection = "2"
        }

        let reads = try await IMAPContentIdPartWireTests.read(
            contentType: contentType, body: body, bodystructure: bodystructure, partBodies: partBodies)
        #expect(reads.app.header.hasAttachments)
        #expect(reads.app.attachments.map(\.filename) == ["report.pdf"])
        #expect(reads.app.attachments.first?.section == pdfSection)
        #expect(reads.appFiles[pdfSection] == Self.pdf)
        #expect(reads.nse.metadata.hasAttachments)
        #expect(reads.nse.body.attachments.map(\.filename) == ["report.pdf"])
    }

    /// An uploaded `.eml` (octet-stream, base64) whose body is a signed part
    /// followed by a PDF: the app and the extension list the PDF and not its
    /// smime.p7s, under the section that opens the PDF.
    @Test("An uploaded signed .eml lists its PDF under the section that opens it, and not smime.p7s")
    func uploadedSignedEmlListsItsFileOnly() async throws {
        let text = Data("Outer body".utf8)
        let inner = SignedEmlFixture.message(
            headers: "From: signer@example.com\r\nTo: recipient@example.com\r\nSubject: Signed upload\r\n"
                + "Date: Wed, 2 Oct 2025 01:50:00 +0000",
            bodyPart: "Content-Type: text/plain; charset=utf-8\r\n\r\nSigned text",
            filePart: "Content-Type: application/pdf\r\nContent-Disposition: attachment; filename=\"report.pdf\"\r\n\r\nREPORT-PAYLOAD-BYTES",
            signed: true)
        let emlWire = Data(Data(inner.utf8).base64EncodedString().utf8)
        let emlPart = Data(("Content-Type: application/octet-stream; name=\"carrier.eml\"\r\n"
            + "Content-Disposition: attachment; filename=\"carrier.eml\"\r\n"
            + "Content-Transfer-Encoding: base64\r\n\r\n").utf8) + emlWire
        let reads = try await IMAPContentIdPartWireTests.read(
            contentType: "multipart/mixed; boundary=b",
            body: Data("--b\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n".utf8) + text
                + Data("\r\n--b\r\n".utf8) + emlPart + Data("\r\n--b--\r\n".utf8),
            bodystructure: "((\"TEXT\" \"PLAIN\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(text.count) 1)"
                + "(\"APPLICATION\" \"OCTET-STREAM\" (\"NAME\" \"carrier.eml\") NIL NIL \"BASE64\" \(emlWire.count) NIL "
                + "(\"ATTACHMENT\" (\"FILENAME\" \"carrier.eml\")) NIL) \"MIXED\")",
            partBodies: ["1": text, "2": emlWire])
        let pdfSection = EmlParsing.nestedSection(parent: "2", index: SignedEmlFixture.fileIndex(signed: true))
        #expect(reads.app.attachments.map(\.filename) == ["carrier.eml", "report.pdf"])
        #expect(reads.app.attachments.last?.section == pdfSection)
        #expect(reads.appFiles[pdfSection].flatMap { String(data: $0, encoding: .utf8) }?.contains("REPORT-PAYLOAD-BYTES") == true)
        #expect(reads.nse.body.attachments.map(\.filename) == ["carrier.eml", "report.pdf"])
        #expect(reads.nse.body.attachments.last?.section == pdfSection)
    }
}
