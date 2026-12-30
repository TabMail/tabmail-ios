/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import SwiftMail
@testable import TabMail

/// #550, #831 — opening a message never hides an inline image for good.
///
/// **The invariant, stated as a system property:** *every inline image of a
/// message is either shown in the rendered body or listed as a file, never
/// neither and never both (a file the provider already lists by name stays
/// listed once).* It holds for every provider (IMAP, Gmail, Outlook) and both
/// readers (the main app's `BodyFetchProcessor.renderBody` and the notification
/// service extension's shared render). Outlook is held to it in
/// `GraphAttachmentBytesTests`.
///
/// The oracle reads only what the user gets: an image is shown when the body it
/// came with references its content id and the rendered body no longer does;
/// it is listed when the final attachment list carries its locator.
@Suite("Every inline image is shown or listed, never neither", .serialized)
struct InlineImageShownOrListedTests {

    struct Image {
        let name: String
        let contentId: String?
        /// The locator the attachment list carries (IMAP section, Gmail attachment id).
        let section: String
    }

    struct Outcome {
        let shown: Set<String>
        let listed: Set<String>
    }

    static func outcome(_ images: [Image], html: String?, rendered: String?, listedSections: [String]) -> Outcome {
        var shown = Set<String>()
        var listed = Set<String>()
        for image in images {
            if let cid = image.contentId,
               html?.range(of: "cid:\(cid)", options: .caseInsensitive) != nil,
               rendered?.range(of: "cid:\(cid)", options: .caseInsensitive) == nil {
                shown.insert(image.name)
            }
            if listedSections.contains(image.section) { listed.insert(image.name) }
        }
        return Outcome(shown: shown, listed: listed)
    }

    /// Each image exactly once: shown XOR listed, with `expectShown` shown.
    static func expectShownOrListed(_ images: [Image], _ outcome: Outcome, expectShown: Set<String>,
                                    sourceLocation: SourceLocation = #_sourceLocation) {
        let all = Set(images.map(\.name))
        #expect(outcome.shown == expectShown, sourceLocation: sourceLocation)
        #expect(outcome.listed == all.subtracting(expectShown), "every image the body does not show is listed",
                sourceLocation: sourceLocation)
        #expect(outcome.shown.isDisjoint(with: outcome.listed), "a shown image is not listed too",
                sourceLocation: sourceLocation)
    }

    /// The main app's final list, as `MessageBody.attachmentsJSON` stores it.
    static func mainAppRender(_ full: FullMessageInfo) async throws -> (html: String?, files: [AttachmentInfo]) {
        let (body, _, _) = await BodyFetchProcessor.renderBody(
            headerId: "inline-shown-or-listed-\(UUID().uuidString)", fullMessage: full)
        let files = try body.attachmentsJSON.map {
            try JSONDecoder().decode([AttachmentInfo].self, from: Data($0.utf8))
        } ?? []
        return (body.htmlContent, files)
    }

    static func header(_ id: String) -> MessageHeaderInfo {
        MessageHeaderInfo(
            messageId: id, rfc822MessageId: "<\(id)@example.com>", inReplyTo: nil, references: [],
            threadId: nil, subject: "Inline images", from: "Alice", fromAddress: "alice@example.com",
            to: "bob@example.com", cc: "", bcc: "", replyTo: nil,
            date: Date(timeIntervalSince1970: 1_700_000_000), snippet: "", isRead: false,
            isFlagged: false, hasAttachments: false, isReplied: false, isForwarded: false, actionTag: nil)
    }

    // MARK: - The shared render step

    /// One image against one body, and whether `render` should show it.
    struct ShowCase: CustomTestStringConvertible, Sendable {
        let name: String
        let html: String
        let contentId: String
        let byteCount: Int
        let shown: Bool
        var testDescription: String { name }
    }

    static let showCases: [ShowCase] = [
        ShowCase(name: "referenced", html: "<img src=\"cid:a@x\">", contentId: "a@x", byteCount: 16, shown: true),
        ShowCase(name: "referenced upper-case", html: "<img src=\"CID:A@X\">", contentId: "a@x", byteCount: 16, shown: true),
        ShowCase(name: "at the size limit", html: "<img src=\"cid:a@x\">", contentId: "a@x",
                 byteCount: BodyRenderer.maxInlineImageBytes, shown: true),
        ShowCase(name: "past the size limit", html: "<img src=\"cid:a@x\">", contentId: "a@x",
                 byteCount: BodyRenderer.maxInlineImageBytes + 1, shown: false),
        ShowCase(name: "another image referenced", html: "<img src=\"cid:b@x\">", contentId: "a@x", byteCount: 16, shown: false),
        ShowCase(name: "no reference", html: "<p>Hi</p>", contentId: "a@x", byteCount: 16, shown: false),
        ShowCase(name: "empty content id", html: "<img src=\"cid:a@x\">", contentId: "", byteCount: 16, shown: false),
    ]

    @Test("render shows an image exactly when showsInlineImage says so, and lists it otherwise", arguments: showCases)
    func renderShowsOrLists(_ c: ShowCase) async {
        let data = Data(repeating: 0x42, count: c.byteCount)
        let file = AttachmentRef(filename: "a.png", contentType: "image/png", section: "2", size: c.byteCount, encoding: nil)
        let rendered = await BodyRenderer.render(ingredients: RawBodyIngredients(
            rawHTML: c.html, rawText: nil, attachments: [],
            inlineImages: [InlineImageRef(contentId: c.contentId, contentType: "image/png", data: data, file: file)],
            icsData: nil))
        let inBody = rendered.htmlContent?.contains("data:image/png;base64,\(data.base64EncodedString())") == true
        #expect(inBody == c.shown)
        #expect(BodyRenderer.showsInlineImage(contentId: c.contentId, byteCount: c.byteCount, in: c.html) == c.shown)
        #expect(rendered.attachments.map(\.section) == (c.shown ? [] : ["2"]))
    }

    @Test("render lists an inline image of a body with no HTML")
    func plainTextBodyListsItsImage() async {
        let file = AttachmentRef(filename: "photo.jpg", contentType: "image/jpeg", section: "2", size: 3, encoding: nil)
        let rendered = await BodyRenderer.render(ingredients: RawBodyIngredients(
            rawHTML: nil, rawText: "See the photo",
            attachments: [],
            inlineImages: [InlineImageRef(contentId: "p@x", contentType: "image/jpeg", data: Data([1, 2, 3]), file: file)],
            icsData: nil))
        #expect(rendered.attachments.map(\.filename) == ["photo.jpg"])
    }

    @Test("render lists the second of two images with one content id: the first takes the reference")
    func secondImageWithTheSameContentIdIsListed() async {
        let first = AttachmentRef(filename: "one.png", contentType: "image/png", section: "2", size: 1, encoding: nil)
        let second = AttachmentRef(filename: "two.png", contentType: "image/png", section: "3", size: 1, encoding: nil)
        let rendered = await BodyRenderer.render(ingredients: RawBodyIngredients(
            rawHTML: "<img src=\"cid:same@x\">", rawText: nil, attachments: [],
            inlineImages: [
                InlineImageRef(contentId: "same@x", contentType: "image/png", data: Data([1]), file: first),
                InlineImageRef(contentId: "same@x", contentType: "image/png", data: Data([2]), file: second),
            ],
            icsData: nil))
        #expect(rendered.htmlContent?.contains("data:image/png;base64,\(Data([1]).base64EncodedString())") == true)
        #expect(rendered.attachments.map(\.filename) == ["two.png"])
    }

    @Test("render lists a file the provider already lists once, and a part with no file not at all")
    func listingIsOncePerSection() async {
        let listed = AttachmentRef(filename: "sig.png", contentType: "image/png", section: "att-sig", size: 1, encoding: nil)
        let rendered = await BodyRenderer.render(ingredients: RawBodyIngredients(
            rawHTML: "<p>Hi</p>", rawText: nil, attachments: [listed],
            inlineImages: [
                InlineImageRef(contentId: "sig@x", contentType: "image/png", data: Data([1]), file: listed),
                InlineImageRef(contentId: "css@x", contentType: "text/css", data: Data([2]), file: nil),
            ],
            icsData: nil))
        #expect(rendered.attachments.map(\.section) == ["att-sig"])
    }

    // MARK: - IMAP (#831)

    private static let png = Data([0x89, 0x50, 0x4E, 0x47])

    /// A message whose HTML shows `logo`, with an inline image it does not
    /// reference (`chart`), an inline photo with no Content-ID (`photo`), an
    /// image attached as a file (`scan.png`, listed once) and a file (`report.pdf`).
    private static func imapMessage() -> (MessageInfo, Message, [Image], html: String) {
        let html = "<p>Hi</p><img src=\"cid:logo@example.com\">"
        var info = MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Inline images")
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/html; charset=utf-8", data: Data(html.utf8)),
            MessagePart(sectionString: "2", contentType: "image/png", disposition: "inline",
                        contentId: "<logo@example.com>", data: png),
            MessagePart(sectionString: "3", contentType: "image/png", disposition: "inline",
                        contentId: "<chart@example.com>", data: png),
            MessagePart(sectionString: "4", contentType: "image/jpeg", disposition: "inline",
                        filename: "photo.jpg", data: png),
            MessagePart(sectionString: "5", contentType: "application/pdf", disposition: "attachment",
                        encoding: "base64", filename: "report.pdf", data: Data("pdf".utf8)),
            MessagePart(sectionString: "6", contentType: "image/png", disposition: "attachment",
                        encoding: "base64", filename: "scan.png", data: png),
        ]
        let images = [
            Image(name: "logo", contentId: "logo@example.com", section: "2"),
            Image(name: "chart", contentId: "chart@example.com", section: "3"),
            Image(name: "photo", contentId: nil, section: "4"),
            Image(name: "scan", contentId: nil, section: "6"),
        ]
        return (info, Message(header: info, parts: info.parts), images, html)
    }

    @Test("IMAP, notification service: an image the body does not show is listed")
    func imapNotificationService() async {
        let (info, message, images, html) = Self.imapMessage()
        let rendered = await IMAPFetchMapping.renderBody(info: info, message: message)
        let sections = rendered.attachments.map(\.section)
        Self.expectShownOrListed(images, Self.outcome(images, html: html, rendered: rendered.htmlContent, listedSections: sections),
                                 expectShown: ["logo"])
        #expect(sections.contains("5"), "the file is still listed")
        #expect(sections.count == Set(sections).count, "nothing is listed twice")
    }

    /// `[cid:…]` stands in the plain text many mail programs make from a page with pictures.
    @Test("IMAP: an image the plain text only mentions is listed, beside an invitation too, and the words stay as written",
          arguments: [false, true], [true, false])
    func imapPlainTextMentionsItsImage(withInvitation: Bool, imageIsThere: Bool) async throws {
        let words = "See [cid:photo@example.com] and <img src=\"cid:photo@example.com\">"
        let ics = ["BEGIN:VCALENDAR", "METHOD:REQUEST", "BEGIN:VEVENT", "UID:walk@example.com", "SUMMARY:Walk",
                   "DTSTART:20990101T100000Z", "DTEND:20990101T110000Z", "END:VEVENT", "END:VCALENDAR"].joined(separator: "\r\n")
        var info = MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Inline images")
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/plain; charset=utf-8", data: Data(words.utf8)),
        ]
        if imageIsThere {
            info.parts.append(MessagePart(sectionString: "2", contentType: "image/jpeg", disposition: "inline",
                                          filename: "photo.jpg", contentId: "<photo@example.com>", data: Self.png))
        }
        if withInvitation {
            info.parts.append(MessagePart(sectionString: "3", contentType: "text/calendar; method=REQUEST",
                                          filename: "invite.ics", data: Data(ics.utf8)))
        }
        let rendered = await IMAPFetchMapping.renderBody(
            info: info, message: Message(header: info, parts: info.parts))
        #expect(rendered.attachments.map(\.filename).filter { $0 == "photo.jpg" }.count == (imageIsThere ? 1 : 0))
        let html = try #require(rendered.htmlContent)
        #expect(html.contains("Walk") == withInvitation)
        #expect(html.contains("See [cid:photo@example.com]"))
        #expect(!html.contains("data:image") && !html.contains("tabmail-asset"))
        #expect(rendered.textContent?.contains(words) == true)
        #expect(!rendered.hasUnresolvedCIDs)
    }

    /// The notes of an invitation are the plain text of its description, so they can mention a picture just the same.
    @Test("An invitation that mentions an image keeps its words and takes no picture, below a page and below plain text",
          arguments: [true, false], [true, false])
    func invitationMentionsAnImage(isPage: Bool, imageIsThere: Bool) async throws {
        let ics = ["BEGIN:VCALENDAR", "METHOD:REQUEST", "BEGIN:VEVENT", "UID:walk@example.com", "SUMMARY:Walk [cid:photo@example.com]",
                   "LOCATION:Gate CID:photo@example.com", "DESCRIPTION:Notes [cid:photo@example.com] <img src=\"cid:photo@example.com\">",
                   "DTSTART:20990101T100000Z", "DTEND:20990101T110000Z", "END:VEVENT", "END:VCALENDAR"].joined(separator: "\r\n")
        var info = MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Walk")
        info.parts = [
            isPage && imageIsThere
                ? MessagePart(sectionString: "1", contentType: "text/html", data: Data("<p>Words</p><img src=\"cid:photo@example.com\">".utf8))
                : MessagePart(sectionString: "1", contentType: isPage ? "text/html" : "text/plain; charset=utf-8", data: Data("Words".utf8)),
            MessagePart(sectionString: "2", contentType: "text/calendar; method=REQUEST", filename: "invite.ics", data: Data(ics.utf8)),
        ]
        if imageIsThere {
            info.parts.append(MessagePart(sectionString: "3", contentType: "image/jpeg", disposition: "inline",
                                          filename: "photo.jpg", contentId: "<photo@example.com>", data: Self.png))
        }
        let rendered = await IMAPFetchMapping.renderBody(info: info, message: Message(header: info, parts: info.parts))
        let html = try #require(rendered.htmlContent), shown = html.replacingOccurrences(of: "&#58;", with: ":")
        for words in ["Walk [cid:photo@example.com]", "Gate CID:photo@example.com", "Notes [cid:photo@example.com]"] {
            #expect(shown.contains(words), "\(words) in \(html)")
            #expect(rendered.textContent?.contains(words) == true, "for search: \(words)")
        }
        #expect(html.components(separatedBy: "data:image").count == (isPage && imageIsThere ? 2 : 1), "only the page shows it: \(html)")
        #expect(rendered.attachments.filter { $0.filename == "photo.jpg" }.count == (!isPage && imageIsThere ? 1 : 0))
        #expect(!rendered.hasUnresolvedCIDs)
    }

    @Test("IMAP, main app: an image the body does not show is listed")
    func imapMainApp() async throws {
        let (info, message, images, html) = Self.imapMessage()
        let (files, inlineImages) = IMAPProvider.filesAndInlineImages(info: info, message: message)
        let (rendered, stored) = try await Self.mainAppRender(FullMessageInfo(
            header: Self.header("imap"), htmlBody: html, textBody: nil, attachments: files, inlineImages: inlineImages))
        let sections = stored.map(\.section)
        Self.expectShownOrListed(images, Self.outcome(images, html: html, rendered: rendered, listedSections: sections),
                                 expectShown: ["logo"])
        #expect(sections.contains("5"))
        #expect(sections.count == Set(sections).count)
    }

    @Test("IMAP: an image past the inline-image cap is listed, in both readers")
    func imapPastTheCap() async throws {
        let html = "<img src=\"cid:a@example.com\"><img src=\"cid:b@example.com\">"
        var info = MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Cap")
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/html", data: Data(html.utf8)),
            MessagePart(sectionString: "2", contentType: "image/png", contentId: "<a@example.com>", data: Self.png),
            MessagePart(sectionString: "3", contentType: "image/png", contentId: "<b@example.com>", data: Self.png),
        ]
        let message = Message(header: info, parts: info.parts)
        let images = [Image(name: "a", contentId: "a@example.com", section: "2"),
                      Image(name: "b", contentId: "b@example.com", section: "3")]

        let nse = await IMAPFetchMapping.renderBody(info: info, message: message, maxInlineImages: 1)
        Self.expectShownOrListed(images, Self.outcome(images, html: html, rendered: nse.htmlContent,
                                                      listedSections: nse.attachments.map(\.section)), expectShown: ["a"])

        let (files, inlineImages) = IMAPProvider.filesAndInlineImages(info: info, message: message, maxInlineImages: 1)
        let (rendered, stored) = try await Self.mainAppRender(FullMessageInfo(
            header: Self.header("imap-cap"), htmlBody: html, textBody: nil, attachments: files, inlineImages: inlineImages))
        Self.expectShownOrListed(images, Self.outcome(images, html: html, rendered: rendered,
                                                      listedSections: stored.map(\.section)), expectShown: ["a"])
    }

    @Test("IMAP: an image with no bytes or an empty Content-ID is listed, in both readers")
    func imapUndownloadableImagesAreListed() async throws {
        // `a`'s bytes never came (a part the batch fetch dropped); `b`'s
        // Content-ID is empty. The body can show neither.
        let html = "<img src=\"cid:a@example.com\"><img src=\"cid:b@example.com\">"
        var info = MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Undownloadable")
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/html", data: Data(html.utf8)),
            MessagePart(sectionString: "2", contentType: "image/png", disposition: "inline",
                        contentId: "<a@example.com>"),
            MessagePart(sectionString: "3", contentType: "image/png", disposition: "inline",
                        contentId: "<>", data: Self.png),
        ]
        let message = Message(header: info, parts: info.parts)
        let images = [Image(name: "a", contentId: "a@example.com", section: "2"),
                      Image(name: "b", contentId: nil, section: "3")]

        let nse = await IMAPFetchMapping.renderBody(info: info, message: message)
        Self.expectShownOrListed(images, Self.outcome(images, html: html, rendered: nse.htmlContent,
                                                      listedSections: nse.attachments.map(\.section)), expectShown: [])

        let (files, inlineImages) = IMAPProvider.filesAndInlineImages(info: info, message: message)
        let (rendered, stored) = try await Self.mainAppRender(FullMessageInfo(
            header: Self.header("imap-undownloadable"), htmlBody: html, textBody: nil,
            attachments: files, inlineImages: inlineImages))
        Self.expectShownOrListed(images, Self.outcome(images, html: html, rendered: rendered,
                                                      listedSections: stored.map(\.section)), expectShown: [])
    }

    @Test("IMAP: an unshown image of an attached email is listed inside that email, in both readers")
    func imapAttachedEmailImageStaysInItsEmail() async throws {
        var info = MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Fwd")
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/html", data: Data("<p>See below</p>".utf8)),
            MessagePart(sectionString: "2", contentType: "message/rfc822", filename: "fwd.eml"),
            MessagePart(sectionString: "2.1", contentType: "text/html", data: Data("<p>Forwarded</p>".utf8)),
            MessagePart(sectionString: "2.2", contentType: "image/png", disposition: "inline",
                        contentId: "<fwd@example.com>", data: Self.png),
            MessagePart(sectionString: "2.3", contentType: "image/jpeg", disposition: "inline",
                        filename: "photo.jpg", data: Self.png),
        ]
        let message = Message(header: info, parts: info.parts)
        let (files, inlineImages) = IMAPProvider.filesAndInlineImages(info: info, message: message)
        let (_, stored) = try await Self.mainAppRender(FullMessageInfo(
            header: Self.header("imap-fwd"), htmlBody: "<p>See below</p><p>Forwarded</p>", textBody: nil,
            attachments: files, inlineImages: inlineImages))
        let nse = await IMAPFetchMapping.renderBody(info: info, message: message)
        for section in ["2.2", "2.3"] {
            #expect(stored.filter { $0.section == section }.map(\.parentEmlSection) == ["2"], "\(section), the app")
            #expect(nse.attachments.filter { $0.section == section }.map(\.parentEmlSection) == ["2"], "\(section), the notification")
        }
    }

    /// `[cid:…]` stands in the plain text many mail programs make from a page with pictures. Read from a made-up mail server.
    @Test("IMAP, main app: an image the plain text only mentions is listed beside an attached email, and the words stay as written",
          arguments: [false, true])
    func imapPlainTextMentionsItsImageBesideAnAttachedEmail(isFile: Bool) async throws {
        let words = "See [cid:photo@example.com], CID:photo@example.com and <img src=\"cid:photo@example.com\">"
        let inner = "<p>Inner words</p>"
        let raw = "From: Sam <sam@example.com>\r\nSubject: Inner\r\nDate: Wed, 01 Oct 2025 12:00:00 +0000\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n\r\n\(inner)"
        let (file, picture) = (Data(raw.utf8).base64EncodedString(), Self.png.base64EncodedString())
        let sam = "((\"Sam\" NIL \"sam\" \"example.com\"))"
        let attached = isFile
            ? "(\"APPLICATION\" \"OCTET-STREAM\" (\"NAME\" \"inner.eml\") NIL NIL \"BASE64\" \(file.utf8.count) NIL "
                + "(\"attachment\" (\"filename\" \"inner.eml\")))"
            : "(\"MESSAGE\" \"RFC822\" (\"NAME\" \"inner.eml\") NIL NIL \"7BIT\" \(raw.utf8.count) "
                + "(\"Wed, 01 Oct 2025 12:00:00 +0000\" \"Inner\" \(sam) \(sam) \(sam) NIL NIL NIL NIL NIL) "
                + "(\"TEXT\" \"HTML\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(inner.utf8.count) 1) 6)"
        let head = "From: Ana <ana@example.com>\r\nTo: Bo <bo@example.com>\r\nSubject: Mentions\r\n"
            + "Date: Thu, 02 Oct 2025 01:50:00 +0000\r\nMessage-ID: <mentions@example.com>\r\n"
            + "Content-Type: multipart/mixed; boundary=\"b\"\r\n\r\n"
        let whole = head + "--b\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n\(words)\r\n--b\r\n"
            + "Content-Type: image/png; name=\"photo.png\"\r\nContent-ID: <photo@example.com>\r\n"
            + "Content-Disposition: inline; filename=\"photo.png\"\r\nContent-Transfer-Encoding: base64\r\n\r\n\(picture)\r\n--b\r\n"
            + (isFile ? "Content-Type: application/octet-stream; name=\"inner.eml\"\r\nContent-Transfer-Encoding: base64\r\n\r\n\(file)"
                      : "Content-Type: message/rfc822; name=\"inner.eml\"\r\n\r\n\(raw)") + "\r\n--b--\r\n"
        let server = FakeIMAPServer(messages: [FakeIMAPServer.makeMultipartMessage(
            uid: 5, subject: "Mentions", from: "Ana <ana@example.com>", to: "Bo <bo@example.com>",
            date: "Thu, 02 Oct 2025 01:50:00 +0000", internalDate: "02-Oct-2025 01:50:00 +0000",
            messageID: "<mentions@example.com>", rawHeader: head, fullMessage: Data(whole.utf8),
            bodystructure: "((\"TEXT\" \"PLAIN\" (\"CHARSET\" \"UTF-8\") NIL NIL \"7BIT\" \(words.utf8.count) 1)"
                + "(\"IMAGE\" \"PNG\" (\"NAME\" \"photo.png\") \"<photo@example.com>\" NIL \"BASE64\" \(picture.utf8.count) NIL "
                + "(\"INLINE\" (\"FILENAME\" \"photo.png\")) NIL NIL)\(attached) \"MIXED\")",
            partBodies: ["1": Data(words.utf8), "2": Data(picture.utf8), "3": Data((isFile ? file : raw).utf8), "3.1": Data(inner.utf8)])])
        try server.start()
        defer { server.stop() }
        let provider = IMAPProvider(host: "127.0.0.1", port: server.port, username: "testuser", password: "testpass",
                                    smtpHost: "127.0.0.1", smtpPort: 587, useTLS: false)
        try await provider.connect()
        let full = try await provider.fetchMessage(id: "5", folder: "INBOX")
        let (body, searched, _) = await BodyFetchProcessor.renderBody(headerId: "mentions-\(UUID().uuidString)", fullMessage: full)
        try? await provider.disconnect()
        let files = try body.attachmentsJSON.map { try JSONDecoder().decode([AttachmentInfo].self, from: Data($0.utf8)) } ?? []
        #expect(files.map(\.filename).sorted() == ["inner.eml", "photo.png"])
        let html = try #require(body.htmlContent)
        #expect(html.contains("Inner words"), "control: the attached email is stored with it")
        let shown = EmailFilter.htmlToPlainText(EmailFilter.stripEmbeddedEmlSections(html))
        #expect(shown.contains(words), "\(shown)")
        let text = try #require(searched)
        #expect(text.contains(words), "\(text)")
        #expect(EmailFilter.snippetFromPlainText(text).hasPrefix(words), "the line in the list")
    }

    // MARK: - Gmail (#831)

    private static let gmailMessageId = "g1"
    private static let gmailHtml = "<p>Hi</p><img src=\"cid:logo@example.com\">"

    /// Gmail's `format=full` message: `logo` (Content-ID, no filename, shown),
    /// `chart` (Content-ID, no filename, not referenced), `photo` (no Content-ID,
    /// no filename) and `sig.png` (named, Content-ID, not referenced: Gmail
    /// already lists a named part).
    private static func gmailJSON() -> String {
        func b64url(_ s: String) -> String {
            Data(s.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        func image(_ mime: String, filename: String, contentId: String?, attachmentId: String) -> String {
            let headers = contentId.map { "[{\"name\": \"Content-ID\", \"value\": \"<\($0)>\"}]" } ?? "[]"
            return """
            {"mimeType": "\(mime)", "filename": "\(filename)", "headers": \(headers),
             "body": {"size": 4, "attachmentId": "\(attachmentId)"}}
            """
        }
        return """
        {
          "id": "\(gmailMessageId)", "threadId": "t1", "internalDate": "1700000000000", "labelIds": ["INBOX"],
          "payload": {
            "mimeType": "multipart/related",
            "headers": [{"name": "Subject", "value": "Inline images"}, {"name": "From", "value": "alice@example.com"},
                        {"name": "Date", "value": "Wed, 2 Oct 2025 01:50:00 +0000"}],
            "parts": [
              {"mimeType": "text/html", "body": {"size": \(gmailHtml.utf8.count), "data": "\(b64url(gmailHtml))"}},
              \(image("image/png", filename: "", contentId: "logo@example.com", attachmentId: "att-logo")),
              \(image("image/png", filename: "", contentId: "chart@example.com", attachmentId: "att-chart")),
              \(image("image/jpeg", filename: "", contentId: nil, attachmentId: "att-photo")),
              \(image("image/png", filename: "sig.png", contentId: "sig@example.com", attachmentId: "att-sig"))
            ]
          }
        }
        """
    }

    private static let gmailImages = [
        Image(name: "logo", contentId: "logo@example.com", section: "att-logo"),
        Image(name: "chart", contentId: "chart@example.com", section: "att-chart"),
        Image(name: "photo", contentId: nil, section: "att-photo"),
        Image(name: "sig", contentId: "sig@example.com", section: "att-sig"),
    ]

    private static func gmailServer() -> FakeHTTP.Scenario {
        gmailServer(id: gmailMessageId, json: gmailJSON(), attachmentIds: ["att-logo", "att-chart", "att-photo", "att-sig"])
    }

    /// Serves `json` as message `id` and each attachment's bytes; an id in
    /// `failing` answers 404 (a download that fails).
    private static func gmailServer(id: String, json: String, attachmentIds: [String],
                                    failing: Set<String> = []) -> FakeHTTP.Scenario {
        let http = FakeHTTP.Scenario()
        http.register(path: "/messages/\(id)", response: .json(raw: json))
        for attachmentId in attachmentIds {
            let path = "/messages/\(id)/attachments/\(attachmentId)"
            if failing.contains(attachmentId) {
                http.register(path: path, response: .status(404))
                continue
            }
            let data = Data(attachmentId.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            http.register(path: path, response: .json(raw: "{\"size\": \(attachmentId.utf8.count), \"data\": \"\(data)\"}"))
        }
        return http
    }

    private static func b64url(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// An image part with a Content-ID, fetched by `attachmentId`; a `filename`
    /// makes it one Gmail already lists by name.
    private static func gmailImagePart(contentId: String, attachmentId: String, filename: String = "") -> String {
        """
        {"mimeType": "image/png", "filename": "\(filename)", "headers": [{"name": "Content-ID", "value": "<\(contentId)>"}],
         "body": {"size": 4, "attachmentId": "\(attachmentId)"}}
        """
    }

    /// A Gmail `format=full` message: an HTML part, or a text of another `type`, then `parts` (JSON objects).
    private static func gmailJSON(id: String, html: String, type: String = "text/html", parts: [String]) -> String {
        let htmlPart = "{\"mimeType\": \"\(type)\", \"body\": {\"size\": \(html.utf8.count), \"data\": \"\(b64url(html))\"}}"
        return """
        {
          "id": "\(id)", "threadId": "t-\(id)", "internalDate": "1700000000000", "labelIds": ["INBOX"],
          "payload": {
            "mimeType": "multipart/related",
            "headers": [{"name": "Subject", "value": "Inline images"}, {"name": "From", "value": "alice@example.com"},
                        {"name": "Date", "value": "Wed, 2 Oct 2025 01:50:00 +0000"}],
            "parts": [\(([htmlPart] + parts).joined(separator: ",\n"))]
          }
        }
        """
    }

    private static func gmailProvider(_ http: FakeHTTP.Scenario) -> GmailProvider {
        GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
    }

    private static func gmailAPI(_ http: FakeHTTP.Scenario) -> AuthedHTTP {
        AuthedHTTP(auth: AccountAuthSource(accountId: "acc1") { _ in "token" },
                   retry: .gmail, logLabel: "InlineImageShownOrListedTests", session: http.session)
    }

    /// Attachment downloads the server saw for message `id`.
    private static func attachmentGets(_ http: FakeHTTP.Scenario, id: String) -> Int {
        http.recordedCalls().filter { $0.url.contains("/messages/\(id)/attachments/") }.count
    }

    @Test("Gmail, main app: an image the body does not show is listed, a named one once")
    func gmailMainApp() async throws {
        let http = Self.gmailServer()
        defer { http.close() }
        let provider = GmailProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
        let info = try await provider.fetchMessage(id: Self.gmailMessageId, folder: "INBOX")
        let (rendered, stored) = try await Self.mainAppRender(info)
        let sections = stored.map(\.section)
        Self.expectShownOrListed(Self.gmailImages, Self.outcome(Self.gmailImages, html: Self.gmailHtml, rendered: rendered,
                                                                listedSections: sections), expectShown: ["logo"])
        #expect(sections.count == Set(sections).count, "a named image is listed once")
        #expect(stored.first { $0.section == "att-chart" }?.filename == "chart@example.com",
                "an unnamed image is listed under its Content-ID")
        #expect(stored.first { $0.section == "att-photo" }?.filename == "image")
    }

    @Test("Gmail, notification service: an image the body does not show is listed, a named one once")
    func gmailNotificationService() async throws {
        let http = Self.gmailServer()
        defer { http.close() }
        let authed = AuthedHTTP(
            auth: AccountAuthSource(accountId: "acc1") { _ in "token" },
            retry: .gmail, logLabel: "InlineImageShownOrListedTests", session: http.session)
        let (_, rendered) = try await GmailAPI.messageFull(http: authed, id: Self.gmailMessageId)
        let sections = rendered.attachments.map(\.section)
        Self.expectShownOrListed(Self.gmailImages, Self.outcome(Self.gmailImages, html: Self.gmailHtml,
                                                                rendered: rendered.htmlContent, listedSections: sections),
                                 expectShown: ["logo"])
        #expect(sections.count == Set(sections).count)
        #expect(rendered.attachments.first { $0.section == "att-chart" }?.filename == "chart@example.com",
                "an unnamed image is listed under its Content-ID")
        #expect(rendered.attachments.first { $0.section == "att-photo" }?.filename == "image")
    }

    @Test("Gmail: an image past the inline-image cap is listed, in both readers, and is never downloaded")
    func gmailPastTheCap() async throws {
        let cap = BodyRenderer.maxInlineImages
        #expect(SyncConfig.maxInlineImages == cap, "both readers share one cap")
        let images = (0...cap + 1).map { Image(name: "i\($0)", contentId: "i\($0)@example.com", section: "att-\($0)") }
        let html = images.map { "<img src=\"cid:\($0.contentId!)\">" }.joined()
        let id = "g-cap"
        // Two past the cap: the first unnamed (only the cap's listing lists it),
        // the last named (Gmail lists it already, and it must stay listed once).
        let json = Self.gmailJSON(id: id, html: html, parts: images.map {
            Self.gmailImagePart(contentId: $0.contentId!, attachmentId: $0.section,
                                filename: $0.name == "i\(cap + 1)" ? "late.png" : "")
        })
        let shown = Set(images.prefix(cap).map(\.name))

        let mainServer = Self.gmailServer(id: id, json: json, attachmentIds: images.map(\.section))
        defer { mainServer.close() }
        let (rendered, stored) = try await Self.mainAppRender(
            Self.gmailProvider(mainServer).fetchMessage(id: id, folder: "INBOX"))
        Self.expectShownOrListed(images, Self.outcome(images, html: html, rendered: rendered,
                                                      listedSections: stored.map(\.section)), expectShown: shown)
        #expect(stored.count == Set(stored.map(\.section)).count, "nothing is listed twice")
        #expect(Self.attachmentGets(mainServer, id: id) == cap, "the main app downloads no image past the cap")

        let nseServer = Self.gmailServer(id: id, json: json, attachmentIds: images.map(\.section))
        defer { nseServer.close() }
        let (_, nse) = try await GmailAPI.messageFull(http: Self.gmailAPI(nseServer), id: id)
        Self.expectShownOrListed(images, Self.outcome(images, html: html, rendered: nse.htmlContent,
                                                      listedSections: nse.attachments.map(\.section)), expectShown: shown)
        #expect(nse.attachments.count == Set(nse.attachments.map(\.section)).count, "nothing is listed twice")
        #expect(Self.attachmentGets(nseServer, id: id) == cap, "the extension downloads no image past the cap")
    }

    @Test("Gmail: an image whose download fails is listed, in both readers")
    func gmailFailedDownloadIsListed() async throws {
        let images = [Image(name: "logo", contentId: "logo@example.com", section: "att-logo"),
                      Image(name: "chart", contentId: "chart@example.com", section: "att-chart"),
                      Image(name: "map", contentId: "map@example.com", section: "att-map")]
        let html = "<img src=\"cid:logo@example.com\"><img src=\"cid:chart@example.com\"><img src=\"cid:map@example.com\">"
        let id = "g-fail"
        // Two downloads fail: `map` unnamed (only the failure's listing lists it),
        // `chart` named (Gmail lists it already, and it must stay listed once).
        let json = Self.gmailJSON(id: id, html: html, parts: images.map {
            Self.gmailImagePart(contentId: $0.contentId!, attachmentId: $0.section,
                                filename: $0.name == "chart" ? "chart.png" : "")
        })

        let mainServer = Self.gmailServer(id: id, json: json, attachmentIds: images.map(\.section), failing: ["att-chart", "att-map"])
        defer { mainServer.close() }
        let (rendered, stored) = try await Self.mainAppRender(
            Self.gmailProvider(mainServer).fetchMessage(id: id, folder: "INBOX"))
        Self.expectShownOrListed(images, Self.outcome(images, html: html, rendered: rendered,
                                                      listedSections: stored.map(\.section)), expectShown: ["logo"])
        #expect(stored.count == Set(stored.map(\.section)).count, "nothing is listed twice")

        let nseServer = Self.gmailServer(id: id, json: json, attachmentIds: images.map(\.section), failing: ["att-chart", "att-map"])
        defer { nseServer.close() }
        let (_, nse) = try await GmailAPI.messageFull(http: Self.gmailAPI(nseServer), id: id)
        Self.expectShownOrListed(images, Self.outcome(images, html: html, rendered: nse.htmlContent,
                                                      listedSections: nse.attachments.map(\.section)), expectShown: ["logo"])
        #expect(nse.attachments.count == Set(nse.attachments.map(\.section)).count, "nothing is listed twice")
    }

    @Test("Gmail, main app: a body with no cid: reference downloads no image and lists every one")
    func gmailNoReferenceDownloadsNothing() async throws {
        let images = [Image(name: "a", contentId: "a@example.com", section: "att-a"),
                      Image(name: "b", contentId: "b@example.com", section: "att-b")]
        let html = "<p>No images referenced</p>"
        let id = "g-noref"
        let http = Self.gmailServer(id: id, json: Self.gmailJSON(id: id, html: html, parts: images.map {
            Self.gmailImagePart(contentId: $0.contentId!, attachmentId: $0.section, filename: $0.name == "b" ? "b.png" : "")
        }), attachmentIds: images.map(\.section))
        defer { http.close() }
        let (rendered, stored) = try await Self.mainAppRender(
            Self.gmailProvider(http).fetchMessage(id: id, folder: "INBOX"))
        Self.expectShownOrListed(images, Self.outcome(images, html: html, rendered: rendered,
                                                      listedSections: stored.map(\.section)), expectShown: [])
        #expect(stored.count == Set(stored.map(\.section)).count, "a named image is listed once")
        #expect(Self.attachmentGets(http, id: id) == 0, "nothing to show, so nothing is downloaded")
    }

    @Test("Gmail, main app: an unshown image of an attached email is listed inside that email")
    func gmailAttachedEmailImageStaysInItsEmail() async throws {
        let id = "g-fwd"
        let inner = "<p>Forwarded</p>"
        let eml = """
        {"mimeType": "message/rfc822", "filename": "fwd.eml", "body": {"size": 100, "attachmentId": "att-eml"},
         "parts": [
           {"mimeType": "text/html", "body": {"size": \(inner.utf8.count), "data": "\(Self.b64url(inner))"}},
           \(Self.gmailImagePart(contentId: "fwd@example.com", attachmentId: "att-fwd"))
         ]}
        """
        let http = Self.gmailServer(id: id, json: Self.gmailJSON(id: id, html: "<p>See below</p>", parts: [eml]),
                                    attachmentIds: ["att-eml", "att-fwd"])
        defer { http.close() }
        let (_, stored) = try await Self.mainAppRender(
            Self.gmailProvider(http).fetchMessage(id: id, folder: "INBOX"))
        let image = try #require(stored.first { $0.section == "att-fwd" })
        #expect(image.parentEmlSection == "att-eml", "listed with the attached email it came in")
    }

    // MARK: - A plain text shown as a page

    private static let mentioning = "See [cid:photo@example.com], CID:photo@example.com, acid:photo@example.com and <img src=\"cid:photo@example.com\">"

    /// Whose plain text stands in the stored page: the email's own beside an attached one, or that of an attached email
    /// or `.eml` file, which on a mail server is so for an attached email that carries another one. The email around an
    /// attached one shows the picture. The answers are made up in their documented shape. Outlook's type for an attached
    /// email allows a plain text; it isn't known whether Outlook ever answers one that way.
    enum PlainText: String, CaseIterable, Sendable {
        case gmailOwn, gmailAttached, outlookAttached, serverAttached, serverFile

        private static let outer = "<p>Outer words</p><img src=\"cid:photo@example.com\">"

        func read() async throws -> FullMessageInfo {
            let words = InlineImageShownOrListedTests.mentioning, png = InlineImageShownOrListedTests.png
            switch self {
            case .gmailOwn, .gmailAttached:
                let isOwn = self == .gmailOwn, id = "g-mention"
                let inner = isOwn ? "<p>Inner words</p>" : words
                let eml = """
                {"mimeType": "message/rfc822", "filename": "inner.eml", "body": {"size": 100, "attachmentId": "att-eml"},
                 "parts": [{"mimeType": "text/\(isOwn ? "html" : "plain")", "body": {"size": \(inner.utf8.count), "data": "\(b64url(inner))"}}]}
                """
                let http = gmailServer(id: id, json: gmailJSON(
                    id: id, html: isOwn ? words : Self.outer, type: isOwn ? "text/plain" : "text/html",
                    parts: [gmailImagePart(contentId: "photo@example.com", attachmentId: "att-photo"), eml]),
                    attachmentIds: ["att-eml", "att-photo"])
                defer { http.close() }
                let info = try await gmailProvider(http).fetchMessage(id: id, folder: "INBOX")
                let isDownloaded = http.recordedCalls().contains { $0.url.contains("att-photo") }
                #expect(isDownloaded == !isOwn, "a picture that is only mentioned isn't downloaded")
                return info
            case .outlookAttached:
                func json(_ value: [String: Any]) throws -> String {
                    String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
                }
                let sam: [String: Any] = ["emailAddress": ["name": "Sam", "address": "sam@example.com"]]
                let photo: [String: Any] = [
                    "@odata.type": "#microsoft.graph.fileAttachment", "id": "pic", "name": "photo.png", "contentType": "image/png",
                    "size": png.count, "isInline": true, "contentId": "photo@example.com", "contentBytes": png.base64EncodedString()]
                var attached: [String: Any] = [
                    "@odata.type": "#microsoft.graph.itemAttachment", "id": "att1", "name": "Inner", "size": 900, "isInline": false,
                    "contentType": "message/rfc822"]
                let http = FakeHTTP.Scenario()
                defer { http.close() }
                http.register(path: "/messages/o1/attachments/pic", response: .json(raw: try json(photo)))
                http.register(path: "/messages/o1/attachments?", response: .json(raw: try json(["value": [photo, attached]])))
                attached["item"] = ["subject": "Inner", "from": sam, "receivedDateTime": "2020-10-01T12:00:00Z", "toRecipients": [sam],
                                    "body": ["contentType": "text", "content": words], "hasAttachments": false] as [String: Any]
                http.register(path: "/messages/o1/attachments/att1", response: .json(raw: try json(attached)))
                http.register(path: "/messages/o1?", response: .json(raw: try json([
                    "id": "o1", "subject": "Outer", "from": sam, "toRecipients": [sam], "receivedDateTime": "2020-10-02T01:50:00Z",
                    "isRead": true, "hasAttachments": true, "parentFolderId": "inbox-id",
                    "body": ["contentType": "html", "content": Self.outer]])))
                return try await ExchangeProvider(userEmail: "test@example.com", accessToken: { _ in "token" }, session: http.session)
                    .fetchMessage(id: "o1", folder: "INBOX")
            case .serverAttached, .serverFile:
                var info = MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Outer")
                func attached(_ section: String, _ name: String) -> MessagePart {
                    MessagePart(sectionString: section, contentType: "message/rfc822", filename: name,
                                embeddedMessageInfo: MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Inner"))
                }
                info.parts = [
                    MessagePart(sectionString: "1", contentType: "text/html", data: Data(Self.outer.utf8)),
                    MessagePart(sectionString: "2", contentType: "image/png", disposition: "inline", filename: "photo.png",
                                contentId: "<photo@example.com>", data: png),
                ]
                if self == .serverFile {
                    info.parts.append(MessagePart(
                        sectionString: "3", contentType: "application/octet-stream", disposition: "attachment", filename: "inner.eml",
                        data: Data("From: Sam <sam@example.com>\r\nSubject: Inner\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n\(words)".utf8)))
                } else {
                    info.parts += [
                        attached("3", "inner.eml"),
                        MessagePart(sectionString: "3.1", contentType: "text/plain; charset=utf-8", data: Data(words.utf8)),
                        attached("3.2", "deeper.eml"),
                        MessagePart(sectionString: "3.2.1", contentType: "text/html", data: Data("<p>Deeper words</p>".utf8)),
                    ]
                }
                let message = Message(header: info, parts: info.parts)
                let (files, inlineImages) = IMAPProvider.filesAndInlineImages(info: info, message: message)
                return FullMessageInfo(
                    header: header("server-mention"),
                    htmlBody: IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: message, type: "text/html"), textBody: nil,
                    attachments: files, inlineImages: inlineImages)
            }
        }
    }

    @Test("The page of an attached email or of an .eml file still names its pictures")
    func attachedPageNamesItsPicture() throws {
        let page = "<p>Inner words</p><img src=\"cid:photo@example.com\">"
        let file = Data("Subject: Inner\r\nContent-Type: text/html; charset=utf-8\r\n\r\n\(page)".utf8)
        let parsed = try #require(EmlParsing.parse(rawBytes: file))
        #expect(parsed.bodyHtml.contains("src=\"cid:photo@example.com\""))
        var info = MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Outer")
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/html", data: Data("<p>Outer words</p>".utf8)),
            MessagePart(sectionString: "2", contentType: "message/rfc822", filename: "inner.eml",
                        embeddedMessageInfo: MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Inner")),
            MessagePart(sectionString: "2.1", contentType: "text/html", data: Data(page.utf8)),
        ]
        let html = IMAPFetchMapping.renderBodyWithEmbeddedHeaders(message: Message(header: info, parts: info.parts), type: "text/html")
        #expect(html?.contains("src=\"cid:photo@example.com\"") == true)
    }

    @Test("A plain text that mentions a picture stays as written, in the email and in an attached one, and takes no picture from the list",
          arguments: PlainText.allCases)
    func plainTextMentionsAPicture(whose: PlainText) async throws {
        let (rendered, files) = try await Self.mainAppRender(whose.read())
        let html = try #require(rendered)
        let words = Self.mentioning.replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        #expect(html.replacingOccurrences(of: "&#58;", with: ":").contains(words), "\(html)")
        let isOwn = whose == .gmailOwn
        #expect(!isOwn || EmailFilter.htmlToPlainText(html).contains(Self.mentioning), "the search text and the preview hold the words too")
        #expect(html.components(separatedBy: "tabmail-asset").count == (isOwn ? 1 : 2), "only the page around it shows the picture: \(html)")
        #expect(files.filter { ["photo.png", "photo@example.com"].contains($0.filename) }.count == (isOwn ? 1 : 0), "\(files.map(\.filename))")
    }
}

/// #831 — a message whose only content is an inline image the body does not
/// show has a listed file, so the body fetch treats it as a message with an
/// attachment, not as an empty message to fetch again.
@Suite("A listed inline image counts as an attachment", .serialized, .processGlobalState)
struct InlineImageCountsAsAttachmentTests {

    @Test("renderFetched and fetch: a message whose only file is an unshown inline image has attachments", arguments: [true, false])
    func unshownInlineImageIsAnAttachment(referenced: Bool) async throws {
        let accountId = "inline-has-attachments-\(referenced)"
        let (pool, dir, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .imap, pool: pool)
        try FolderEpochTestFixture.insertFolder(
            accountId: accountId, path: "INBOX", role: .inbox, pool: pool, lastKnownUidValidity: 101)
        var header = MessageHeader(
            messageId: "7", subject: "image only", from: "Sender", fromAddress: "sender@example.com",
            to: "recipient@example.com", date: Date(timeIntervalSince1970: 1_700_000_000), snippet: "",
            folderId: "\(accountId):INBOX", accountId: accountId, folderPath: "INBOX", isInInbox: true)
        header.observedUidValidity = 101
        header.headerComplete = true
        let row = header
        try await pool.write { db in try row.insert(db) }

        // The body shows the image when it references it (no file listed: the
        // control), and lists it otherwise.
        let html = referenced ? "<img src=\"cid:only@example.com\">" : "<div></div>"
        let file = AttachmentInfo(filename: "only.png", contentType: "image/png", section: "2",
                                  size: 4, encoding: nil, parentEmlSection: nil)
        let full = FullMessageInfo(
            header: InlineImageShownOrListedTests.header("7"), htmlBody: html, textBody: nil,
            attachments: [], inlineImages: [InlineImage(contentId: "only@example.com", contentType: "image/png",
                                                        data: Data([0x89, 0x50, 0x4E, 0x47]), file: file)])
        let item = BodyFetchProcessor.Item(headerId: header.id, accountId: accountId, folderPath: "INBOX",
                                           messageId: "7", isInInbox: true)
        // Both producers of a fetch result: the batch path (`renderFetched`) and
        // the single fetch a user open takes (`fetch`).
        let provider = MockEmailProvider()
        await provider.setFetchMessageResult(full)
        let results = [await BodyFetchProcessor.renderFetched(item: item, fullMessage: full),
                       await BodyFetchProcessor.fetch(item: item, provider: provider)]
        if let folder = BodyAssetStore.folder(for: ContentKey(rawValue: header.id)) {
            try? FileManager.default.removeItem(at: folder)
        }
        for result in results {
            guard case .success(let fetched) = result else {
                Issue.record("a settled address must render")
                continue
            }
            #expect(fetched.hasAttachments == !referenced)
            #expect((fetched.renderedBody.attachmentsJSON != nil) == !referenced)
        }
    }
}
