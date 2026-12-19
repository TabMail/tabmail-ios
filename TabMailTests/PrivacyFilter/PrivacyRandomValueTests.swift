/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
@testable import TabMail

/// The random-value rule (`ID`), past what the shared vectors can express: its runs read straight from the detector,
/// the context bound, scan-only text, cut and excerpt sources full of ids, and the address search's time.
@Suite("Random-looking values")
struct PrivacyRandomValueTests {
    static func detector() throws -> PrivacyRandomDetector {
        PrivacyRandomDetector(config: try PrivacyFilterConfigTests.bundledConfig())
    }

    /// The runs the rule hides in `text`, as text.
    static func hidden(_ text: String) throws -> [String] {
        let units = Array(text.utf16)
        return try detector().find(in: units, blocked: [Bool](repeating: false, count: units.count)).map {
            String(decoding: units[$0], as: UTF16.self)
        }
    }

    /// A distinct made-up id: 20 letters and digits, scrambled.
    static func id(_ index: Int) -> String {
        let digits = String(format: "%04d", index)
        return "k\(digits)q\(digits)z\(digits)w\(digits)"
    }

    @Test("A long scrambled run is hidden whole, separators and padding included")
    func longRuns() throws {
        let uuid = "550e8400-e29b-41d4-a716-446655440000"
        let found = try Self.hidden("Ticket \(uuid) is open.")
        #expect(found == [uuid])
        let padded = try Self.hidden("token a1b2c3d4e5f6g7h8== end")
        #expect(padded == ["a1b2c3d4e5f6g7h8=="])
        // Three `=`, or `==` with a letter after, are no padding: the run stops before them.
        let three = try Self.hidden("token a1b2c3d4e5f6g7h8=== end")
        #expect(three == ["a1b2c3d4e5f6g7h8"])
    }

    @Test("The limits at their edges: run length, piece length and switches")
    func limits() throws {
        // 16 letters and digits with a scrambled piece of 8 is hidden; 15 is not.
        let sixteen = try Self.hidden("ab1c2d3e-fghijklm")
        #expect(sixteen == ["ab1c2d3e-fghijklm"])
        let fifteen = try Self.hidden("ab1c2d3e-fghijkl")
        #expect(fifteen.isEmpty)
        // A scrambled piece of 7 in a run of 16 is not enough.
        let seven = try Self.hidden("a1b2c3d-efghijklm")
        #expect(seven.isEmpty)
        // One switch is not scrambled; two is.
        let one = try Self.hidden("abcdefgh12345678")
        #expect(one.isEmpty)
        let two = try Self.hidden("abcdefgh1234567x")
        #expect(two == ["abcdefgh1234567x"])
    }

    @Test("A listed prefix hides a short body; words after a prefix stay")
    func prefixes() throws {
        let short = try Self.hidden("Customer cus_NffrFeUf paid.")
        #expect(short == ["cus_NffrFeUf"])
        let seven = try Self.hidden("cus_NffrFeU")
        #expect(seven.isEmpty)
        let anywhere = try Self.hidden("api_cus_NffrFeUfNVHib")
        #expect(anywhere == ["api_cus_NffrFeUfNVHib"])
        for kept in ["sub_category", "sub_category_2024", "in_progress", "in_progress_v2", "in_Progress", "po_Received",
                     "acct_Receivable", "po_20241218", "pi_abcdefgh", "xcus_NffrFeUf", "CUS_NffrFeUf", "cus__NffrFeUf",
                     "cus-NffrFeUf"] {
            let found = try Self.hidden(kept)
            #expect(found.isEmpty, "\(kept)")
        }
    }

    @Test("An address stays whole, and its start ends the run before it")
    func addresses() throws {
        let address = try Self.hidden("Write to a1b2c3d4e5f6g7h8x9@example.com today.")
        #expect(address.isEmpty)
        let before = try Self.hidden("a1b2c3d4e5f6g7h8/jane@example.com")
        #expect(before == ["a1b2c3d4e5f6g7h8"])
        // `@` with no two-label domain is no address.
        let bare = try Self.hidden("a1b2c3d4e5f6g7h8@local")
        #expect(bare == ["a1b2c3d4e5f6g7h8"])
    }

    @Test("Only ASCII letters and digits make a run")
    func asciiOnly() throws {
        // A full-width digit and a non-ASCII letter end the run: each side is too short alone.
        let fullWidth = try Self.hidden("a1b2c3d4\u{FF15}e5f6g7h8")
        #expect(fullWidth.isEmpty)
        let accented = try Self.hidden("a1b2c3d4\u{00E9}e5f6g7h8")
        #expect(accented.isEmpty)
    }

    @Test("Words, names with numbers and plain paths stay")
    func kept() throws {
        for text in ["Employee_Handbook_2024_Updated_Version.pdf", "feature/JIRA-1234-add-user-authentication-flow",
                     "src/components/UserProfile/UserProfileCard2.tsx", "Windows11-compatible", "ChristmasSale2024",
                     "top-10-tips-for-better-sleep", "src/main/java/com/example", "12/18/2024", "v1.2.3",
                     "VK7JG-NPHTM-C97JM-9MPGT-3V66T"] {
            let found = try Self.hidden(text)
            #expect(found.isEmpty, "\(text)")
        }
    }

    @Test("The link helper's third test: a prefixed id makes a link part an identifier")
    func linkThirdTest() throws {
        let links = PrivacyLinkDetector(config: try PrivacyFilterConfigTests.bundledConfig())
        #expect(links.holdsIdentifier("cus_NffrFeUfNVHib"))
        #expect(!links.holdsIdentifier("2024_United_States_presidential_election"))
    }

    /// The links the detector hides in `text`.
    static func links(_ text: String) throws -> [PrivacyDetection] {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        return try PrivacyDetector(config: config).detect(inSentText: text).filter { $0.kind == config.siteKind }
    }

    /// Each call site of the link helper's third test, with a prefixed body of 8 (taken) and of 7 (not taken): the
    /// first two tests take neither, so only the third test makes the link private.
    @Test("The third test makes a link private at each part it judges", arguments: [
        "https://pay.example.com/c/cus_NffrFeUf",
        "https://pay.example.com/c?from=cus_NffrFeUf",
        "https://cus_NffrFeUf.example.com/c",
        "mailto:team+cus_NffrFeUf@example.com",
        "https://example.com/r?next=https%3A%2F%2Fpay.example.org%2Fc%2Fcus_NffrFeUf",
        "https://example.com/r?next=%2Fc%2Fcus_NffrFeUf",
    ])
    func linkCallSites(link: String) throws {
        let found = try Self.links("See \(link) now.").map(\.original)
        #expect(found == [link])
        let short = link.replacingOccurrences(of: "cus_NffrFeUf", with: "cus_NffrFeU")
        let kept = try Self.links("See \(short) now.")
        #expect(kept.isEmpty)
    }

    @Test("A site whose label is a random-looking value shows no site")
    func siteLabel() throws {
        let random = try Self.links("See https://x.qwerty12uiopasdf.com/?token=abc now.")
        #expect(random.count == 1)
        #expect(random.first?.site == nil)
        let plain = try Self.links("See https://x.qwerty12uiopasd.com/?token=abc now.")
        #expect(plain.first?.site == "qwerty12uiopasd.com")
    }

    @Test("A hidden link's label word spreads when the third test takes it")
    func labelWordSpread() throws {
        let taken = try Self.links("Open [cus_NffrFeUf](https://pay.example.com/?token=abc) now.")
        let takenWord = taken.first { $0.original == "cus_NffrFeUf" }
        #expect(takenWord?.spread == "cus_NffrFeUf")
        let short = try Self.links("Open [cus_NffrFeU](https://pay.example.com/?token=abc) now.")
        let shortWord = short.first { $0.original == "cus_NffrFeU" }
        #expect(shortWord != nil)
        #expect(shortWord?.spread == nil)
    }

    @Test("A hex part too short for the random rule is private by the second test alone")
    func hexPart() throws {
        let random = try Self.hidden("deadbeef1")
        #expect(random.isEmpty)
        let found = try Self.links("See https://example.com/f/deadbeef1 now.").map(\.original)
        #expect(found == ["https://example.com/f/deadbeef1"])
        let short = try Self.links("See https://example.com/f/deadbe1 now.")
        #expect(short.isEmpty)
    }

    /// The filter's two passes with an id: the id one text hides is hidden in another text where detection alone keeps
    /// it (inside an address), and an excluded compound stays in every text.
    @Test("Two passes: an id spreads to another text, and an excluded compound stays everywhere")
    func twoPasses() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let address = "Write to cus_NffrFeUfNVHib@example.com about Windows11-compatible."
        let alone = try filter.filter(texts: [address], context: PrivacyFilterContext(config: config))
        #expect(alone.texts == [address])
        #expect(alone.written.isEmpty)
        let both = try filter.filter(texts: ["Ref cus_NffrFeUfNVHib for the Windows11-compatible plan.", address],
                                     context: PrivacyFilterContext(config: config))
        let placeholder = try #require(both.written.first).text
        #expect(both.written.count == 1)
        #expect(both.texts == ["Ref \(placeholder) for the Windows11-compatible plan.",
                               "Write to \(placeholder)@example.com about Windows11-compatible."])
    }

    @Test("The address search is linear: a 1 MiB run with no @ is read in the time budget")
    func addressSearchTime() throws {
        let detector = try Self.detector()
        let units = [UInt16](repeating: UInt16(UInt8(ascii: "a")), count: 1_048_576)
        let clock = ContinuousClock()
        let elapsed = clock.measure { _ = detector.find(in: units, blocked: [Bool](repeating: false, count: units.count)) }
        #expect(elapsed < .seconds(5), "\(elapsed)")
    }

    @Test("A request whose sent text holds 4097 distinct ids is refused and keeps nothing")
    func pastTheBoundIsRefused() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let text = (0..<(config.context.maximumEntries + 1)).map(Self.id).joined(separator: " ")
        #expect(throws: PrivacyFilterError.contextBound) {
            _ = try filter.filter(texts: [text], context: context)
        }
        #expect(context.snapshot.byOriginal.isEmpty)
        // Control: the same ids up to the bound go.
        let fits = (0..<config.context.maximumEntries).map(Self.id).joined(separator: " ")
        let result = try filter.filter(texts: [fits], context: context)
        #expect(result.written.count == config.context.maximumEntries)
    }

    @Test("Ids only in scan-only text add no entry, and the request goes")
    func scanOnlyIdsAreNotScanned() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let source = (0..<5000).map(Self.id).joined(separator: "\n")
        let result = try filter.filter(texts: ["What does this log say?"], scanOnly: [source], context: context)
        #expect(result.texts == ["What does this log say?"])
        #expect(context.snapshot.byOriginal.isEmpty)
        // Control: an id in the sent text is hidden as ID.
        let sent = try filter.filter(texts: ["Look at \(Self.id(1))"], scanOnly: [source], context: context)
        let kinds = sent.written.map(\.kind)
        #expect(kinds == [config.detection.random.kind])
    }

    @Test("A cut through an id keeps or drops it whole, and a source full of ids cuts without passing the bound")
    func cutSources() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let id = Self.id(7)
        let text = "See \(id) now."
        // The limit falls inside the id: the cut moves back to its start, so no fragment is sent.
        let limit = "See ".utf16.count + 5
        let cut = try filter.safeCut(text, limit: limit, context: context)
        #expect(cut.text == "See ")
        let log = (0..<5000).map(Self.id).joined(separator: "\n")
        let longCut = try filter.safeCut(log, limit: 100, context: context)
        #expect(longCut.text.utf16.count <= 100)
        #expect(!longCut.text.isEmpty)
    }

    /// A tool round reads its cut and excerpt sources as the filter's other calls do: a source holding more ids than
    /// the context bound adds none of its own, and only the ids the sent text carries become entries, whole.
    @Test("A tool round over a source full of ids sends its cut and excerpt with only their own ids")
    func toolRoundSources() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let ids = (0..<5000).map(Self.id)
        let log = ids.joined(separator: "\n")
        let marks = PrivacyRequestFilter.ExcerptMarks(open: "\u{1}", close: "\u{2}", ellipsis: "\u{2026}")
        let excerpt = "\u{2026}\(Self.id(41))\n\(Self.id(42))\u{2026}"
        let part = PrivacyRequestFilter.Part.pieces([.text("Log: "), .cut(log, limit: 200, keepingEnd: false), .text(" Match: "),
                                                    .excerpt(excerpt, sources: [log], marks: marks, withheld: "(none)")])
        let result = try filter.filter(toolParts: [part], context: context)
        let originals = context.snapshot.byOriginal.keys.map { String(decoding: $0, as: UTF16.self) }
        let kinds = Set(context.snapshot.byOriginal.values.map(\.kind))
        #expect(kinds == [config.detection.random.kind])
        #expect(Set(originals).isSubset(of: Set(ids)))
        // The excerpt's two ids and the whole ids the 200-unit cut keeps, never the 5000 of the source.
        #expect(originals.contains(Self.id(41)))
        #expect(originals.contains(Self.id(42)))
        #expect(originals.count < 20)
        // Nothing of an id is sent: every one in the output is a placeholder.
        let output = try #require(result.outputs.first)
        #expect(!ids.prefix(20).contains { output.contains($0) })
        #expect(output.range(of: "[kqzw][0-9]{4}", options: .regularExpression) == nil)
    }

    @Test("An excerpt of a source full of ids is aligned without passing the bound, and its ids go hidden")
    func excerptSources() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let log = (0..<5000).map(Self.id).joined(separator: "\n")
        let marks = PrivacyRequestFilter.ExcerptMarks(open: "\u{1}", close: "\u{2}", ellipsis: "\u{2026}")
        let excerpt = "\u{2026}\(Self.id(41))\n\(Self.id(42))\u{2026}"
        let aligned = try #require(try filter.alignedExcerpt(excerpt, sources: [log], marks: marks, scanOnly: [], context: context))
        #expect(aligned.text == excerpt)
        let result = try filter.filter(texts: [aligned.text], scanOnly: aligned.scanOnly, context: context)
        let kinds = Set(result.written.map(\.kind))
        #expect(kinds == [config.detection.random.kind])
        #expect(result.written.count == 2)
    }
}
