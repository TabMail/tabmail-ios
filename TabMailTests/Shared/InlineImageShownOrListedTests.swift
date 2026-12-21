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
    /// reference (`chart`), an inline photo with no Content-ID (`photo`), and a
    /// file (`report.pdf`).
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
        ]
        let images = [
            Image(name: "logo", contentId: "logo@example.com", section: "2"),
            Image(name: "chart", contentId: "chart@example.com", section: "3"),
            Image(name: "photo", contentId: nil, section: "4"),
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

    @Test("IMAP, main app: an unshown image of an attached email is listed inside that email")
    func imapAttachedEmailImageStaysInItsEmail() async throws {
        var info = MessageInfo(sequenceNumber: SequenceNumber(1), subject: "Fwd")
        info.parts = [
            MessagePart(sectionString: "1", contentType: "text/html", data: Data("<p>See below</p>".utf8)),
            MessagePart(sectionString: "2", contentType: "message/rfc822", filename: "fwd.eml"),
            MessagePart(sectionString: "2.1", contentType: "text/html", data: Data("<p>Forwarded</p>".utf8)),
            MessagePart(sectionString: "2.2", contentType: "image/png", disposition: "inline",
                        contentId: "<fwd@example.com>", data: Self.png),
        ]
        let message = Message(header: info, parts: info.parts)
        let (files, inlineImages) = IMAPProvider.filesAndInlineImages(info: info, message: message)
        let (_, stored) = try await Self.mainAppRender(FullMessageInfo(
            header: Self.header("imap-fwd"), htmlBody: "<p>See below</p><p>Forwarded</p>", textBody: nil,
            attachments: files, inlineImages: inlineImages))
        let image = try #require(stored.first { $0.section == "2.2" })
        #expect(image.parentEmlSection == "2", "listed with the attached email it came in")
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
        let http = FakeHTTP.Scenario()
        http.register(path: "/messages/\(gmailMessageId)", response: .json(raw: gmailJSON()))
        for id in ["att-logo", "att-chart", "att-photo", "att-sig"] {
            let data = Data(id.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            http.register(path: "/messages/\(gmailMessageId)/attachments/\(id)",
                          response: .json(raw: "{\"size\": \(id.utf8.count), \"data\": \"\(data)\"}"))
        }
        return http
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
    }
}
