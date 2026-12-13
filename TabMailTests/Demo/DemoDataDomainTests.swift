/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation

/// The demo and screenshot-mode data is shown in the app, in App Store screenshots and in promo videos, and this
/// repository is public: every address and Message-ID it uses is on a domain reserved for examples (RFC 2606:
/// example.com, example.org, example.net, or the .example top-level domain), never one a real person could own.
@Suite("Demo data — addresses use reserved example domains")
struct DemoDataDomainTests {

    /// The files that hold demo and screenshot-mode data. A whole file is read unless a marker names the section
    /// where its screenshot data starts.
    private static let sources: [(path: String, from: String?)] = [
        ("TabMail/App/ScreenshotMode.swift", nil),
        ("TabMail/Views/Inbox/SearchView.swift", "// MARK: - Screenshot Mode"),
        ("TabMail/Providers/DemoProvider.swift", nil),
        ("TabMail/Providers/DemoCalendarProvider.swift", nil),
        ("TabMail/Views/Account/DemoAccountDashboardView.swift", nil),
    ]
    private static let demoServicesFolder = "TabMail/Services/Demo"

    private static var projectRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func isReserved(_ domain: String) -> Bool {
        let d = domain.lowercased()
        return ["example.com", "example.org", "example.net"].contains(d) || d.hasSuffix(".example")
    }

    /// Every `local@domain` in the demo sources, with the file it came from.
    private static func addresses() throws -> [(file: String, address: String, domain: String)] {
        var files = sources
        let folder = projectRoot.appendingPathComponent(demoServicesFolder)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }.sorted()
        files += names.map { ("\(demoServicesFolder)/\($0)", nil) }
        let pattern = try NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@((?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,})"#)
        var found: [(String, String, String)] = []
        for (path, marker) in files {
            var text = try String(contentsOf: projectRoot.appendingPathComponent(path), encoding: .utf8)
            if let marker {
                let range = try #require(text.range(of: marker), "\(path) has no \"\(marker)\" section")
                text = String(text[range.lowerBound...])
            }
            let ns = text as NSString
            for match in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                found.append((path, ns.substring(with: match.range), ns.substring(with: match.range(at: 1))))
            }
        }
        return found
    }

    @Test func everyDemoAddressIsOnAReservedExampleDomain() throws {
        let all = try Self.addresses()
        // The screenshot data alone names more than twenty addresses: a pattern that stopped matching would pass empty.
        #expect(all.filter { $0.file == "TabMail/App/ScreenshotMode.swift" }.count > 20)
        #expect(all.contains { $0.file == "TabMail/Views/Inbox/SearchView.swift" })
        let real = all.filter { !Self.isReserved($0.domain) }.map { "\($0.file): \($0.address)" }
        #expect(real.isEmpty, "addresses on real domains: \(real)")
    }

    /// The screenshot accounts stay three distinct addresses, as three accounts.
    @Test func screenshotAccountsStayDistinct() throws {
        let source = try String(contentsOf: Self.projectRoot.appendingPathComponent("TabMail/App/ScreenshotMode.swift"), encoding: .utf8)
        let rows = try NSRegularExpression(pattern: #"\("screenshot-[a-z]+", "([^"]+)""#)
        let ns = source as NSString
        var emails = rows.matches(in: source, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
        let primary = try NSRegularExpression(pattern: #"\(accountId, "([^"]+)""#)
        if let match = primary.firstMatch(in: source, range: NSRange(location: 0, length: ns.length)) {
            emails.append(ns.substring(with: match.range(at: 1)))
        }
        #expect(emails.count == 3, "found \(emails)")
        #expect(Set(emails.map { $0.lowercased() }).count == 3, "screenshot accounts share an address: \(emails)")
    }
}
