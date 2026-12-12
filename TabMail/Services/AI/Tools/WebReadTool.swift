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
        static let maxContentLength = 500_000 // 500KB max
        static let userAgent = "TabMail/1.0 (iOS; +https://tabmail.app)"
    }

    func execute(arguments: [String: JSONValue]) async throws -> String {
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

        // Fetch the content
        let (data, response): (Data, URLResponse)
        do {
            var request = URLRequest(url: url, timeoutInterval: Config.timeoutSeconds)
            request.setValue(Config.userAgent, forHTTPHeaderField: "User-Agent")
            (data, response) = try await sharedEphemeralSession.data(for: request)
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
        let encoding = Self.encoding(from: contentType) ?? .utf8
        guard var content = String(data: data, encoding: encoding) ?? String(data: data, encoding: .utf8) else {
            return #"{"error": "Could not decode response content"}"#
        }

        // Truncate if too large
        if content.count > Config.maxContentLength {
            BackgroundSyncLogger.logDebug("[WebReadTool] Content too large (\(content.count) chars), truncating")
            content = String(content.prefix(Config.maxContentLength))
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
        lines.append("Content-Length: \(text.count) characters")
        lines.append("")
        lines.append("Content:")
        lines.append(text)

        return lines.joined(separator: "\n")
    }

    // MARK: - HTML Text Extraction

    /// Drops every `<tag ...>...</tag>` block the way the pattern `<tag\b[^>]*>.*?</tag>` (case-insensitive, ASCII
    /// spelling) does, in one forward pass. An opener with no `>` after it, or no closing tag after that `>`, ends the
    /// pass: no later opener can have one either. The pattern scanned to the end of the page again from each such
    /// opener, so a page of unclosed openers took time that grew with the square of its size.
    static func removeBlocks(_ tag: String, from units: [UInt16]) -> [UInt16] {
        let opener = Array("<\(tag)".utf16), closer = Array("</\(tag)>".utf16)
        var result: [UInt16] = []
        result.reserveCapacity(units.count)
        var copied = 0, from = 0
        while let open = firstIndex(of: opener, in: units, from: from) {
            let nameEnd = open + opener.count
            // `\b`: the name ends here (`<navbar>` is not a `<nav>` block).
            if nameEnd < units.count, isWordCharacter(units, at: nameEnd) {
                from = open + 1
                continue
            }
            guard let close = units[nameEnd...].firstIndex(of: UInt16(UInt8(ascii: ">"))),
                  let end = firstIndex(of: closer, in: units, from: close + 1) else { break }
            result += units[copied..<open]
            copied = end + closer.count
            from = copied
        }
        result += units[copied...]
        return result
    }

    /// The first index at or after `start` where `needle` (lower-case ASCII) occurs in `units`, ASCII letters compared
    /// without case.
    private static func firstIndex(of needle: [UInt16], in units: [UInt16], from start: Int) -> Int? {
        var index = start
        while index + needle.count <= units.count {
            var matched = 0
            while matched < needle.count {
                let unit = units[index + matched]
                let lower = (0x41...0x5A).contains(unit) ? unit | 0x20 : unit
                if lower != needle[matched] { break }
                matched += 1
            }
            if matched == needle.count { return index }
            index += 1
        }
        return nil
    }

    /// Whether the pattern's `\b` finds no word boundary before the scalar at `index`, as ICU decides it: never before
    /// a combining or format character, and otherwise not before a word character (`\w`: alphabetic, a mark, a decimal
    /// digit or connector punctuation).
    private static func isWordCharacter(_ units: [UInt16], at index: Int) -> Bool {
        var iterator = units[index...].makeIterator()
        var decoder = UTF16()
        guard case .scalarValue(let scalar) = decoder.decode(&iterator) else { return false }
        let properties = scalar.properties
        if properties.isGraphemeExtend || properties.generalCategory == .format { return true }
        switch properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .connectorPunctuation:
            return true
        default:
            return properties.isAlphabetic
        }
    }

    /// `text` with each match of `regex` replaced by `replacement` of its first group, or kept where that is nil,
    /// built in one forward pass (rebuilding the whole string per match took time that grew with the square of the
    /// page size).
    private static func replacingMatches(of regex: NSRegularExpression, in text: String, _ replacement: (String) -> String?) -> String {
        let source = text as NSString
        var result = ""
        var copied = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            guard let replaced = replacement(source.substring(with: match.range(at: 1))) else { continue }
            result += source.substring(with: NSRange(location: copied, length: match.range.location - copied))
            result += replaced
            copied = NSMaxRange(match.range)
        }
        result += source.substring(from: copied)
        return result
    }

    /// Strip HTML tags and extract readable text. Matches TB's `extractTextFromHTML`.
    static func extractTextFromHTML(_ html: String) -> String {
        // Remove script/style/nav/footer/header/aside/iframe/noscript blocks
        var units = Array(html.utf16)
        for tag in ["script", "style", "nav", "footer", "header", "aside", "iframe", "noscript"] {
            units = removeBlocks(tag, from: units)
        }
        // Each cut is at an ASCII `<` or after an ASCII `>`, so no surrogate pair is split.
        var text = String(decoding: units, as: UTF16.self)

        // Replace <br>, <br/>, <p>, <div>, <li>, <tr> with newlines
        if let brRegex = try? NSRegularExpression(pattern: "<br\\s*/?>|</p>|</div>|</li>|</tr>", options: .caseInsensitive) {
            text = brRegex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n"
            )
        }

        // Strip remaining HTML tags. Only up to the last `>`: a `<` after it has no `>` to end a tag, and the pattern
        // would scan to the end of the page again from each one.
        let lastClose = (text as NSString).range(of: ">", options: [.backwards, .literal])
        if lastClose.location != NSNotFound, let tagRegex = try? NSRegularExpression(pattern: "<[^>]+>", options: []) {
            text = tagRegex.stringByReplacingMatches(
                in: text, range: NSRange(location: 0, length: NSMaxRange(lastClose)), withTemplate: " "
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
            text = replacingMatches(of: numericRegex, in: text) { digits in
                UInt32(digits).flatMap(Unicode.Scalar.init).map { String($0) }
            }
        }
        if let hexRegex = try? NSRegularExpression(pattern: "&#x([0-9a-fA-F]+);") {
            text = replacingMatches(of: hexRegex, in: text) { digits in
                UInt32(digits, radix: 16).flatMap(Unicode.Scalar.init).map { String($0) }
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

    /// Extract text encoding from Content-Type header.
    private static func encoding(from contentType: String) -> String.Encoding? {
        let lower = contentType.lowercased()
        if lower.contains("charset=utf-8") { return .utf8 }
        if lower.contains("charset=iso-8859-1") || lower.contains("charset=latin1") { return .isoLatin1 }
        if lower.contains("charset=ascii") { return .ascii }
        if lower.contains("charset=utf-16") { return .utf16 }
        return nil
    }
}
