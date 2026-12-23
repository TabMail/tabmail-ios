/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Reads the rendered answer of a mail server, for the app and the notification
/// extension.
enum IMAPResponseText {
    /// The leading response code of a refusal as SwiftMail renders it. The rules it
    /// follows are documented at `IMAPProvider.leadingResponseCode(inRenderedReason:)`.
    static func leadingCode(inRenderedReason reason: String) -> String? {
        var body = Substring(reason)
        if body.hasSuffix(")") {
            let lowered = reason.lowercased()
            if let wrapper = ["no(", "bad(", "ok("].first(
                where: { lowered.hasPrefix($0) }
            ) {
                body = body.dropFirst(wrapper.count).dropLast()
            }
        }
        guard body.hasPrefix("[") else { return nil }
        let afterBracket = body.dropFirst()
        let atom = afterBracket.prefix { $0 != "]" && $0 != " " }
        guard !atom.isEmpty else { return nil }
        guard afterBracket[atom.endIndex...].first == "]" else { return nil }
        return atom.uppercased()
    }

    /// What SwiftMail's `IMAPError` and `SMTPError` write before the server's answer
    /// to a refused login.
    private static let loginRefusals = ["Login failed: ", "Authentication failed: ", "SMTP authentication failed: "]

    /// A log line without the text a mail server sent. Both log writers
    /// (`AppLogStore.append`, `NSELog`) use it, because any line can print an error. Every
    /// log line passes here, so an ordinary one costs only two plain searches.
    static func withoutServerText(_ line: String) -> String {
        loginRefusalsByCode(unreadableAnswersByLength(line))
    }

    /// The mail library's error for an answer it cannot read prints up to 64 of the
    /// answer's bytes in hex, as `[2a20...0d0a](97 bytes)`, and the word it stopped at as
    /// `hint: "…"`. The length stays, and so do the file and line that failed.
    private static func unreadableAnswersByLength(_ line: String) -> String {
        guard line.contains(" bytes)") else { return line }
        return line
            .replacingOccurrences(of: #"\[[0-9a-f.]*\](?=\([0-9]+ bytes\))"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"hint: "(?:[^"\\]|\\.)*", "#, with: "", options: .regularExpression)
    }

    /// A refused login by its response code: the server's answer, and what the line has
    /// after it, are left out. SwiftMail signs in again inside any command, so any line
    /// that prints an error can hold a refusal.
    private static func loginRefusalsByCode(_ line: String) -> String {
        guard line.contains("failed: "),
              let refusal = loginRefusals.compactMap({ line.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound })
        else { return line }
        // The rest of the line can follow the answer, so its closing bracket is not
        // the last character; only the start is read.
        let code = leadingCode(inRenderedReason: line[refusal.upperBound...] + ")")
        return line[..<refusal.upperBound] + (code ?? "no code")
    }
}
