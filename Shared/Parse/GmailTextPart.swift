/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftMail

/// A part of an email as Gmail answers it, as far as the email's own text needs it. Both Gmail readers, the app's
/// (`GmailProvider`) and the notification's (`GmailAPI`), take the text from here, so they can't differ.
///
/// An email can have several texts: Apple Mail ends one at every file or picture put between the words and starts the
/// next after it. All of them are the email's text, in their order, as on a mail server account (`EmailText`).
struct GmailTextPart: Sendable {
    /// In lower case.
    let mimeType: String
    let filename: String?
    let contentType: String?
    let disposition: String?
    /// Gmail's answer for a text holds no readable content.
    struct Unreadable: Error {}

    /// The content in the answer itself, as base64url. Nil when there is none.
    let data: String?
    /// Where a large content is loaded from. Nil when there is nowhere.
    let attachmentId: String?
    /// In bytes, as Gmail gives it.
    let size: Int?
    let parts: [GmailTextPart]

    init(mimeType: String?, filename: String?, header: (String) -> String?, data: String?, attachmentId: String?,
         size: Int?, parts: [GmailTextPart]) {
        self.mimeType = (mimeType ?? "").lowercased()
        self.filename = filename
        contentType = header("content-type")
        disposition = header("content-disposition")
        self.data = data.flatMap { $0.isEmpty ? nil : $0 }
        self.attachmentId = attachmentId.flatMap { $0.isEmpty ? nil : $0 }
        self.size = size
        self.parts = parts
    }

    /// `json` is Gmail's `payload` or one of its `parts`.
    init(_ json: [String: Any]) {
        let headers = json["headers"] as? [[String: Any]] ?? []
        let body = json["body"] as? [String: Any]
        self.init(
            mimeType: json["mimeType"] as? String, filename: json["filename"] as? String,
            header: { name in headers.first { ($0["name"] as? String)?.lowercased() == name }?["value"] as? String },
            data: body?["data"] as? String, attachmentId: body?["attachmentId"] as? String,
            size: body?["size"] as? Int,
            parts: (json["parts"] as? [[String: Any]] ?? []).map(GmailTextPart.init))
    }

    /// `shown` leaves out a plain text whose page is shown instead, `plain` every page.
    enum Wanted { case all, shown, plain }

    /// The email's own texts, pages and plain ones, in their order. `load` gets the content of a large part by its
    /// attachment id. A part that can't be read throws: an email is never taken for whole without one of its texts.
    /// A text that isn't `wanted` is left out and not read.
    func texts(_ wanted: Wanted = .all, load: @Sendable (String) async throws -> Data) async throws -> [EmailText] {
        let own = ownTexts(hasUnnamedText: hasUnnamedText, place: [], versions: [])
        var read = [EmailText?](repeating: nil, count: own.count)
        for (index, page) in own.enumerated() where page.part.isPage && wanted != .plain {
            read[index] = EmailText(isPage: true, text: try await page.part.text(load: load), versions: page.versions)
        }
        let shown = EmailText.shownBranches(of: read.compactMap { $0 })
        for (index, plain) in own.enumerated() where !plain.part.isPage {
            if wanted == .shown, EmailText.isCovered(plain.versions, by: shown) { continue }
            read[index] = EmailText(isPage: false, text: try await plain.part.text(load: load), versions: plain.versions)
        }
        return read.compactMap { $0 }
    }

    private var isPage: Bool { mimeType == "text/html" }

    /// Whether this is a file the email carries, and so not its text (`GmailParse.isTextFile`).
    func isTextFile(hasUnnamedText: Bool) -> Bool {
        GmailParse.isTextFile(
            filename: filename, attachmentId: attachmentId, disposition: disposition, hasUnnamedText: hasUnnamedText)
    }

    /// Whether the email has text in a part without a file name, outside the emails it carries.
    var hasUnnamedText: Bool {
        if ["text/html", "text/plain"].contains(mimeType), (filename ?? "").isEmpty, hasContent { return true }
        return parts.contains { !GmailParse.isMessagePart($0.mimeType) && $0.hasUnnamedText }
    }

    /// The parts that make up the email's own text, in their order, each with the versions it belongs to (`EmailText`).
    private func ownTexts(
        hasUnnamedText: Bool, place: [Int], versions: [EmailText.Version]
    ) -> [(part: GmailTextPart, versions: [EmailText.Version])] {
        if isPage || mimeType == "text/plain", !isTextFile(hasUnnamedText: hasUnnamedText) {
            return isPage && isUploadedEmail ? [] : [(self, versions)]
        }
        return parts.enumerated().flatMap { index, part in
            GmailParse.isMessagePart(part.mimeType) ? [] : part.ownTexts(
                hasUnnamedText: hasUnnamedText, place: place + [index],
                versions: mimeType == "multipart/alternative" ? versions + [.init(alternative: place, branch: index)] : versions)
        }
    }

    /// The app shows an uploaded `.eml` as an attached email, whatever its type.
    private var isUploadedEmail: Bool { attachmentId != nil && EmlParsing.isEmlFilename(filename) }

    /// Where the rest of the text is. Nil when Gmail says it has no bytes: there is nothing to load then.
    private var idToLoad: String? { size == 0 ? nil : attachmentId }

    /// Whether there is more than white space, as far as the answer tells: a large content isn't loaded for this.
    private var hasContent: Bool {
        idToLoad != nil || data.flatMap(GmailParse.decodeBase64URL).map { !$0.allSatisfy(\.isWhitespace) } ?? false
    }

    /// The text of this one part.
    func text(load: @Sendable (String) async throws -> Data) async throws -> String {
        let bytes: Data?
        if let data {
            bytes = GmailParse.decodeBase64URLToData(data)
        } else if let idToLoad {
            bytes = try await load(idToLoad)
        } else {
            return ""
        }
        // Gmail doesn't say whether it converts a text to UTF-8. What isn't UTF-8 is read as on a mail server account:
        // in the character set the part names, or else the likeliest one.
        guard let bytes, let text = String(data: bytes, encoding: .utf8)
                ?? MessagePart(sectionString: "1", contentType: contentType ?? mimeType, data: bytes).textContent else {
            throw Unreadable()
        }
        return text
    }
}
