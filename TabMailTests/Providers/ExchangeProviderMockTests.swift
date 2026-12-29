/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import Synchronization
@testable import TabMail
import SwiftMail

/// Integration tests for `ExchangeProvider.fetchMessage` and `fetchAttachment`
/// via the URLProtocol-level `FakeHTTP` mock.
///
/// These cover the three Microsoft Graph paths that are load-bearing for
/// `.eml`-style nested message rendering:
///
/// 1. `#microsoft.graph.itemAttachment` discovery on a message → `$expand` of
///    `microsoft.graph.itemattachment/item` with a `$select` cast to
///    `microsoft.graph.message` (envelope and body, no files) → marker emission;
///    the attached email's files are listed when it is opened
///    (`AttachmentInfo.filesListedOnOpen`), never by the read. Graph has no list
///    of its own for them: `.../microsoft.graph.itemattachment/item/attachments`
///    is a 400 (measured).
/// 2. The compound `"outerId|innerId"` section → `fetchAttachment` takes the
///    file's bytes from the plain expansion of the attached email; there is no
///    route to the file by id (a 400, measured).
/// 3. When the nested `item.hasAttachments == false`, nothing is marked to be
///    listed on open.
///
/// All response bodies are synthesised at test time from the schema cited in
/// `TabMailTests/Fixtures/README.md` (Microsoft Graph v1.0 — attachment
/// resource, itemAttachment resource, attachment-get, attachment-list).
/// `.serialized` — `FakeHTTP` state is process-global. Running tests in this
/// suite in parallel would race on matcher registration.
@Suite("ExchangeProvider — HTTP-level integration", .serialized, .processGlobalState)
struct ExchangeProviderMockTests {

    @Test("A foreign-host Graph nextLink is refused before any authenticated request")
    func foreignHostNextLinkIsRefusedBeforeRequest() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }

        let provider = ExchangeProvider(
            userEmail: "test@example.com",
            accessToken: { _ in "fake-graph-token" },
            session: http.session
        )

        do {
            _ = try await provider.listMessageIdsPage(
                folder: "inbox",
                pageToken: "https://example.com/v1.0/me/messages?$skiptoken=foreign"
            )
            Issue.record("a foreign-host Graph nextLink must be rejected")
        } catch ProviderError.invalidURL {
            // Expected: reject the untrusted absolute URL before authentication or I/O.
        } catch {
            Issue.record("expected ProviderError.invalidURL, got \(error)")
        }

        #expect(http.recordedCalls().isEmpty)
    }

    // MARK: - Test 1: itemAttachment envelope expand + marker

    @Test("fetchMessage reads an itemAttachment's envelope and body with a cast $select, emits the marker, lists no files")
    func itemAttachmentExpandAndFallback() async throws {
        FakeHTTP.reset()
        defer { FakeHTTP.reset() }

        let messageId = "msg-graph-1"
        let outerAttId = "outer-itemattachment-id"

        // Top-level message JSON — schema per
        // learn.microsoft.com/en-us/graph/api/resources/message
        let topLevelJSON = """
        {
          "id": "\(messageId)",
          "subject": "Top level",
          "from": {"emailAddress": {"name": "Sender", "address": "sender@example.com"}},
          "toRecipients": [{"emailAddress": {"address": "recipient@example.com"}}],
          "receivedDateTime": "2025-10-02T01:50:00Z",
          "isRead": true,
          "hasAttachments": true,
          "body": {"contentType": "html", "content": "<p>Outer body</p>"}
        }
        """
        FakeHTTP.register(path: "/messages/\(messageId)?", method: "GET", response: .json(raw: topLevelJSON))

        // /attachments list — one itemAttachment, no file attachments.
        // Schema per learn.microsoft.com/en-us/graph/api/message-list-attachments.
        let attachmentsJSON = """
        {
          "value": [
            {
              "@odata.type": "#microsoft.graph.itemAttachment",
              "id": "\(outerAttId)",
              "name": "Fwd: nested message.eml",
              "contentType": "message/rfc822",
              "size": 9876,
              "isInline": false
            }
          ]
        }
        """
        FakeHTTP.register(path: "/messages/\(messageId)/attachments", method: "GET", response: .json(raw: attachmentsJSON))

        // $expand call with the cast $select — returns envelope + body +
        // hasAttachments=true, and no attachments (measured).
        let expandedJSON = """
        {
          "@odata.type": "#microsoft.graph.itemAttachment",
          "id": "\(outerAttId)",
          "name": "Fwd: nested message.eml",
          "contentType": "message/rfc822",
          "size": 9876,
          "item": {
            "subject": "Nested message subject",
            "from": {"emailAddress": {"name": "Nested Sender", "address": "nested@example.com"}},
            "toRecipients": [{"emailAddress": {"address": "to1@example.com"}}, {"emailAddress": {"address": "to2@example.com"}}],
            "receivedDateTime": "2025-10-01T12:00:00Z",
            "body": {"contentType": "html", "content": "<p>Nested body text</p>"},
            "hasAttachments": true
          }
        }
        """
        FakeHTTP.register(
            path: "/messages/\(messageId)/attachments/\(outerAttId)?",
            method: "GET",
            response: .json(raw: expandedJSON)
        )

        let provider = ExchangeProvider(
            userEmail: "test@example.com",
            accessToken: { _ in "fake-graph-token" },
            session: FakeHTTP.makeSession()
        )

        let info = try await provider.fetchMessage(id: messageId, folder: "INBOX")

        // Top body + marker concatenated into htmlBody.
        let html = try #require(info.htmlBody)
        #expect(html.contains("Outer body"))
        #expect(html.contains("class=\"tm-eml-section\""))
        #expect(html.contains("data-filename=\"Fwd: nested message.eml\""))
        #expect(html.contains("data-subject=\"Nested message subject\""))
        #expect(html.contains("Nested body text"))

        // Only the top-level attachment (the .eml itself); its files are listed
        // when it is opened.
        #expect(info.attachments.count == 1)
        let topLevel = info.attachments.first { $0.section == outerAttId }
        #expect(topLevel != nil)
        #expect(topLevel?.parentEmlSection == nil)
        #expect(topLevel?.filesListedOnOpen == true)

        // The read asked for the envelope with the cast $select, and never for
        // the attached email's files.
        let calls = FakeHTTP.recordedCalls().map { $0.url }
        #expect(calls.contains {
            $0.contains("/attachments/\(outerAttId)?$expand=\(ExchangeProvider.attachedEmailEnvelopeExpand)")
        })
        #expect(!calls.contains { $0.contains("/microsoft.graph.itemattachment/item/attachments") })
    }

    /// A crafted display name on an attached message's From, To or Cc stays
    /// inside its own mailbox in the header block the attachment renders.
    @Test("An attached message's crafted display names read back as one mailbox each")
    func itemAttachmentCraftedNamesStayInsideTheirMailbox() async throws {
        FakeHTTP.reset()
        defer { FakeHTTP.reset() }

        let messageId = "msg-graph-crafted"
        let attachmentId = "crafted-itemattachment-id"
        let filename = "crafted.eml"
        let crafted = #"x" <hidden@example.com>, "y"#
        let received = ISO8601DateFormatter().string(from: Date())
        func json(_ object: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }
        func recipient(_ address: String) -> [String: Any] {
            ["emailAddress": ["name": crafted, "address": address]]
        }
        let topLevel: [String: Any] = [
            "id": messageId, "subject": "Outer",
            "from": ["emailAddress": ["address": "sender@example.com"]],
            "receivedDateTime": received, "isRead": true, "hasAttachments": true,
            "body": ["contentType": "html", "content": "<p>Outer body</p>"]
        ]
        let attachment: [String: Any] = [
            "@odata.type": "#microsoft.graph.itemAttachment", "id": attachmentId,
            "name": filename, "contentType": "message/rfc822", "size": 256, "isInline": false
        ]
        var expanded = attachment
        expanded["item"] = [
            "subject": "Nested", "from": recipient("bob@example.com"),
            "toRecipients": [recipient("ann@example.com")], "ccRecipients": [recipient("bex@example.com")],
            "receivedDateTime": received, "hasAttachments": false,
            "body": ["contentType": "html", "content": "<p>Nested body text</p>"]
        ] as [String: Any]
        FakeHTTP.register(path: "/messages/\(messageId)?", method: "GET", response: .json(raw: try json(topLevel)))
        FakeHTTP.register(path: "/messages/\(messageId)/attachments", method: "GET", response: .json(raw: try json(["value": [attachment]])))
        FakeHTTP.register(path: "/messages/\(messageId)/attachments/\(attachmentId)?", method: "GET", response: .json(raw: try json(expanded)))

        let provider = ExchangeProvider(
            userEmail: "test@example.com",
            accessToken: { _ in "fake-graph-token" },
            session: FakeHTTP.makeSession()
        )
        let info = try await provider.fetchMessage(id: messageId, folder: "INBOX")

        let html = try #require(info.htmlBody)
        #expect(html.contains("Nested body text"))
        let metadata = try #require(EmailFilter.parseEmlSectionMetadata(html: html, filename: filename))
        for (field, address) in [(metadata.from, "bob@example.com"), (metadata.toList, "ann@example.com"), (metadata.ccList, "bex@example.com")] {
            let value = try #require(field)
            #expect(AddressParser.parseAddressList(value).flatMap(\.mailboxes)
                == [SwiftMail.EmailAddress(name: crafted, address: address)])
        }
    }

    // MARK: - Test 2: compound section → correct download URL

    @Test("fetchAttachment with compound section takes the file's bytes from the attached email's plain expansion")
    func compoundSectionDownloadsFromNestedItemPath() async throws {
        FakeHTTP.reset()
        defer { FakeHTTP.reset() }

        let messageId = "msg-download"
        let outerAttId = "outer-id"
        let innerAttId = "inner-id"
        let fileBytes = Data("hello nested attachment".utf8)
        let base64 = fileBytes.base64EncodedString()

        let expectedPath = "/messages/\(messageId)/attachments/\(outerAttId)?$expand=\(ExchangeProvider.attachedEmailPlainExpand)"

        // The plain expansion: the attached email with every file and its
        // contentBytes (standard base64), measured.
        let responseJSON = """
        {
          "@odata.type": "#microsoft.graph.itemAttachment",
          "id": "\(outerAttId)",
          "item": {
            "@odata.type": "#microsoft.graph.message",
            "hasAttachments": true,
            "attachments": [
              {"@odata.type": "#microsoft.graph.fileAttachment", "id": "sibling-id", "name": "other.txt",
               "contentType": "text/plain", "size": 5, "isInline": false, "contentBytes": "b3RoZXI="},
              {"@odata.type": "#microsoft.graph.fileAttachment", "id": "\(innerAttId)", "name": "leaf.pdf",
               "contentType": "application/pdf", "size": \(fileBytes.count), "isInline": false,
               "contentBytes": "\(base64)"}
            ]
          }
        }
        """
        FakeHTTP.register(path: "/messages/\(messageId)/attachments/\(outerAttId)?", method: "GET", response: .json(raw: responseJSON))

        let provider = ExchangeProvider(
            userEmail: "test@example.com",
            accessToken: { _ in "tok" },
            session: FakeHTTP.makeSession()
        )

        let compoundId = "\(outerAttId)|\(innerAttId)"
        let data = try await provider.fetchAttachment(messageId: messageId, attachmentId: compoundId)

        #expect(data == fileBytes)
        let urls = FakeHTTP.recordedCalls().map { $0.url }
        #expect(urls.contains { $0.hasSuffix(expectedPath) })
        #expect(!urls.contains { $0.contains("/attachments/\(compoundId)") })  // NOT the plain form
        #expect(!urls.contains { $0.contains("/item/attachments/") })  // no route by id (a 400)
    }

    // MARK: - Test 2.5: file-uploaded .eml (filename-based, fileAttachment)

    /// `signed`: the `.eml` body is a signed part, so its `smime.p7s` comes before
    /// the PDF among SwiftMail's attachments; it is not listed, and the PDF keeps
    /// the position `nestedBytes` reads (ios#1731).
    @Test("fetchMessage + fetchAttachment round-trip for file-uploaded .eml with nested PDF",
          arguments: [false, true])
    func fileUploadedEmlEndToEnd(signed: Bool) async throws {
        FakeHTTP.reset()
        defer { FakeHTTP.reset() }

        let messageId = "msg-upload"
        let emlAttId = "uploaded-eml-attid"

        // Synthesize an RFC 822 `.eml` payload with envelope + one text/html
        // body + one application/pdf attachment. Transfer-encode the PDF bytes
        // as base64 inside the .eml (RFC 2045) so EMLParser's own
        // transfer-decoding gets exercised too.
        let pdfPayloadText = "%%SYNTHETIC-PDF-BYTES%%"
        let innerRfc822 = SignedEmlFixture.message(
            headers: "From: Uploaded <uploaded@example.com>\r\nTo: Me <me@example.com>\r\n"
                + "Subject: ENVELOPE SUBJECT\r\nDate: Wed, 2 Oct 2025 01:50:00 +0000",
            bodyPart: "Content-Type: text/html; charset=utf-8\r\n\r\n<p>INNER BODY</p>",
            filePart: "Content-Type: application/pdf\r\nContent-Disposition: attachment; filename=\"nested-report.pdf\"\r\n\r\n\(pdfPayloadText)",
            signed: signed)
        let innerBytes = Data(innerRfc822.utf8)

        // Graph message with hasAttachments=true, then one fileAttachment
        // whose filename ends `.eml`. Schema per learn.microsoft.com/
        // en-us/graph/api/resources/fileattachment.
        let topLevelJSON = """
        {
          "id": "\(messageId)",
          "subject": "Outer",
          "from": {"emailAddress": {"address": "outer@example.com"}},
          "receivedDateTime": "2025-10-02T01:50:00Z",
          "hasAttachments": true,
          "body": {"contentType": "html", "content": "<p>top body</p>"}
        }
        """
        FakeHTTP.register(path: "/messages/\(messageId)?", method: "GET", response: .json(raw: topLevelJSON))

        let attachmentsListJSON = """
        {
          "value": [
            {
              "@odata.type": "#microsoft.graph.fileAttachment",
              "id": "\(emlAttId)",
              "name": "report.eml",
              "contentType": "application/octet-stream",
              "size": \(innerBytes.count),
              "isInline": false
            }
          ]
        }
        """
        FakeHTTP.register(path: "/messages/\(messageId)/attachments", method: "GET", response: .json(raw: attachmentsListJSON))

        // fileAttachment detail: contentBytes is standard base64 of the
        // entire .eml file payload (Graph always returns contentBytes
        // base64-encoded, per attachment-get reference).
        let fileAttachmentJSON = """
        {
          "@odata.type": "#microsoft.graph.fileAttachment",
          "id": "\(emlAttId)",
          "name": "report.eml",
          "contentType": "application/octet-stream",
          "size": \(innerBytes.count),
          "contentBytes": "\(innerBytes.base64EncodedString())"
        }
        """
        FakeHTTP.register(path: "/messages/\(messageId)/attachments/\(emlAttId)", method: "GET", response: .json(raw: fileAttachmentJSON))

        let provider = ExchangeProvider(
            userEmail: "test@example.com",
            accessToken: { _ in "tok" },
            session: FakeHTTP.makeSession()
        )

        // === Part 1: fetchMessage surfaces marker + nested attachment ===

        let info = try await provider.fetchMessage(id: messageId, folder: "INBOX")
        let html = try #require(info.htmlBody)

        #expect(html.contains("top body"))
        #expect(html.contains("class=\"tm-eml-section\""))
        #expect(html.contains("data-filename=\"report.eml\""))
        #expect(html.contains("data-subject=\"ENVELOPE SUBJECT\""))
        #expect(html.contains("INNER BODY"))

        let topLevel = info.attachments.first { $0.section == emlAttId }
        #expect(topLevel != nil)
        #expect(topLevel?.parentEmlSection == nil)

        #expect(!info.attachments.contains { $0.filename == "smime.p7s" })
        let nested = info.attachments.first { $0.filename == "nested-report.pdf" }
        let pdfAtt = try #require(nested)
        #expect(pdfAtt.parentEmlSection == emlAttId)
        #expect(pdfAtt.contentType == "application/pdf")
        let expectedCompound = EmlParsing.nestedSection(parent: emlAttId, index: SignedEmlFixture.fileIndex(signed: signed))
        #expect(pdfAtt.section == expectedCompound)

        // === Part 2: fetchAttachment compound path returns nested bytes ===

        let fetchedBytes = try await provider.fetchAttachment(
            messageId: messageId, attachmentId: pdfAtt.section
        )
        // EMLParser may include trailing line-ending bytes; check content
        // instead of exact byte-count match.
        let fetchedString = String(data: fetchedBytes, encoding: .utf8) ?? ""
        #expect(fetchedString.contains("%%SYNTHETIC-PDF-BYTES%%"))
    }

    // MARK: - Test 2.6: a signed email, kept by Exchange as one `smime.p7m` file

    /// The signed email's MIME as Graph returns it in `smime.p7m`'s
    /// `contentBytes`, in the shape measured on a test mailbox (ios#1822): one
    /// `multipart/signed` entity, its content a `multipart/mixed` with the text,
    /// two files and an attached email, then the `smime.p7s` signature.
    private static let signedEntity = [
        "Content-Type: multipart/signed; protocol=\"application/pkcs7-signature\";\r\n",
        "\tmicalg=sha-256; boundary=\"----SIGNED\"\r\n\r\n",
        "------SIGNED\r\nContent-Type: multipart/mixed; boundary=\"m\"\r\n\r\n",
        "--m\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nSigned body.\r\n",
        "--m\r\nContent-Type: application/pdf; name=\"report.pdf\"\r\n",
        "Content-Disposition: attachment; filename=\"report.pdf\"\r\nContent-Transfer-Encoding: base64\r\n\r\n",
        "\(Data("%PDF-1.4\nreport bytes\n".utf8).base64EncodedString())\r\n",
        "--m\r\nContent-Type: text/csv; name=\"table.csv\"\r\n",
        "Content-Disposition: attachment; filename=\"table.csv\"\r\n\r\na,b\r\n",
        "--m\r\nContent-Type: message/rfc822\r\n",
        "Content-Disposition: attachment; filename=\"Fwd.eml\"\r\n\r\n",
        "Subject: Forwarded\r\nFrom: Sender <sender@example.com>\r\n\r\nForwarded text.\r\n",
        "--m--\r\n\r\n",
        "------SIGNED\r\nContent-Type: application/pkcs7-signature; name=\"smime.p7s\"\r\n",
        "Content-Disposition: attachment; filename=\"smime.p7s\"\r\n\r\nSIGNATURE-BYTES\r\n",
        "------SIGNED--\r\n",
    ].joined()

    /// Register a message whose only Graph attachment is the signed email's
    /// `smime.p7m`, its bytes answered by `p7m`.
    private static func registerSignedMessage(
        messageId: String, p7mId: String, p7m: FakeHTTP.CannedResponse, body: (type: String, content: String) = ("text", "Signed body.")
    ) {
        FakeHTTP.register(path: "/messages/\(messageId)?", method: "GET", response: .json(raw: """
        {"id": "\(messageId)", "subject": "Signed", "receivedDateTime": "2025-10-02T01:50:00Z",
         "hasAttachments": true, "body": {"contentType": "\(body.type)", "content": "\(body.content)"}}
        """))
        FakeHTTP.register(path: "/messages/\(messageId)/attachments", method: "GET", response: .json(raw: """
        {"value": [{"@odata.type": "#microsoft.graph.fileAttachment", "id": "\(p7mId)", "name": "smime.p7m",
                    "contentType": "multipart/signed", "size": 4096, "isInline": false}]}
        """))
        FakeHTTP.register(path: "/messages/\(messageId)/attachments/\(p7mId)", method: "GET", response: p7m)
    }

    private static func p7mDetail(id: String, contentBytes: String) -> FakeHTTP.CannedResponse {
        .json(raw: """
        {"@odata.type": "#microsoft.graph.fileAttachment", "id": "\(id)", "name": "smime.p7m",
         "contentType": "multipart/signed", "size": 4096, "contentBytes": "\(contentBytes)"}
        """)
    }

    /// A signed email lists its own files at the top level in place of
    /// `smime.p7m`, without the `smime.p7s` signature, as IMAP and Gmail list
    /// it; each file's section is the p7m's compound section, and a tap on it
    /// returns that file's bytes. Its attached email has no body marker, so a
    /// tap opens it as a file (its bytes), not the rendered-email sheet.
    @Test("fetchMessage lists a signed email's files in place of smime.p7m, and a tap returns each file")
    func signedMessageListsItsFilesInPlaceOfP7m() async throws {
        FakeHTTP.reset()
        defer { FakeHTTP.reset() }

        let messageId = "msg-signed"
        let p7mId = "p7m-attid"
        Self.registerSignedMessage(messageId: messageId, p7mId: p7mId, p7m: Self.p7mDetail(
            id: p7mId, contentBytes: Data(Self.signedEntity.utf8).base64EncodedString()))

        let provider = ExchangeProvider(
            userEmail: "test@example.com",
            accessToken: { _ in "tok" },
            session: FakeHTTP.makeSession()
        )

        let info = try await provider.fetchMessage(id: messageId, folder: "INBOX")

        #expect(info.attachments.map(\.filename) == ["report.pdf", "table.csv", "Fwd.eml"])
        #expect(info.attachments.map(\.section) == [
            EmlParsing.nestedSection(parent: p7mId, index: 0),
            EmlParsing.nestedSection(parent: p7mId, index: 1),
            EmlParsing.nestedSection(parent: p7mId, index: 2),
        ])
        #expect(info.attachments.map(\.contentType) == ["application/pdf", "text/csv", "message/rfc822"])
        #expect(info.attachments.allSatisfy { $0.parentEmlSection == nil })
        // Graph's body is the signed text; nothing is added to it.
        #expect(info.textBody == "Signed body.")
        #expect(!(info.htmlBody ?? "").contains("tm-eml-section"))

        try #require(info.attachments.count == 3)
        let pdf = try await provider.fetchAttachment(messageId: messageId, attachmentId: info.attachments[0].section)
        #expect(pdf == Data("%PDF-1.4\nreport bytes\n".utf8))
        let csv = try await provider.fetchAttachment(messageId: messageId, attachmentId: info.attachments[1].section)
        #expect(String(decoding: csv, as: UTF8.self).hasPrefix("a,b"))

        let attachedEmail = info.attachments[2]
        let opensSheet = AttachmentListView.opensRenderedEmail(attachedEmail)
        #expect(!opensSheet)
        let eml = try await provider.fetchAttachment(messageId: messageId, attachmentId: attachedEmail.section)
        #expect(String(decoding: eml, as: UTF8.self).contains("Forwarded text."))
        // An attached email listed by its whole part has a marker and opens the sheet.
        let wholePart = AttachmentInfo(filename: "Fwd.eml", contentType: "message/rfc822", section: "2", size: 10, encoding: nil)
        let wholePartOpensSheet = AttachmentListView.opensRenderedEmail(wholePart)
        #expect(wholePartOpensSheet)
        // An email uploaded as a file (named `.eml`, any content type) follows the same rule.
        let nestedUpload = AttachmentInfo(filename: "Note.eml", contentType: "application/octet-stream",
                                          section: EmlParsing.nestedSection(parent: p7mId, index: 0), size: 10, encoding: nil)
        let wholeUpload = AttachmentInfo(filename: "Note.eml", contentType: "application/octet-stream",
                                         section: "att-1", size: 10, encoding: nil)
        let nestedUploadOpensSheet = AttachmentListView.opensRenderedEmail(nestedUpload)
        let wholeUploadOpensSheet = AttachmentListView.opensRenderedEmail(wholeUpload)
        #expect(!nestedUploadOpensSheet)
        #expect(wholeUploadOpensSheet)
    }

    /// Graph gives a signed email's picture only inside `smime.p7m`, so the text can't show it (#2331).
    @Test("fetchMessage lists a signed email's picture that its text refers to, as nothing shows it")
    func signedMessageListsItsPicture() async throws {
        FakeHTTP.reset()
        defer { FakeHTTP.reset() }
        let page = "<p>Signed body.</p><img src=\\\"cid:logo@example.com\\\">"
        let entity = SignedEmlFixture.message(
            headers: "Subject: Signed",
            bodyPart: "Content-Type: multipart/related; boundary=\"rel\"\r\n\r\n--rel\r\nContent-Type: text/html\r\n\r\n<p>Signed body.</p>\r\n"
                + "--rel\r\nContent-Type: image/png; name=\"logo.png\"\r\nContent-Disposition: inline; filename=\"logo.png\"\r\n"
                + "Content-ID: <logo@example.com>\r\n\r\nLOGO\r\n--rel--",
            filePart: "Content-Type: application/pdf\r\nContent-Disposition: attachment; filename=\"report.pdf\"\r\n\r\nPDF", signed: true)
        Self.registerSignedMessage(messageId: "msg-logo", p7mId: "p7m-logo", p7m: Self.p7mDetail(
            id: "p7m-logo", contentBytes: Data(entity.utf8).base64EncodedString()), body: ("html", page))
        let provider = ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "tok" }, session: FakeHTTP.makeSession())

        let info = try await provider.fetchMessage(id: "msg-logo", folder: "INBOX")

        #expect(info.htmlBody?.contains("cid:logo@example.com") == true, "control: the text refers to it")
        #expect(info.inlineImages.isEmpty, "nothing to show it with")
        #expect(info.attachments.map(\.filename) == ["report.pdf", "logo.png"])
        let logo = try #require(info.attachments.last)
        let bytes = try await provider.fetchAttachment(messageId: "msg-logo", attachmentId: logo.section)
        #expect(String(decoding: bytes, as: UTF8.self).hasPrefix("LOGO"))
    }

    /// A `smime.p7m` whose bytes do not parse (`unreadable: false`, empty
    /// bytes) or cannot be read (`unreadable: true`, a 404) stays one plain
    /// file, as before.
    @Test("fetchMessage keeps smime.p7m as one plain file when its bytes cannot be read or parsed",
          arguments: [false, true])
    func signedMessageThatDoesNotParseStaysOneFile(unreadable: Bool) async throws {
        FakeHTTP.reset()
        defer { FakeHTTP.reset() }

        let messageId = "msg-signed-bad"
        let p7mId = "p7m-bad-attid"
        Self.registerSignedMessage(messageId: messageId, p7mId: p7mId,
                                   p7m: unreadable ? .status(404) : Self.p7mDetail(id: p7mId, contentBytes: ""))

        let provider = ExchangeProvider(
            userEmail: "test@example.com",
            accessToken: { _ in "tok" },
            session: FakeHTTP.makeSession()
        )

        let info = try await provider.fetchMessage(id: messageId, folder: "INBOX")

        #expect(info.attachments.map(\.filename) == ["smime.p7m"])
        #expect(info.attachments.map(\.section) == [p7mId])
        #expect(info.attachments.map(\.contentType) == ["multipart/signed"])
        // The read was attempted.
        #expect(FakeHTTP.recordedCalls().contains { $0.url.hasSuffix("/attachments/\(p7mId)") })
    }

    /// Only a file whose content type is `multipart/signed` is read as a
    /// signed email: an encrypted `smime.p7m` (`application/pkcs7-mime`) and
    /// an attached email are not.
    @Test("isSignedMessageFile matches only a multipart/signed file attachment")
    func isSignedMessageFileMatchesOnlySignedFiles() throws {
        func meta(_ odataType: String, _ contentType: String?) throws -> GraphAttachmentMeta {
            var object: [String: Any] = ["id": "a", "name": "smime.p7m", "@odata.type": odataType]
            if let contentType { object["contentType"] = contentType }
            return try JSONDecoder().decode(GraphAttachmentMeta.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let file = "#microsoft.graph.fileAttachment"
        let signed = try meta(file, "multipart/signed")
        let signedWithParameters = try meta(file, "Multipart/Signed; protocol=\"application/pkcs7-signature\"")
        let encrypted = try meta(file, "application/pkcs7-mime")
        let otherMultipart = try meta(file, "multipart/mixed")
        let untyped = try meta(file, nil)
        let attachedEmail = try meta("#microsoft.graph.itemAttachment", "multipart/signed")
        #expect(ExchangeProvider.isSignedMessageFile(signed))
        #expect(ExchangeProvider.isSignedMessageFile(signedWithParameters))
        #expect(!ExchangeProvider.isSignedMessageFile(encrypted))
        #expect(!ExchangeProvider.isSignedMessageFile(otherMultipart))
        #expect(!ExchangeProvider.isSignedMessageFile(untyped))
        #expect(!ExchangeProvider.isSignedMessageFile(attachedEmail))
    }

    /// A draft that holds a signed email keeps its `smime.p7m` as one file and
    /// its bytes are not read: the draft's next save pairs files by name, so a
    /// p7m listed as its inner files would be deleted from the server.
    @Test("fetchDraftCopy keeps a signed draft's smime.p7m as one file and does not read it")
    func signedDraftKeepsItsP7m() async throws {
        FakeHTTP.reset()
        defer { FakeHTTP.reset() }

        let messageId = "msg-signed-draft"
        let p7mId = "p7m-draft-attid"
        Self.registerSignedMessage(messageId: messageId, p7mId: p7mId, p7m: Self.p7mDetail(
            id: p7mId, contentBytes: Data(Self.signedEntity.utf8).base64EncodedString()))

        let provider = ExchangeProvider(
            userEmail: "test@example.com",
            accessToken: { _ in "tok" },
            session: FakeHTTP.makeSession()
        )

        let copy = try await provider.fetchDraftCopy(identity: .outlook(graphId: messageId))
        let info = try #require(copy)

        #expect(info.attachments.map(\.filename) == ["smime.p7m"])
        #expect(info.attachments.map(\.section) == [p7mId])
        #expect(!FakeHTTP.recordedCalls().contains { $0.url.contains("/attachments/\(p7mId)") })
    }

    // MARK: - Test 3: hasAttachments=false → nothing listed on open

    @Test("fetchMessage marks no files to list on open when inner item.hasAttachments == false")
    func skipsFallbackWhenNoNestedAttachments() async throws {
        FakeHTTP.reset()
        defer { FakeHTTP.reset() }

        let messageId = "msg-no-nested"
        let outerAttId = "outer-id"

        let topLevelJSON = """
        {"id": "\(messageId)", "receivedDateTime": "2025-10-02T01:50:00Z", "hasAttachments": true,
         "body": {"contentType": "html", "content": "<p>Top</p>"}}
        """
        FakeHTTP.register(path: "/messages/\(messageId)?", method: "GET", response: .json(raw: topLevelJSON))

        let attachmentsJSON = """
        {"value": [{"@odata.type": "#microsoft.graph.itemAttachment", "id": "\(outerAttId)",
                    "name": "small.eml", "contentType": "message/rfc822", "size": 100, "isInline": false}]}
        """
        FakeHTTP.register(path: "/messages/\(messageId)/attachments", method: "GET", response: .json(raw: attachmentsJSON))

        // Expand returns hasAttachments=false — nothing to list on open.
        let expandedJSON = """
        {
          "@odata.type": "#microsoft.graph.itemAttachment",
          "id": "\(outerAttId)",
          "name": "small.eml",
          "item": {
            "subject": "Small nested",
            "receivedDateTime": "2025-10-01T12:00:00Z",
            "body": {"contentType": "html", "content": "<p>Tiny</p>"},
            "hasAttachments": false
          }
        }
        """
        FakeHTTP.register(
            path: "/messages/\(messageId)/attachments/\(outerAttId)?",
            method: "GET",
            response: .json(raw: expandedJSON)
        )

        // Intentionally DO NOT register the nested list URL — it is a 400 on
        // Graph. The assertion below checks the URL was never touched.

        let provider = ExchangeProvider(
            userEmail: "test@example.com",
            accessToken: { _ in "tok" },
            session: FakeHTTP.makeSession()
        )

        let info = try await provider.fetchMessage(id: messageId, folder: "INBOX")
        let html = try #require(info.htmlBody)
        #expect(html.contains("class=\"tm-eml-section\""))

        // Only the .eml top-level chip — no nested PDFs, none to list on open.
        #expect(info.attachments.count == 1)
        #expect(info.attachments.first?.parentEmlSection == nil)
        #expect(info.attachments.first?.filesListedOnOpen == nil)

        // Verify fallback URL was NOT called.
        let urls = FakeHTTP.recordedCalls().map { $0.url }
        let fallbackPrefix = "/microsoft.graph.itemattachment/item/attachments"
        #expect(!urls.contains { $0.contains(fallbackPrefix) })
    }
}

@Suite("ExchangeProvider — draft delete HTTP")
struct ExchangeProviderDraftDeleteHTTPTests {
    private func provider(
        _ http: FakeHTTP.Scenario,
        accessToken: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String = { _ in
            "initial-token"
        }
    ) -> ExchangeProvider {
        ExchangeProvider(
            userEmail: "owner@example.com",
            accessToken: accessToken,
            session: http.session
        )
    }

    private func delete(
        _ provider: ExchangeProvider,
        draftId: String
    ) async throws {
        try await provider.deleteDraft(identity: .outlook(graphId: draftId))
    }

    private func expectExchangeNetworkError(
        _ error: Error,
        statusCode: Int,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard case ProviderError.networkError(let underlying) = error else {
            Issue.record("expected ProviderError.networkError, got \(error)", sourceLocation: sourceLocation)
            return
        }
        let nsError = underlying as NSError
        #expect(nsError.domain == "Exchange", sourceLocation: sourceLocation)
        #expect(nsError.code == statusCode, sourceLocation: sourceLocation)
    }

    @Test("DELETE 204 succeeds through the production owner")
    func deleteSuccess() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let draftId = "graph-draft-success"
        http.register(
            path: "/messages/\(draftId)",
            method: "DELETE",
            response: .status(204)
        )

        try await delete(provider(http), draftId: draftId)

        let calls = http.recordedCalls()
        #expect(calls.count == 1)
        guard calls.count == 1 else { return }
        #expect(calls[0].method == "DELETE")
        #expect(calls[0].url.contains("/v1.0/me/messages/\(draftId)"))
        #expect(calls[0].body == nil)
    }

    @Test("DELETE 404 is idempotent success")
    func deleteAlreadyGone() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let draftId = "graph-draft-gone"
        http.register(
            path: "/messages/\(draftId)",
            method: "DELETE",
            response: .status(404)
        )

        try await delete(provider(http), draftId: draftId)

        let calls = http.recordedCalls()
        #expect(calls.count == 1)
        #expect(calls.allSatisfy { $0.method == "DELETE" })
    }

    @Test("DELETE refreshes authentication once after 401 and succeeds")
    func deleteRefreshesOnceAfter401() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let draftId = "graph-draft-auth"
        let requestCount = Mutex(0)
        http.register(path: "/messages/\(draftId)", method: "DELETE") { _ in
            requestCount.withLock { count in
                count += 1
                return count == 1 ? .status(401) : .status(204)
            }
        }
        let tokenRequests = Mutex<[Bool]>([])

        try await delete(
            provider(http) { forceRefresh in
                tokenRequests.withLock { $0.append(forceRefresh) }
                return forceRefresh ? "fresh-token" : "initial-token"
            },
            draftId: draftId
        )

        let calls = http.recordedCalls()
        #expect(calls.count == 2)
        #expect(calls.allSatisfy { $0.method == "DELETE" })
        #expect(tokenRequests.withLock { $0 } == [false, true])
    }

    @Test("a second 401 fails after exactly one forced refresh")
    func deleteDoesNotRefreshTwice() async {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let draftId = "graph-draft-auth-exhausted"
        http.register(
            path: "/messages/\(draftId)",
            method: "DELETE",
            response: .status(401)
        )
        let tokenRequests = Mutex<[Bool]>([])

        do {
            try await delete(
                provider(http) { forceRefresh in
                    tokenRequests.withLock { $0.append(forceRefresh) }
                    return forceRefresh ? "fresh-token" : "initial-token"
                },
                draftId: draftId
            )
            Issue.record("a repeated 401 must throw")
        } catch {
            expectExchangeNetworkError(error, statusCode: 401)
        }

        #expect(http.recordedCalls().count == 2)
        #expect(tokenRequests.withLock { $0 } == [false, true])
    }

    @Test("DELETE exhausts the bounded 429 retry policy as a retryable provider failure")
    func deleteExhausts429Retries() async {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let draftId = "graph-draft-rate-limited"
        http.register(
            path: "/messages/\(draftId)",
            method: "DELETE",
            response: .status(429)
        )

        do {
            try await delete(provider(http), draftId: draftId)
            Issue.record("an exhausted 429 must throw")
        } catch {
            expectExchangeNetworkError(error, statusCode: 429)
        }

        // One initial request plus the production helper's three bounded retries.
        #expect(http.recordedCalls().count == 4)
    }

    @Test("DELETE preserves a transport failure for upstream retry")
    func deleteTransportFailureThrows() async {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let draftId = "graph-draft-transport"
        http.register(
            path: "/messages/\(draftId)",
            method: "DELETE",
            response: .transportError(.networkConnectionLost)
        )

        do {
            try await delete(provider(http), draftId: draftId)
            Issue.record("a transport failure must throw")
        } catch {
            let urlError = error as? URLError
            #expect(urlError?.code == .networkConnectionLost)
        }

        #expect(http.recordedCalls().count == 1)
    }

    @Test("a non-retryable HTTP failure is classified without another request")
    func deleteOtherStatusFailsWithoutRetry() async {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let draftId = "graph-draft-server-error"
        http.register(
            path: "/messages/\(draftId)",
            method: "DELETE",
            response: .status(500)
        )

        do {
            try await delete(provider(http), draftId: draftId)
            Issue.record("a 500 must throw")
        } catch {
            expectExchangeNetworkError(error, statusCode: 500)
        }

        #expect(http.recordedCalls().count == 1)
    }

    @Test("a non-Outlook draft identity fails before authentication or HTTP")
    func deleteRejectsWrongIdentityBeforeNetwork() async {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        let tokenRequests = Mutex<[Bool]>([])
        let exchange = provider(http) { forceRefresh in
            tokenRequests.withLock { $0.append(forceRefresh) }
            return "unused-token"
        }

        do {
            try await exchange.deleteDraft(identity: .gmail(resourceId: "wrong-provider"))
            Issue.record("a non-Outlook identity must throw")
        } catch {
            guard case ProviderError.actionIdentityResolutionFailed = error else {
                Issue.record("expected actionIdentityResolutionFailed, got \(error)")
                return
            }
        }

        #expect(tokenRequests.withLock { $0 }.isEmpty)
        #expect(http.recordedCalls().isEmpty)
    }
}

@Suite("ExchangeProvider — request selection wiring")
struct ExchangeProviderSelectionWiringTests {
    private static let graphBase = "https://graph.microsoft.com/v1.0/me"

    // Literal wire oracles, deliberately independent of production selections.
    // An extra field on a lean header/backfill route is a behavior change and
    // must fail this test rather than updating its own expectation transitively.
    private static let headerFields =
        "id,subject,from,toRecipients,ccRecipients,bccRecipients,replyTo,"
        + "receivedDateTime,isRead,flag,hasAttachments,internetMessageId,"
        + "conversationId,categories,bodyPreview"
    private static let metadataFields = "\(headerFields),parentFolderId"
    private static let backfillFields = "\(headerFields),body"
    private static let fullFields = "\(headerFields),body,parentFolderId"
    // The listings, the header reads and the details batch also expand Outlook's
    // last verb and threading ids, right after their `$select`
    // (`ExchangeGraphMessageRequest.selection`), as do the backfill reads
    // (`fetchSingleBackfill`, the older-mail walk and the catch-up); search, the
    // full read and the message delta do not. The expansion is the provider's own constant:
    // it names three Graph properties, whose wire form `OutlookLastVerbTests` pins.
    private static let lastVerb = GraphAPI.extendedPropertiesExpandParameter

    private func provider(_ http: FakeHTTP.Scenario) -> ExchangeProvider {
        ExchangeProvider(
            userEmail: "selection-wiring@example.com",
            accessToken: { _ in "fake-graph-token" },
            session: http.session
        )
    }

    private func messageJSON(
        id: String,
        category: String,
        parentFolderId: String? = nil
    ) -> String {
        let parentField = parentFolderId.map { ", \"parentFolderId\": \"\($0)\"" } ?? ""
        return """
        {
          "id": "\(id)",
          "receivedDateTime": "2020-01-14T12:00:00Z",
          "hasAttachments": false,
          "body": {"contentType": "text", "content": "body"},
          "categories": ["\(category)"]\(parentField)
        }
        """
    }

    private func pageJSON(id: String, category: String) -> String {
        "{\"value\":[\(messageJSON(id: id, category: category))]}"
    }

    private func registerRouteResponses(_ http: FakeHTTP.Scenario) {
        http.register(
            path: "/mailFolders/fetch-route/messages?",
            response: .json(raw: pageJSON(id: "fetch-route", category: "category-fetch"))
        )
        http.register(
            path: "/mailFolders/search-route/messages?",
            response: .json(raw: pageJSON(id: "search-route", category: "category-search"))
        )
        http.register(
            path: "/mailFolders/older-route/messages?",
            response: .json(raw: pageJSON(id: "older-route", category: "category-older"))
        )
        http.register(
            path: "/messages/full-route?",
            response: .json(raw: messageJSON(
                id: "full-route", category: "category-full", parentFolderId: "folder-full"))
        )
        http.register(
            path: "/messages/full-route/attachments",
            response: .json(raw: "{\"value\":[]}")
        )
        http.register(
            path: "/messages/backfill-route?",
            response: .json(raw: messageJSON(
                id: "backfill-route", category: "category-backfill"))
        )
        http.register(
            path: "/messages/headers-route?",
            response: .json(raw: messageJSON(
                id: "headers-route", category: "category-headers"))
        )
        // The Inbox's message delta carries the header fields on its page.
        http.register(
            path: "/mailFolders/delta-route/messages/delta",
            response: .json(raw: "{\"value\":[\(messageJSON(id: "delta-route", category: "category-delta"))],"
                + "\"@odata.deltaLink\":\"https://graph.microsoft.com/v1.0/me/mailFolders/delta-route/messages/delta?$deltatoken=t1\"}")
        )
        // Message details go out as one Graph `$batch`; its item answers the
        // single GET it carries.
        let detailsBody = messageJSON(
            id: "details-route", category: "category-details",
            parentFolderId: "folder-details")
        http.register(
            path: "/$batch", method: "POST",
            response: .json(raw: "{\"responses\":[{\"id\":\"0\",\"status\":200,\"body\":\(detailsBody)}]}")
        )
    }

    private func exerciseEveryRoute(
        _ exchange: ExchangeProvider
    ) async throws -> [ExchangeGraphMessageRequest: MessageHeaderInfo] {
        var parsed: [ExchangeGraphMessageRequest: MessageHeaderInfo] = [:]

        let fetched = try await exchange.fetchMessages(
            folder: "fetch-route", limit: 10, offset: 0)
        let fetchedHeader = try #require(fetched.first)
        parsed[.fetchMessages] = fetchedHeader

        let offsetFetched = try await exchange.fetchMessages(
            folder: "fetch-route", limit: 5, offset: 3)
        let offsetHeader = try #require(offsetFetched.first)
        #expect(offsetHeader.userLabelIds == ["category-fetch"])
        #expect(offsetHeader.userLabelIdsAreAuthoritative)

        let full = try await exchange.fetchMessage(id: "full-route", folder: "ignored")
        parsed[.fetchMessage] = full.header

        let backfill = await exchange.fetchBackfillBatch(ids: ["backfill-route"], concurrency: 1)
        var backfillResults: [BackfillResult] = []
        for await result in backfill {
            backfillResults.append(result)
        }
        #expect(backfillResults.count == 1)
        let backfillResult = try #require(backfillResults.first)
        #expect(backfillResult.error == nil)
        let backfillHeader = try #require(backfillResult.header)
        parsed[.fetchSingleBackfill] = backfillHeader

        let searched = try await exchange.search(
            query: "route", folder: "search-route", after: nil, before: nil)
        let searchedHeader = try #require(searched.first)
        parsed[.search] = searchedHeader

        let headers = try await exchange.fetchMessageHeaders(
            ids: ["headers-route"], batchSize: 50, interBatchDelay: 0)
        let listedHeader = try #require(headers.first)
        parsed[.fetchMessageHeaders] = listedHeader

        let older = try await exchange.fetchOlderMessages(
            folder: "older-route", before: Date(timeIntervalSince1970: 1_600_000_000),
            limit: 10)
        let olderHeader = try #require(older.first)
        parsed[.fetchOlderMessages] = olderHeader

        let details = try await exchange.fetchMessageDetails(ids: ["details-route"]).details
        #expect(details.count == 1)
        guard details.count == 1 else { return parsed }
        let detail = try #require(details.first)
        #expect(detail.parentFolderId == "folder-details")
        parsed[.fetchMessageDetails] = detail.header

        let inbox = ChangeFolder(id: "acc:delta-route", path: "delta-route", role: .inbox, isSynced: true)
        let changes = try #require(try await exchange.fetchChanges(
            since: ChangeCursor(account: nil),
            request: ChangeRequest(folders: [inbox], scope: .inboxOnly, recheck: [:],
                                   context: ChangeContext(onProgress: { _ in }))))
        let deltaRecords = changes.folders.first?.records ?? []
        #expect(deltaRecords.count == 1)
        parsed[.readChanges] = try #require(deltaRecords.first?.header)

        return parsed
    }

    private func normalizedURL(_ raw: String) throws -> String {
        try #require(URL(string: raw)).absoluteString
    }

    private func expectExactURLs(in http: FakeHTTP.Scenario) throws {
        let h = Self.headerFields
        let expected = try [
            normalizedURL(
                "\(Self.graphBase)/mailFolders/fetch-route/messages?$select=\(h)&\(Self.lastVerb)"
                    + "&$top=10&$orderby=receivedDateTime desc"),
            normalizedURL(
                "\(Self.graphBase)/mailFolders/fetch-route/messages?$select=\(h)&\(Self.lastVerb)"
                    + "&$top=5&$orderby=receivedDateTime desc&$skip=3"),
            normalizedURL("\(Self.graphBase)/messages/full-route?$select=\(Self.fullFields)"),
            normalizedURL(
                "\(Self.graphBase)/messages/full-route/attachments?\(GraphAPI.attachmentMetadataQuery)"),
            normalizedURL("\(Self.graphBase)/messages/backfill-route?$select=\(Self.backfillFields)&\(Self.lastVerb)"),
            normalizedURL(
                "\(Self.graphBase)/mailFolders/search-route/messages?$select=\(h)"
                    + "&$search=%22route%22&$top=20"),
            normalizedURL("\(Self.graphBase)/messages/headers-route?$select=\(h)&\(Self.lastVerb)"),
            normalizedURL(
                "\(Self.graphBase)/mailFolders/older-route/messages?$select=\(h)&\(Self.lastVerb)"
                    + "&$filter=receivedDateTime lt 2020-09-13T12:26:40Z"
                    + "&$top=10&$orderby=receivedDateTime desc"),
            normalizedURL(GraphAPI.batchURL),
            normalizedURL("\(Self.graphBase)/mailFolders/delta-route/messages/delta?$select=\(h)")
        ]
        #expect(http.recordedCalls().map { $0.url } == expected)
        // The batch carries exactly the details GET, with its selection.
        let batchBody = try #require(http.recordedCalls().first { $0.url == GraphAPI.batchURL }?.body)
        let batch = try #require(try JSONSerialization.jsonObject(with: batchBody) as? [String: Any])
        let items = try #require(batch["requests"] as? [[String: Any]])
        #expect(items.count == 1)
        guard items.count == 1 else { return }
        #expect(items[0]["method"] as? String == "GET")
        // A batch item's URL is encoded where it is built, so its spaces go as `%20`.
        let batchLastVerb = Self.lastVerb.replacingOccurrences(of: " ", with: "%20")
        #expect(items[0]["url"] as? String == "/me/messages/details-route?$select=\(Self.metadataFields)&\(batchLastVerb)")
    }

    /// The user's search text must reach Graph as exactly what they typed.
    ///
    /// Graph's `$search` value is one double-quoted clause: a `"` or `\` inside
    /// it is escaped with a backslash (OData's search syntax; Microsoft Learn
    /// documents it for directory objects), and every reserved character is
    /// URL-encoded (Microsoft Learn, "Use the $search query parameter"). An
    /// unencoded `&` splits the parameter, a `#` turns the rest of the URL into a
    /// fragment, a `+` reads as a space, and a bare `"` ends the clause early.
    /// The invariant: the request carries ONE `$search` whose decoded value is
    /// the typed text in that quoted form, and the parameters after it survive.
    @Test("Search text with URL and KQL metacharacters reaches Graph intact",
          arguments: [
              "AT&T C# a+b 100% done",
              "say \"hello\" to back\\slash",
              "x=1;y=2 ?query #tag /path",
              // An address, and every reserved character RFC 3986 names.
              "sender@example.com :/?#[]@!$&'()*+,;=",
              "\u{201C}budget plan\u{201D}",
              "plain",
          ])
    func searchTextReachesGraphIntact(typed: String) async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }
        http.register(
            path: "/mailFolders/search-route/messages?",
            response: .json(raw: pageJSON(id: "search-route", category: "category-search"))
        )

        _ = try await provider(http).search(
            query: typed, folder: "search-route", after: nil, before: nil)

        let calls = http.recordedCalls()
        #expect(calls.count == 1)
        let url = try #require(calls.first?.url)
        let components = try #require(URLComponents(string: url))
        #expect(components.fragment == nil)
        let items = components.queryItems ?? []
        let searchValues = items.filter { $0.name == "$search" }.map(\.value)
        let escaped = typed
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        #expect(searchValues == ["\"\(escaped)\""])
        // `queryItems` decodes before comparing and never reads `+` as a space, so it cannot see a
        // reserved character left raw. On the wire the value must be only unreserved characters and
        // `%HH` triples (Graph: every reserved character in a query value is percent-encoded), and
        // a form-style decoder, which reads `+` as a space, must still get the typed text.
        let raw = try #require(components.percentEncodedQueryItems?.first { $0.name == "$search" }?.value)
        let onTheWire = try NSRegularExpression(pattern: #"^(?:[A-Za-z0-9._~-]|%[0-9A-Fa-f]{2})*$"#)
        #expect(onTheWire.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil,
                "only unreserved characters and %HH on the wire: \(raw)")
        #expect(raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding == "\"\(escaped)\"",
                "a form-style decoder reads the typed text")
        #expect(items.filter { $0.name == "$top" }.map(\.value) == ["20"])
        #expect(items.map(\.name) == ["$select", "$search", "$top"])
    }

    @Test("Every parser route uses its exact request selection and parses its response")
    func everyRouteUsesItsAssignedSelection() async throws {
        let http = FakeHTTP.Scenario()
        defer { http.close() }

        registerRouteResponses(http)
        let parsed = try await exerciseEveryRoute(provider(http))
        let expectedCategories: [ExchangeGraphMessageRequest: String] = [
            .fetchMessages: "category-fetch",
            .fetchMessage: "category-full",
            .fetchSingleBackfill: "category-backfill",
            .search: "category-search",
            .fetchMessageHeaders: "category-headers",
            .fetchOlderMessages: "category-older",
            .fetchMessageDetails: "category-details",
            .readChanges: "category-delta"
        ]

        #expect(parsed.count == ExchangeGraphMessageRequest.allCases.count)
        for route in ExchangeGraphMessageRequest.allCases {
            let header = try #require(parsed[route])
            let category = try #require(expectedCategories[route])
            #expect(header.userLabelIds == [category])
            #expect(header.userLabelIdsAreAuthoritative)
        }
        try expectExactURLs(in: http)
    }
}
