/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Client-side `web_read` tool matching TB addon's `web_read.js`.
/// Fetches a URL, extracts text content from HTML, and returns it for LLM consumption.
/// It reads one page the user asked for, as a browser does, so robots.txt (written for crawlers,
/// RFC 9309) is not consulted; the User-Agent names TabMail so a site can tell it apart.
/// Registered in `ToolRegistry` at app startup.
struct WebReadTool: AgentTool, Sendable {
    let name = "web_read"

    private enum Config {
        static let timeoutSeconds: TimeInterval = 30
        static let userAgent = "TabMail/1.0 (iOS; +https://tabmail.app)"
    }

    /// The session the page is read with; tests pass one whose `URLProtocol` stub serves the page.
    private let session: URLSession

    init(session: URLSession = sharedEphemeralSession) {
        self.session = session
    }

    func execute(arguments: [String: JSONValue]) async throws -> String {
        try await execute(arguments: arguments, invocation: .noninteractive)
    }

    /// The page is streamed and read up to the raw cap (`toolSources.webReadMaximumBytes`), the transfer cancelled
    /// there, a character the cap split dropped, and the read prefix converted. Its text goes to the round's recorder
    /// (`ToolInvocation.privacyRound`) as a cut at `webReadMaximumUnits` UTF-16 units; when the read stopped at the cap
    /// the cut's end is unheld, so the filter keeps it back from the unread rest. With no recorder the call throws.
    func execute(arguments: [String: JSONValue], invocation: ToolInvocation) async throws -> String {
        guard let round = invocation.privacyRound else { throw PrivacyFilterError.noRecorder }
        let sources = round.engine.config.toolSources
        guard case .string(let urlString) = arguments["url"],
              !urlString.trimmingCharacters(in: .whitespaces).isEmpty else {
            return #"{"error": "invalid or missing url"}"#
        }

        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return #"{"error": "Only http:// and https:// URLs are supported"}"#
        }

        BackgroundSyncLogger.logDebug("[WebReadTool] Starting fetch for \(LoggableURL.origin(urlString))")

        // Stream the content up to the raw cap; the transfer is cancelled whenever the read ends.
        var data = Data()
        var stoppedAtCap = false
        let response: URLResponse
        do {
            var request = URLRequest(url: url, timeoutInterval: Config.timeoutSeconds)
            request.setValue(Config.userAgent, forHTTPHeaderField: "User-Agent")
            let (bytes, streamed) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            response = streamed
            if (streamed as? HTTPURLResponse)?.statusCode == 200 {
                for try await byte in bytes {
                    guard data.count < sources.webReadMaximumBytes else {
                        stoppedAtCap = true
                        break
                    }
                    data.append(byte)
                }
            }
        } catch {
            // Domain and code only: a URLError's description names the URL it failed on.
            let failure = error as NSError
            BackgroundSyncLogger.logDebug("[WebReadTool] Fetch failed: \(failure.domain) code=\(failure.code)")
            return ToolJSON.string(from: ["error": "Failed to fetch URL: \(error.localizedDescription)"])
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            return #"{"error": "Invalid response"}"#
        }

        guard httpResponse.statusCode == 200 else {
            BackgroundSyncLogger.logDebug("[WebReadTool] HTTP error \(httpResponse.statusCode)")
            return ToolJSON.string(from: ["error": "HTTP error: \(httpResponse.statusCode)"])
        }

        // Decode content as string
        let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "text/plain"
        if stoppedAtCap { BackgroundSyncLogger.logDebug("[WebReadTool] Read stopped at the raw cap (\(data.count) bytes)") }
        guard let content = Self.decoded(data, contentType: contentType, stoppedAtCap: stoppedAtCap) else {
            return #"{"error": "Could not decode response content"}"#
        }

        // Extract text if HTML
        var text = content
        if contentType.contains("text/html") || contentType.contains("application/xhtml") {
            BackgroundSyncLogger.logDebug("[WebReadTool] Extracting text from HTML")
            text = Self.extractTextFromHTML(content)
        }

        BackgroundSyncLogger.logDebug("[WebReadTool] Successfully fetched content (\(text.count) chars)")

        // Format response matching TB's web_read output
        var lines: [String] = []
        lines.append("URL: \(urlString)")
        lines.append("Content-Type: \(contentType)")
        if stoppedAtCap || text.utf16.count > sources.webReadMaximumUnits {
            lines.append(sources.notes.webPageCut)
        }
        lines.append("")
        lines.append("Content:")
        lines.append(round.recorder.cut(text, limit: sources.webReadMaximumUnits, keepingEnd: false, unheldEnd: stoppedAtCap))

        return lines.joined(separator: "\n")
    }

    // MARK: - HTML Text Extraction

    /// Strip HTML tags and extract readable text. Matches TB's `extractTextFromHTML`.
    static func extractTextFromHTML(_ html: String) -> String {
        var text = html

        // Remove script/style/nav/footer/header/aside/iframe/noscript blocks
        let tagsToRemove = ["script", "style", "nav", "footer", "header", "aside", "iframe", "noscript"]
        for tag in tagsToRemove {
            // Pattern: <tag ...>...</tag> (non-greedy, case-insensitive)
            if let regex = try? NSRegularExpression(
                pattern: "<\(tag)\\b[^>]*>.*?</\(tag)>",
                options: [.caseInsensitive, .dotMatchesLineSeparators]
            ) {
                text = regex.stringByReplacingMatches(
                    in: text, range: NSRange(text.startIndex..., in: text), withTemplate: ""
                )
            }
        }

        // Replace <br>, <br/>, <p>, <div>, <li>, <tr> with newlines
        if let brRegex = try? NSRegularExpression(pattern: "<br\\s*/?>|</p>|</div>|</li>|</tr>", options: .caseInsensitive) {
            text = brRegex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n"
            )
        }

        // Strip remaining HTML tags
        if let tagRegex = try? NSRegularExpression(pattern: "<[^>]+>", options: []) {
            text = tagRegex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " "
            )
        }

        // Decode common HTML entities
        text = text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")

        // Decode numeric HTML entities (&#NNN; and &#xHHH;)
        if let numericRegex = try? NSRegularExpression(pattern: "&#(\\d+);") {
            let nsText = text as NSString
            let matches = numericRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
            for match in matches.reversed() {
                let codeStr = nsText.substring(with: match.range(at: 1))
                if let code = UInt32(codeStr), let scalar = Unicode.Scalar(code) {
                    text = (text as NSString).replacingCharacters(in: match.range, with: String(scalar))
                }
            }
        }
        if let hexRegex = try? NSRegularExpression(pattern: "&#x([0-9a-fA-F]+);") {
            let nsText = text as NSString
            let matches = hexRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
            for match in matches.reversed() {
                let codeStr = nsText.substring(with: match.range(at: 1))
                if let code = UInt32(codeStr, radix: 16), let scalar = Unicode.Scalar(code) {
                    text = (text as NSString).replacingCharacters(in: match.range, with: String(scalar))
                }
            }
        }

        // Collapse multiple newlines and spaces
        if let multiNewline = try? NSRegularExpression(pattern: "\\n\\s*\\n\\s*\\n") {
            text = multiNewline.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n\n"
            )
        }
        if let multiSpace = try? NSRegularExpression(pattern: "[ \\t]+") {
            text = multiSpace.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " "
            )
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Encoding

    /// The read bytes as text: in the encoding the Content-Type names (else UTF-8), past a byte-order mark, and
    /// when the read stopped at the cap without the character the cap cut short.
    static func decoded(_ data: Data, contentType: String, stoppedAtCap: Bool) -> String? {
        let (encoding, bomLength) = encoding(from: contentType, data: data)
        var body = data.dropFirst(bomLength)
        if stoppedAtCap { body = droppingIncompleteTail(body, encoding: encoding ?? .utf8) }
        return String(data: body, encoding: encoding ?? .utf8) ?? String(data: body, encoding: .utf8)
    }

    /// The text encoding the Content-Type header names, and how many leading bytes are a byte-order mark to skip.
    /// UTF-16 is decoded in an explicit byte order: `utf-16le`/`utf-16be` as labelled, a bare `utf-16` by its
    /// byte-order mark, else little-endian (as the WHATWG Encoding Standard maps the label).
    static func encoding(from contentType: String, data: Data) -> (String.Encoding?, bomLength: Int) {
        let lower = contentType.lowercased()
        if lower.contains("charset=utf-8") { return (.utf8, 0) }
        if lower.contains("charset=iso-8859-1") || lower.contains("charset=latin1") { return (.isoLatin1, 0) }
        if lower.contains("charset=ascii") { return (.ascii, 0) }
        if lower.contains("charset=utf-16le") { return (.utf16LittleEndian, 0) }
        if lower.contains("charset=utf-16be") { return (.utf16BigEndian, 0) }
        if lower.contains("charset=utf-16") {
            let start = data.startIndex
            if data.count >= 2, data[start] == 0xFE, data[start + 1] == 0xFF { return (.utf16BigEndian, 2) }
            if data.count >= 2, data[start] == 0xFF, data[start + 1] == 0xFE { return (.utf16LittleEndian, 2) }
            return (.utf16LittleEndian, 0)
        }
        return (nil, 0)
    }

    /// `data` without a character the raw cap cut short at its end: a UTF-8 lead byte without all its continuation
    /// bytes, or in UTF-16 an odd final byte or a lone high surrogate, judged in `encoding`'s byte order. Single-byte
    /// encodings have none.
    static func droppingIncompleteTail(_ data: Data, encoding: String.Encoding) -> Data {
        switch encoding {
        case .utf16LittleEndian, .utf16BigEndian:
            var end = data.endIndex
            if data.count % 2 == 1 { end -= 1 }
            if end - data.startIndex >= 2 {
                let (first, second) = (data[end - 2], data[end - 1])
                let unit = encoding == .utf16LittleEndian ? UInt16(second) << 8 | UInt16(first) : UInt16(first) << 8 | UInt16(second)
                if (0xD800...0xDBFF).contains(unit) { end -= 2 }
            }
            return data[data.startIndex..<end]
        case .utf8:
            // The last lead byte within a character's length of the end, and the length it announces.
            var lead = data.endIndex
            while lead > data.startIndex, data.endIndex - lead < 4 {
                lead -= 1
                let byte = data[lead]
                guard byte & 0xC0 == 0x80 else {
                    let length = byte < 0x80 ? 1 : byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : 2
                    return data.endIndex - lead < length ? data[data.startIndex..<lead] : data
                }
            }
            return data
        default:
            return data
        }
    }
}
