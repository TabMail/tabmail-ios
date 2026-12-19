/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Synchronization
import Testing
@testable import TabMail

/// A request filtered as a whole against one context: a value keeps one placeholder across texts and calls, a call
/// past the bound or a failing call changes nothing, parallel calls lose no entry, and the occurrence pass stays
/// inside its time budget on hostile input. Serialized, so each hostile timing runs on its own.
@Suite(.serialized)
struct PrivacyRequestFilterTests {
    /// The bundled config with its context bound replaced.
    static func config(maximumEntries: Int, maximumBytes: Int) throws -> PrivacyFilterConfig {
        let url = try #require(Bundle.main.url(forResource: PrivacyFilterConfig.resourceName, withExtension: "json"))
        var json = try #require(String(data: try Data(contentsOf: url), encoding: .utf8))
        json = json.replacingOccurrences(of: #""maximumEntries": 4096"#, with: "\"maximumEntries\": \(maximumEntries)")
        json = json.replacingOccurrences(of: #""maximumBytes": 393216"#, with: "\"maximumBytes\": \(maximumBytes)")
        return try PrivacyFilterConfig.decode(Data(json.utf8)).get()
    }

    static func code(_ value: String) -> String { "Your verification code is \(value)." }

    // MARK: - The context

    @Test func sameOriginalKeepsItsPlaceholderAcrossCalls() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let first = try filter.filter(texts: [Self.code("482193")], context: context)
        let second = try filter.filter(texts: ["Again: 482193", Self.code("739104")], context: context)
        let placeholder = try #require(first.written.first)
        let again = try #require(second.texts.first)
        #expect(again == "Again: \(placeholder.text)")
        #expect(second.written.first == placeholder)
        // A later call writes a known placeholder it did not issue, and a new one with an id not issued before.
        #expect(second.written.count == 2)
        #expect(Set(second.written.map(\.id)).count == 2)
        let map = context.snapshot
        #expect(map.ids.count == 2)
        #expect(Set(map.byOriginal.values.map(\.id)) == map.ids)
        // A placeholder the context holds from an earlier call is carried only by a call that writes it, and a call
        // that finds it again only in a scan-only text leaves the entry it found where it was.
        let beforeThird = context.snapshot
        let third = try filter.filter(texts: ["Nothing to hide here."], scanOnly: [Self.code("482193")], context: context)
        #expect(third.written.isEmpty)
        #expect(third.texts == ["Nothing to hide here."])
        let afterThird = context.snapshot
        #expect(afterThird.byOriginal == beforeThird.byOriginal)
        #expect(afterThird.bySpread == beforeThird.bySpread)
        #expect(afterThird.ids == beforeThird.ids)
        #expect(afterThird.bytes == beforeThird.bytes)
        let fourth = try filter.filter(texts: ["Again: 482193"], context: context)
        #expect(fourth.texts == ["Again: \(placeholder.text)"])
    }

    /// A placeholder's id is its value's keyed id under the context's key, the same in one call and across calls and
    /// in another context on the same key, and a different key gives another id.
    @Test func idsAreTheValuesKeyedIds() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let together = PrivacyFilterContext(config: config)
        _ = try filter.filter(texts: [Self.code("482193"), Self.code("739104")], context: together)
        let apart = PrivacyFilterContext(config: config)
        _ = try filter.filter(texts: [Self.code("482193")], context: apart)
        _ = try filter.filter(texts: [Self.code("739104")], context: apart)
        let expected = Set(["482193", "739104"].map { PrivacyKey.test.id(kind: "CODE", value: Array($0.utf16)) })
        #expect(expected.contains("jeb8351j14"))
        for context in [together, apart] {
            let map = context.snapshot
            #expect(Set(map.byOriginal.values.map(\.id)) == expected)
            #expect(map.ids == expected)
        }
        let other = PrivacyFilterContext(config: config, key: try #require(PrivacyKey(bytes: Data(repeating: 7, count: 32))))
        let elsewhere = try filter.filter(texts: [Self.code("482193")], context: other)
        #expect(elsewhere.written.map(\.id) != ["jeb8351j14"])
    }

    /// Two different values under one id in a scope fail the call closed, and the context keeps nothing from it. A
    /// real collision needs 2^25 values, so the scope here already holds the second value's id with no value behind it.
    @Test func anIdCollisionFailsClosed() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        _ = try filter.filter(texts: [Self.code("482193")], context: context)
        let taken = PrivacyKey.test.id(kind: "CODE", value: Array("615028".utf16))
        try context.transaction { map in _ = map.ids.insert(taken) }
        let before = context.snapshot
        #expect(throws: PrivacyFilterError.idCollision) {
            _ = try filter.filter(texts: [Self.code("739104"), Self.code("615028")], context: context)
        }
        let after = context.snapshot
        #expect(after.byOriginal == before.byOriginal)
        #expect(after.bySpread == before.bySpread)
        #expect(after.ids == before.ids)
        #expect(after.bytes == before.bytes)
    }

    /// The entry bound counts originals, not spread values: two spellings of one code are two originals that share one
    /// spread value, and with room for one entry the call fails and keeps nothing.
    @Test func entryBoundCountsOriginals() throws {
        let config = try Self.config(maximumEntries: 1, maximumBytes: 1_048_576)
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let before = context.snapshot
        #expect(throws: PrivacyFilterError.contextBound) {
            _ = try filter.filter(texts: ["Your code is 482\u{200B}193", "Your verification code is 482193"], context: context)
        }
        let after = context.snapshot
        #expect(after.byOriginal == before.byOriginal)
        #expect(after.bySpread == before.bySpread)
        #expect(after.ids == before.ids)
        #expect(after.bytes == before.bytes)
    }

    /// A held value also stands in a text in its JSON string form (a resent JSON answer): there it takes the same
    /// placeholder, as its plain form does.
    @Test func jsonEscapedFormOfAHeldValueIsHidden() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let password = #"Qv8"Tn3\w2"#, escaped = #"Qv8\"Tn3\\w2"#
        let result = try PrivacyRequestFilter(config: config).filter(
            texts: ["Password: \(password)", #"{"note":"see "# + escaped + #" later"}"#, "Again \(password) here"],
            context: PrivacyFilterContext(config: config))
        let placeholder = try #require(result.written.first)
        #expect(result.texts.count == 3)
        guard result.texts.count == 3 else { return }
        #expect(result.texts[1] == #"{"note":"see "# + placeholder.text + #" later"}"#, "the escaped form: \(result.texts[1])")
        #expect(result.texts[2] == "Again \(placeholder.text) here", "control: the plain form")
    }

    /// A link the filter itself hides keeps the link as read (the writer's escapes undone) as its spread value. The
    /// bound counts the password's value, which the search is built from, and nothing for the link.
    @Test func linkHiddenByTheFilterStoresItsReadingAndCountsNoBytes() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let context = PrivacyFilterContext(config: config)
        let password = "Xk7(mQ2p9", written = "https://example.com/start?p=Xk7\\(mQ2p9", read = "https://example.com/start?p=Xk7(mQ2p9"
        let result = try PrivacyRequestFilter(config: config).filter(texts: ["Password: \(password)", "[help](\(written))"],
                                                                     context: context)
        let link = try #require(result.written.last)
        let map = context.snapshot
        #expect(link.kind == config.siteKind)
        #expect(map.byOriginal[Array(written.utf16)] == link)
        #expect(map.bySpread[Array(read.utf16)] == link)
        #expect(map.bytes == password.utf8.count)
    }

    /// An occurrence of a known value that runs into a span already hidden (starting inside it, or starting before it
    /// and ending inside it) is hidden together with that span: no part of either value is left bare beside a
    /// placeholder, and the answer restores the text exactly.
    @Test(arguments: [("tok3n\"Zq9xY2", "Open https://example.com/verify?token=tok3n\"Zq9xY2 now", "Open  now"),
                      ("Kq7:https", "Open Kq7:https://example.com/verify?token=abc now", "Open  now"),
                      ("Xk7#48219", "your code Xk7#48219", "your code "),
                      ("Xk7#48219", "Your verification code is Xk7#48219.", "Your verification code is ."),
                      ("Pw#4821", "your code Pw#4821 9302 today", "your code  today")])
    func occurrenceRunningIntoAHiddenSpanIsHiddenWithIt(_ password: String, _ text: String, _ bare: String) throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let context = PrivacyFilterContext(config: config)
        let filter = try PrivacyRequestFilter(config: config)
        // The fixture reaches the overlap: detection in the second text finds a span that runs into the password's
        // occurrence without being it.
        let at = try #require(text.range(of: password)).lowerBound.utf16Offset(in: text)
        let occurrence = at..<(at + password.utf16.count)
        let detections = try #require(filter.prepare(texts: ["Password: \(password)", text], scanOnly: []).detections.last)
        #expect(detections.contains { $0.span.overlaps(occurrence) && $0.span != occurrence })
        let result = try filter.filter(texts: ["Password: \(password)", text], context: context)
        let filtered = try #require(result.texts.last)
        var rest = filtered
        for placeholder in result.written { rest = rest.replacingOccurrences(of: placeholder.text, with: "") }
        #expect(rest == bare)
        #expect(result.written.filter { filtered.contains($0.text) }.count == 1)
        let carried = try PrivacyRestore.Carried(Set(result.written), context: context)
        #expect(try PrivacyRestore(config: config).restore(text: filtered, carried: carried) == text)
    }

    /// Random texts where a known password and a fresh detection (a cued code, a link) overlap in every way: every
    /// known value's occurrence lies inside exactly one replaced span (never split by an edge, never left bare), replaced
    /// spans never overlap, and every text restores exactly. Fixed seeds, so a failure reproduces.
    @Test(arguments: [UInt64(7), 0xBADC0DE, 0x0DDBA11])
    func knownValuesAreNeverSplitByAReplacedSpan(seed: UInt64) throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        var random = SplitMix64(seed: seed)
        func pick(_ choices: [String]) -> String { choices[Int.random(in: 0..<choices.count, using: &random)] }
        for round in 0..<150 {
            let password = pick(["Xk7/", "Kq7:", "Zq7-", "tok3n\"", "Pw#"]) + pick(["48219", "482193", "73910462", "Pw9k"])
                + pick(["", "/x", "-9q"])
            let text = pick(["your code ", "Your verification code is ", "Open ", "code: ", "see "])
                + pick(["", "https://example.com/verify?token=", "https://example.com/a/"]) + password
                + pick(["", " now", "\"tail", "/739104", ". Code 615028", " 93", " 9302"])
            let context = PrivacyFilterContext(config: config)
            let texts = ["Password: \(password)", text]
            let prepared = filter.prepare(texts: texts, scanOnly: [])
            var map = context.snapshot
            let rewritten = try filter.rewrite(prepared, map: &map, key: context.key)
            let index = PrivacyOccurrenceIndex(Array(filter.searchedValues(in: map).keys))
            for (position, spans) in rewritten.replaced.enumerated() {
                let label = "seed \(seed) round \(round) text \(position): \(texts[position])"
                for (left, right) in zip(spans, spans.dropFirst()) { #expect(left.upperBound <= right.lowerBound, "\(label)") }
                let view = prepared.views[position]
                for occurrence in index.wholeOccurrences(in: view.units) {
                    let span = view.sentRange(occurrence.range)
                    let holding = spans.filter { $0.lowerBound <= span.lowerBound && span.upperBound <= $0.upperBound }
                    #expect(holding.count == 1, "\(label): \(span) not inside exactly one replaced span")
                }
            }
            // The same request through the context, restored.
            let result = try filter.filter(texts: texts, context: context)
            let carried = try PrivacyRestore.Carried(Set(result.written), context: context)
            let restore = try PrivacyRestore(config: config)
            for (sent, original) in zip(result.texts, texts) {
                #expect(try restore.restore(text: sent, carried: carried) == original, "seed \(seed) round \(round)")
            }
        }
    }

    @Test func callPastTheBoundThrowsAndKeepsNoChange() throws {
        let config = try Self.config(maximumEntries: 2, maximumBytes: 1_048_576)
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        _ = try filter.filter(texts: [Self.code("482193")], context: context)
        let before = context.snapshot
        #expect(throws: PrivacyFilterError.contextBound) {
            _ = try filter.filter(texts: [Self.code("739104"), Self.code("615028")], context: context)
        }
        let after = context.snapshot
        #expect(after.byOriginal == before.byOriginal)
        #expect(after.bySpread == before.bySpread)
        #expect(after.ids == before.ids)
        #expect(after.bytes == before.bytes)
        // One more entry still fits.
        _ = try filter.filter(texts: [Self.code("739104")], context: context)
        #expect(context.snapshot.byOriginal.count == 2)
    }

    @Test func byteBoundCountsTheSearchedValueOnce() throws {
        // "482193" is searched for again as 6 bytes; its original does not count: 6 fits, 5 does not.
        let fits = try Self.config(maximumEntries: 4096, maximumBytes: 6)
        let context = PrivacyFilterContext(config: fits)
        _ = try PrivacyRequestFilter(config: fits).filter(texts: [Self.code("482193")], context: context)
        #expect(context.snapshot.bytes == 6)
        let tight = try Self.config(maximumEntries: 4096, maximumBytes: 5)
        #expect(throws: PrivacyFilterError.contextBound) {
            _ = try PrivacyRequestFilter(config: tight).filter(texts: [Self.code("482193")], context: PrivacyFilterContext(config: tight))
        }
    }

    /// An original found only in a scan-only text protects the call's sent texts, and stays in the context only when a
    /// sent text carries its placeholder.
    @Test func unsentOriginalsLeaveTheContext() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let unsent = try filter.filter(texts: ["Nothing to hide here."], scanOnly: [Self.code("482193")], context: context)
        #expect(unsent.written.isEmpty)
        let empty = context.snapshot
        #expect(empty.byOriginal.isEmpty)
        #expect(empty.bySpread.isEmpty)
        #expect(empty.ids.isEmpty)
        #expect(empty.bytes == 0)
        let sent = try filter.filter(texts: ["Bring 482193 today."], scanOnly: [Self.code("482193")], context: context)
        let placeholder = try #require(sent.written.first)
        #expect(sent.texts == ["Bring \(placeholder.text) today."])
        let kept = context.snapshot
        #expect(kept.byOriginal[Array("482193".utf16)] == placeholder)
        #expect(kept.bySpread[Array("482193".utf16)] == placeholder)
        #expect(kept.ids == [placeholder.id])
        #expect(kept.bytes == 6)
        // A later call reads what the context kept: the value sent before is hidden with no cue of its own.
        let later = try filter.filter(texts: ["Again: 482193"], context: context)
        #expect(later.texts == ["Again: \(placeholder.text)"])
    }

    /// A spread value a sent spelling shares with a spelling found only in a scan-only text stays with the sent one: the
    /// sent text's detections register their spreads first, so the scan-only spelling leaves whole and a later bare
    /// repeat takes the sent value's placeholder.
    @Test func aSharedSpreadStaysWithTheSentSpelling() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let sent = try filter.filter(texts: [Self.code("482193")], scanOnly: ["Your code is 482\u{200B}193"], context: context)
        let placeholder = try #require(sent.written.first)
        #expect(sent.written.count == 1)
        let map = context.snapshot
        #expect(map.bySpread[Array("482193".utf16)] == placeholder)
        #expect(map.byOriginal[Array("482193".utf16)] == placeholder)
        #expect(map.byOriginal[Array("482\u{200B}193".utf16)] == nil)
        #expect(map.byOriginal.count == 1)
        #expect(map.ids == [placeholder.id])
        #expect(map.bytes == 6)
        let later = try filter.filter(texts: ["Again: 482193"], context: context)
        #expect(later.texts == ["Again: \(placeholder.text)"])
    }

    /// A value detected in a sent text that a merge hides under a wider span's placeholder was sent, hidden: it stays in
    /// the context, so a later bare repeat is hidden too.
    @Test func aValueAMergeHidesStays() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let text = "ab 482193-Kq7z cd"
        let sent = PrivacyTextDeletion.delete(from: text, config: config.deletion)
        let view = PrivacyReadingView(sentText: sent, readThrough: config.detection.readThroughRanges)
        let wide = PrivacyDetection(kind: "PASSWORD", span: 3..<14, evidence: 3..<14, original: "482193-Kq7z", site: nil,
                                    spread: "482193-Kq7z")
        let inner = PrivacyDetection(kind: "CODE", span: 3..<9, evidence: 3..<9, original: "482193", site: nil, spread: "482193")
        let prepared = PrivacyRequestFilter.Prepared(texts: [text], sent: [sent], views: [view], detections: [[wide, inner]],
                                                     extents: [[]], placeholders: [[]], scanned: [])
        var map = PrivacyFilterContext(config: config).snapshot
        let result = try filter.rewrite(prepared, map: &map, key: .test)
        let written = result.filtered.written
        #expect(written.count == 1)
        #expect(result.filtered.texts == ["ab \(written.first?.text ?? "") cd"])
        #expect(map.byOriginal[Array("482193".utf16)] != nil)
        #expect(map.bySpread[Array("482193".utf16)] != nil)
        let searched = Set(filter.searchedValues(in: map).keys)
        #expect(searched.contains(Array("482193".utf16)))
    }

    /// A call whose scan-only texts hold the bound's worth of cued codes keeps none of them and finishes inside the
    /// budget the hostile-input tests hold every scan to.
    @Test func scanOnlyLoadAtTheBoundStaysInsideTheBudget() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let count = config.context.maximumEntries
        let sources = stride(from: 0, to: count, by: 100).map { start in
            (start..<min(start + 100, count)).map { Self.code(String(format: "%06d", 100_000 + $0)) }.joined(separator: " ")
        }
        var sent: [String] = []
        let elapsed = try ContinuousClock().measure {
            sent = try filter.filter(texts: ["Nothing to hide here."], scanOnly: sources, context: context).texts
        }
        #if DEBUG
        let budget = Duration.seconds(10)
        #else
        let budget = Duration.seconds(5)
        #endif
        #expect(elapsed < budget)
        #expect(sent == ["Nothing to hide here."])
        #expect(context.snapshot.byOriginal.isEmpty)
    }

    /// The working map's byte bound, two-sided: scan-only codes whose bytes reach the bound exactly are read and kept
    /// nowhere; one code more fails closed and keeps nothing.
    @Test func workingBytesPastTheBoundThrow() throws {
        let config = try Self.config(maximumEntries: 1_000_000, maximumBytes: 60)
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let codes = config.context.maximumBytes / 6
        let within = (0..<codes).map { Self.code(String(format: "%06d", 400_000 + $0)) }
        let sent = try filter.filter(texts: ["Nothing to hide here."], scanOnly: within, context: context).texts
        #expect(sent == ["Nothing to hide here."])
        #expect(context.snapshot.byOriginal.isEmpty)
        let past = (0...codes).map { Self.code(String(format: "%06d", 500_000 + $0)) }
        #expect(throws: PrivacyFilterError.contextBound) {
            _ = try filter.filter(texts: ["Nothing to hide here."], scanOnly: past, context: context)
        }
        #expect(context.snapshot.byOriginal.isEmpty)
        #expect(context.snapshot.bytes == 0)
    }

    /// The paths a call at the working map's bound takes: a plain call, a chain's later round (whose keep reads the
    /// texts sent before it), and an excerpt whose sources hold the load (its dry run and its rewrite).
    enum BoundPath: CaseIterable { case texts, chainRound, excerpt }

    /// Scan-only passwords of the longest length, each one different (a five-digit number then a rotation of one
    /// alphabet), whose bytes reach the bound exactly: the largest search a call can build. On each path it finishes
    /// inside the hostile-input time budget, and the app's heap grows less than the budget the PDF reader's isolation
    /// test holds it to. The heap reading is process-wide (every malloc zone), so suites running beside this one can
    /// move it: for a measurement to quote, run this test alone.
    @Test(arguments: BoundPath.allCases)
    func workingMapAtTheBoundStaysInsideTheTimeAndMemoryBudgets(path: BoundPath) async throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let length = config.detection.password.maximumLength
        let count = config.context.maximumBytes / length
        let alphabet = Array("aB3dE5gH7jK9mN2pQ4sT6vW8yZ")
        let passwords = (0..<count).map { index in
            String(format: "%05d", index) + String((0..<(length - 5)).map { alphabet[($0 + index) % alphabet.count] })
        }
        let sources = stride(from: 0, to: count, by: 64).map { start in
            passwords[start..<min(start + 64, count)].map { "Password: \($0)" }.joined(separator: "\n")
        }
        let plain = "Nothing to hide here."
        let excerpt = "\u{1}Nothing\u{2} to hide here."
        // Each path's call, on a fresh context; a chain's first round (outside the measurement) sends one text, so
        // the measured round has texts sent before it.
        func call(_ load: [String]) throws -> () throws -> [String] {
            let context = PrivacyFilterContext(config: config)
            switch path {
            case .texts:
                return { try filter.filter(texts: [plain], scanOnly: load, context: context).texts }
            case .chainRound:
                var chain = try PrivacyFilterChain(filter: filter, context: context, parts: [.text("Hello there.")])
                return { try chain.round(toolOutputs: [plain], scanOnly: load).outputs }
            case .excerpt:
                let piece = PrivacyRequestFilter.Piece.excerpt(excerpt, sources: [plain] + load,
                                                                marks: PrivacyExcerptTests.marks, withheld: "")
                return { try filter.filter(parts: [.pieces([piece])], context: context).filtered.texts }
            }
        }
        let run = try call(sources)
        // Heap in use (the bytes allocated and not freed), sampled every 5 ms, not the process footprint, which also
        // keeps pages the allocator holds after a free.
        let before = HeapPeak.inUse()
        let peak = HeapPeak()
        let sampler = Task.detached {
            while !Task.isCancelled {
                peak.record(HeapPeak.inUse())
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        var sent: [String] = []
        let elapsed = try ContinuousClock().measure { sent = try run() }
        sampler.cancel()
        peak.record(HeapPeak.inUse())
        #if DEBUG
        let budget = Duration.seconds(10)
        #else
        let budget = Duration.seconds(5)
        #endif
        let grown = peak.value > before ? peak.value - before : 0
        print("working map at the bound, \(path): \(count) passwords, \(elapsed), heap in use grew \(grown / 1_048_576) MiB")
        #expect(sent.count == 1 && sent.first?.hasSuffix(" to hide here.") == true, "\(path): sent \(sent)")
        #expect(elapsed < budget)
        #expect(grown < 64 * 1024 * 1024, "heap in use grew \(grown) bytes")
        // The load is at the bound: one password more fails closed.
        let extra = "Password: 99999" + String(passwords.first?.dropFirst(5) ?? "")
        let past = try call(sources + [extra])
        #expect(throws: PrivacyFilterError.contextBound) { _ = try past() }
    }

    /// The working map is checked against the bound once the first pass has filled it, before the search is built
    /// from it or a link is hidden: here the link pass would hit an id collision (the scope already holds the link's
    /// id with no value behind it), and the bound is what the call reports.
    @Test func workingMapIsCheckedBeforeTheSearch() throws {
        let config = try Self.config(maximumEntries: 1, maximumBytes: 1_048_576)
        let filter = try PrivacyRequestFilter(config: config)
        let codes = config.context.maximumEntries + 1
        let texts = (0..<codes).map { Self.code(String(format: "%06d", 600_000 + $0)) }
            + ["See https://example.com/page?ref=600000 today"]
        // The link's id, from a filter with room for every entry (the filter's own config holds the bound it checks).
        // With that room, the same call reaches the link pass and reports the collision.
        let roomyConfig = try Self.config(maximumEntries: 100, maximumBytes: 1_048_576)
        let roomyFilter = try PrivacyRequestFilter(config: roomyConfig)
        let roomy = PrivacyFilterContext(config: roomyConfig)
        _ = try roomyFilter.filter(texts: texts, context: roomy)
        let link = try #require(roomy.snapshot.byOriginal.values.first { $0.kind == config.siteKind })
        let collides = PrivacyFilterContext(config: roomyConfig)
        try collides.transaction { map in _ = map.ids.insert(link.id) }
        #expect(throws: PrivacyFilterError.idCollision) { _ = try roomyFilter.filter(texts: texts, context: collides) }
        let context = PrivacyFilterContext(config: config)
        try context.transaction { map in _ = map.ids.insert(link.id) }
        #expect(throws: PrivacyFilterError.contextBound) { _ = try filter.filter(texts: texts, context: context) }
        #expect(context.snapshot.byOriginal.isEmpty)
    }

    /// An excerpt's source alone cues a value an earlier text of the chain sent bare: the value stays, so the chain's
    /// check fails its round. With no earlier text it leaves.
    @Test func anExcerptSourceCueStaysWhenAnEarlierTextSentTheValue() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let source = "Meeting notes kinkajou. Your verification code is 482193."
        let piece = PrivacyRequestFilter.Piece.excerpt("\u{1}Meeting\u{2} notes kinkajou\u{2026}", sources: [source],
                                                       marks: PrivacyExcerptTests.marks, withheld: "")
        let earlier = PrivacyFilterContext(config: config)
        let kept = try filter.filter(parts: [.pieces([piece])], sentBefore: ["Reminder: 482193 expires soon."], context: earlier)
        #expect(kept.withheld == [false])
        #expect(Array(earlier.snapshot.byOriginal.keys) == [Array("482193".utf16)])
        let none = PrivacyFilterContext(config: config)
        let dropped = try filter.filter(parts: [.pieces([piece])], context: none)
        #expect(dropped.withheld == [false])
        #expect(none.snapshot.byOriginal.isEmpty)
    }

    /// The working map's entry bound, two-sided: scan-only codes up to the bound are read and kept nowhere; one more
    /// fails closed and keeps nothing.
    @Test func workingMapPastTheBoundThrows() throws {
        let config = try Self.config(maximumEntries: 2, maximumBytes: 1_048_576)
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let bound = config.context.maximumEntries
        let within = (0..<bound).map { Self.code(String(format: "%06d", 200_000 + $0)) }
        _ = try filter.filter(texts: ["Nothing to hide here."], scanOnly: within, context: context)
        let past = (0...bound).map { Self.code(String(format: "%06d", 300_000 + $0)) }
        #expect(throws: PrivacyFilterError.contextBound) {
            _ = try filter.filter(texts: ["Nothing to hide here."], scanOnly: past, context: context)
        }
        #expect(context.snapshot.byOriginal.isEmpty)
    }

    /// Values a call reads but does not send leave the context, so calls that each read nearly the bound's worth do
    /// not pile up past it: the second call here would pass the bound if the first had kept its unsent values.
    @Test func unsentValuesDoNotPileUpAcrossCalls() throws {
        let config = try Self.config(maximumEntries: 24, maximumBytes: 1_048_576)
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        for (round, code) in ["739104", "615028"].enumerated() {
            let links = (0..<20).map { "Open https://example.com/track?token=a1b2c3d4e5f6r\(round)n\($0) now" }
            let result = try filter.filter(texts: [Self.code("482193")], scanOnly: links + [Self.code(code)], context: context)
            #expect(result.written.count == 1)
            let map = context.snapshot
            #expect(map.byOriginal.count == 1)
            #expect(map.bySpread.count == 1)
            #expect(map.ids.count == 1)
            #expect(map.bytes == 6)
        }
    }

    /// Only the values the search is built from count toward the bound before the search: source-only links past it
    /// are read, sent nowhere and leave, while the same number of source-only codes throws.
    @Test func sourceOnlyLinksPastTheBoundDoNotCountBeforeTheSearch() throws {
        let config = try Self.config(maximumEntries: 2, maximumBytes: 1_048_576)
        let filter = try PrivacyRequestFilter(config: config)
        let past = config.context.maximumEntries + 1
        let links = (0..<past).map { "Open https://example.com/track?token=a1b2c3d4e5f6s\($0) now" }
        let context = PrivacyFilterContext(config: config)
        let result = try filter.filter(texts: ["Nothing to hide here."], scanOnly: links, context: context)
        #expect(result.texts == ["Nothing to hide here."])
        #expect(context.snapshot.byOriginal.isEmpty)
        #expect(context.snapshot.bySpread.isEmpty)
        #expect(context.snapshot.ids.isEmpty)

        let codes = (0..<past).map { Self.code(String(format: "%06d", 700_000 + $0)) }
        #expect(throws: PrivacyFilterError.contextBound) {
            try filter.filter(texts: ["Nothing to hide here."], scanOnly: codes, context: context)
        }
        #expect(context.snapshot.byOriginal.isEmpty)
    }

    /// A link hidden for the known value it holds adds its own entry after the first pass, and the call still fails
    /// at the bound and keeps nothing.
    @Test func boundIsCheckedWhenTheCallEnds() throws {
        let config = try Self.config(maximumEntries: 1, maximumBytes: 1_048_576)
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let before = context.snapshot
        #expect(throws: PrivacyFilterError.contextBound) {
            _ = try filter.filter(texts: [Self.code("482193"), "See https://example.com/page?ref=482193 today"], context: context)
        }
        let after = context.snapshot
        #expect(after.byOriginal == before.byOriginal)
        #expect(after.bySpread == before.bySpread)
        #expect(after.ids == before.ids)
        #expect(after.bytes == before.bytes)
    }

    /// The bound counts UTF-8 bytes: a searched value with a non-ASCII character (an identifier word in a hidden
    /// link's label) counts each of its two bytes.
    @Test func byteBoundCountsUTF8() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let context = PrivacyFilterContext(config: config)
        let word = "caf\u{E9}-a1b2c3d4"
        _ = try PrivacyRequestFilter(config: config).filter(texts: ["Open [\(word)](https://example.com/start?token=abc123def) now"],
                                                            context: context)
        let map = context.snapshot
        #expect(map.bySpread[Array(word.utf16)] != nil)
        #expect(map.bytes == word.utf8.count)
        #expect(word.utf8.count == word.utf16.count + 1)
    }

    /// Links cost the byte bound nothing: a session holding many long hidden links (click-tracking URLs of hundreds of
    /// characters) stays inside a bound sized for the values the search is built from. The search is built from
    /// exactly the counted values (a code and an identifier word in a link's label), never from a link.
    @Test func hiddenLinksCountNoBytes() throws {
        let word = "caf\u{E9}-a1b2c3d4"
        let config = try Self.config(maximumEntries: 4096, maximumBytes: 6 + word.utf8.count)
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        let links = (0..<50).map { "https://example.com/track?token=\(String(repeating: "a1b2c3d4", count: 40))\($0)" }
        _ = try filter.filter(texts: [Self.code("482193"), "Open [\(word)](https://example.com/start?token=abc123def) now",
                                      links.joined(separator: " ")], context: context)
        let map = context.snapshot
        // The code, the label word, its link and the 50 links.
        #expect(map.byOriginal.count == 53)
        #expect(map.bytes == 6 + word.utf8.count)
        let searched = filter.searchedValues(in: map)
        #expect(Set(searched.keys) == Set([Array("482193".utf16), Array(word.utf16)]))
        #expect(map.bytes == searched.keys.reduce(0) { $0 + String(decoding: $1, as: UTF16.self).utf8.count })
    }

    /// The bound counts the value as searched, not as written: a code written with a character read through
    /// (U+200B, 3 bytes) counts its 6 digits.
    @Test func byteBoundCountsTheValueAsRead() throws {
        let config = try Self.config(maximumEntries: 4096, maximumBytes: 6)
        let context = PrivacyFilterContext(config: config)
        _ = try PrivacyRequestFilter(config: config).filter(texts: [Self.code("482\u{200B}193")], context: context)
        let map = context.snapshot
        #expect(map.byOriginal[Array("482\u{200B}193".utf16)] != nil)
        #expect(map.bytes == 6)
    }

    /// A value already held counts once, however often later calls see it again.
    @Test func repeatedValueAddsNoBytes() throws {
        let config = try Self.config(maximumEntries: 4096, maximumBytes: 6)
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        _ = try filter.filter(texts: [Self.code("482193")], context: context)
        _ = try filter.filter(texts: [Self.code("482193"), "Again 482193"], context: context)
        let bytes = context.snapshot.bytes
        #expect(bytes == 6)
    }

    /// Text shaped like a placeholder travels as a `TEXT` placeholder whose original is the literal exactly, even where
    /// it holds a known value whole: the value inside it is not replaced on its own.
    @Test func placeholderShapedTextTravelsWholeAsALiteral() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let context = PrivacyFilterContext(config: config)
        let held = PrivacyPlaceholder(kind: "CODE", id: "q7rstq7rst", site: nil)
        try context.transaction { map in
            map.bySpread[Array("a1b2c".utf16)] = held
            map.byOriginal[Array("a1b2c".utf16)] = held
        }
        let result = try PrivacyRequestFilter(config: config).filter(texts: ["See [CODE_a1b2c] and a1b2c"], context: context)
        let text = try #require(result.texts.first)
        let literal = try #require(result.written.first { $0.kind == config.literalKind })
        #expect(text == "See \(literal.text) and \(held.text)")
        #expect(context.snapshot.byOriginal[Array("[CODE_a1b2c]".utf16)] == literal)
    }

    /// A token-shaped literal inside a personalized link stays inside the link's original: the request holds one link
    /// placeholder, the context holds no literal entry of its own, and restore writes the link back exactly.
    @Test func aLiteralInsideAPersonalizedLinkStaysInTheLink() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let context = PrivacyFilterContext(config: config)
        let link = "https://example.com/reset?token=8f3k2j9dq7&next=[CODE_a1b2c]"
        let text = "Reset your password: \(link)"
        let result = try PrivacyRequestFilter(config: config).filter(texts: [text], context: context)
        #expect(result.written.map(\.kind) == [config.siteKind])
        let map = context.snapshot.byOriginal
        #expect(map.count == 1)
        #expect(!map.values.contains { $0.kind == config.literalKind })
        #expect(map[Array(link.utf16)] == result.written.first)
        let carried = try PrivacyRestore.Carried(Set(result.written), context: context)
        let filtered = try #require(result.texts.first)
        #expect(try PrivacyRestore(config: config).restore(text: filtered, carried: carried) == text)
    }

    /// A link label the real HTML writer converted, holding a token-shaped literal: the writer escapes its brackets, the
    /// literal is a TEXT placeholder in that written spelling, and an answer quoting the label without the escapes
    /// shows the literal as written there, never the code the same request carries.
    @Test func aLinkLabelLiteralIsRestoredInTheWritersSpelling() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let context = PrivacyFilterContext(config: config)
        let html = #"<p><a href="https://example.com/help">[CODE_a1b2c]</a></p><p>Your verification code is 482193.</p>"#
        let sent = EmailFilter.htmlToPlainText(html)
        let written = #"\[CODE\_a1b2c\]"#
        #expect(sent.contains(written), "\(sent)")
        let result = try PrivacyRequestFilter(config: config).filter(texts: [sent], context: context)
        let literal = try #require(result.written.first { $0.kind == config.literalKind })
        let code = try #require(result.written.first { $0.kind == config.detection.code.kind })
        #expect(context.snapshot.byOriginal[Array(written.utf16)] == literal)
        let carried = try PrivacyRestore.Carried(Set(result.written), context: context)
        let answer = "The label reads \(literal.text); the code is \(code.text)."
        let restored = try PrivacyRestore(config: config).restore(text: answer, carried: carried)
        #expect(restored == "The label reads \(written); the code is 482193.")
    }

    @Test func failingCallLeavesTheContextUnchanged() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let context = PrivacyFilterContext(config: config)
        _ = try filter.filter(texts: [Self.code("482193")], context: context)
        try context.transaction { map in _ = map.ids.insert(PrivacyKey.test.id(kind: "CODE", value: Array("615028".utf16))) }
        let before = context.snapshot
        // The second value's id is taken, so the call fails after the first value is already in its working map.
        #expect(throws: PrivacyFilterError.idCollision) {
            _ = try filter.filter(texts: [Self.code("739104"), Self.code("615028")], context: context)
        }
        let after = context.snapshot
        #expect(after.byOriginal == before.byOriginal)
        #expect(after.bySpread == before.bySpread)
        #expect(after.ids == before.ids)
    }

    // MARK: - Offsets

    @Test func offsetsMoveThroughSeveralReplacements() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let context = PrivacyFilterContext(config: config)
        let text = "Code 482193, again 482193 end"
        let result = try PrivacyRequestFilter(config: config).filter(texts: ["Your code is 482193", text], context: context)
        let filtered = try #require(result.texts.last)
        let placeholder = try #require(result.written.first).text
        #expect(filtered == "Code \(placeholder), again \(placeholder) end")
        let map = try #require(result.offsets.last)
        let grow = placeholder.utf16.count - 6
        #expect(map.filteredOffset(0) == 0)
        #expect(map.filteredOffset(5) == 5)
        #expect(map.filteredOffset(8) == 5 + placeholder.utf16.count)
        #expect(map.filteredOffset(19) == 19 + grow)
        #expect(map.filteredOffset(22) == 19 + grow + placeholder.utf16.count)
        #expect(map.filteredOffset(text.utf16.count) == filtered.utf16.count)
        // Out of range offsets are held to the text.
        #expect(map.filteredOffset(-3) == 0)
        #expect(map.filteredOffset(text.utf16.count + 9) == filtered.utf16.count)
    }

    /// An offset between the halves of a surrogate pair moves to the pair's start; a read-through character inside a
    /// value is inside its span.
    @Test func offsetsInsideAPairAndInsideAReadThroughValue() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let context = PrivacyFilterContext(config: config)
        let text = "\u{1F600} Your code is 482\u{200B}193."
        let result = try PrivacyRequestFilter(config: config).filter(texts: [text], context: context)
        let placeholder = try #require(result.written.first).text
        let filtered = try #require(result.texts.first)
        #expect(filtered == "\u{1F600} Your code is \(placeholder).")
        let map = try #require(result.offsets.first)
        #expect(map.filteredOffset(1) == 0)
        // 482 starts at 16; the read-through character is at 19, inside the replaced span.
        #expect(map.filteredOffset(16) == 16)
        #expect(map.filteredOffset(19) == 16 + placeholder.utf16.count)
        #expect(map.filteredOffset(text.utf16.count) == filtered.utf16.count)
    }

    // MARK: - Parallel calls

    /// Parallel calls on one context, each at a seeded random moment: every original ends with one placeholder, no
    /// id is issued twice, and each call wrote the placeholder the context holds for its value.
    @Test(arguments: [UInt64(1), 0x5EED, 0xC0FFEE])
    func parallelCallsLoseNoEntry(seed: UInt64) async throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let context = PrivacyFilterContext(config: config)
        let values = (0..<40).map { String(482_100 + $0 * 7) }
        let results = try await withThrowingTaskGroup(of: [(value: String, text: String)].self) { group in
            for worker in 0..<8 {
                group.addTask {
                    var random = SplitMix64(seed: seed &+ UInt64(worker))
                    let filter = try PrivacyRequestFilter(config: config)
                    var seen: [(value: String, text: String)] = []
                    for _ in 0..<25 {
                        try await Task.sleep(for: .microseconds(Int.random(in: 0..<300, using: &random)))
                        let value = values[Int.random(in: 0..<values.count, using: &random)]
                        let result = try filter.filter(texts: [Self.code(value)], context: context)
                        seen.append((value, try #require(result.texts.first, "seed \(seed)")))
                    }
                    return seen
                }
            }
            return try await group.reduce(into: []) { $0 += $1 }
        }
        let map = context.snapshot
        #expect(Set(map.byOriginal.values.map(\.id)).count == map.byOriginal.count, "seed \(seed)")
        #expect(map.ids.count == map.byOriginal.count, "seed \(seed)")
        for (value, text) in results {
            let placeholder = try #require(map.byOriginal[Array(value.utf16)], "seed \(seed)")
            #expect(text == Self.code(placeholder.text), "seed \(seed)")
        }
    }

    // MARK: - The occurrence pass

    /// The plain comparison the automaton replaced, kept as its oracle: at each start whose left side is not a
    /// letter or digit, the longest value that matches and is whole there; then past it.
    static func plainOccurrences(of values: [[UInt16]], in units: [UInt16]) -> [(range: Range<Int>, value: [UInt16])] {
        // Its own letter-or-digit test, so a boundary slip in the automaton's is caught.
        let wordUnits = Set("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf16)
        let ordered = values.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        var found: [(range: Range<Int>, value: [UInt16])] = []
        var start = 0
        while start < units.count {
            if start == 0 || !wordUnits.contains(units[start - 1]),
               let value = ordered.first(where: { value in
                   let end = start + value.count
                   return end <= units.count && Array(units[start..<end]) == value
                       && (end == units.count || !wordUnits.contains(units[end]))
               }) {
                found.append((start..<(start + value.count), value))
                start += value.count
            } else {
                start += 1
            }
        }
        return found
    }

    /// Random value sets and texts from a small alphabet, so values share prefixes, overlap, and end inside one
    /// another; the alphabet holds word and boundary characters, a non-ASCII letter and a surrogate pair. Fixed seeds,
    /// so a failure reproduces.
    @Test(arguments: [UInt64(1), 0x5EED, 0xC0FFEE, 0xFEED_FACE])
    func automatonAgreesWithThePlainComparison(seed: UInt64) {
        var random = SplitMix64(seed: seed)
        let pieces: [[UInt16]] = ["a", "b", "1", "-", " ", ".", "é", "😀"].map { Array($0.utf16) }
        func randomUnits(_ count: Int) -> [UInt16] {
            (0..<count).flatMap { _ in pieces[Int.random(in: 0..<pieces.count, using: &random)] }
        }
        for round in 0..<600 {
            var values = (0..<Int.random(in: 1...12, using: &random)).map { _ in randomUnits(Int.random(in: 1...5, using: &random)) }
            // A suffix and a prefix of an existing value, so one value ends inside or starts another.
            if let value = values.first, value.count > 1 {
                values.append(Array(value.dropFirst()))
                values.append(Array(value.dropLast()))
            }
            var text = randomUnits(Int.random(in: 0...120, using: &random))
            // Plant some values so matches are common, not luck.
            for _ in 0..<Int.random(in: 0...6, using: &random) {
                let at = Int.random(in: 0...text.count, using: &random)
                text.insert(contentsOf: values[Int.random(in: 0..<values.count, using: &random)], at: at)
            }
            let automaton = PrivacyOccurrenceIndex(values).wholeOccurrences(in: text)
            let oracle = Self.plainOccurrences(of: values, in: text)
            let ranges = automaton.map(\.range), oracleRanges = oracle.map(\.range)
            let found = automaton.map { values[$0.value] }, oracleFound = oracle.map(\.value)
            #expect(ranges == oracleRanges, "seed \(seed) round \(round)")
            #expect(found == oracleFound, "seed \(seed) round \(round)")
            if ranges != oracleRanges { return }
        }
    }

    /// 4096 values (the bound) sharing a first character against about 100,000 characters: each finishes well
    /// inside the limit, where the plain comparison took 9 to 21 s in a debug build.
    @Test(arguments: [("a0000x ", 14_285), ("a09999 ", 14_285), ("a ", 50_000)])
    func hostileOccurrenceScanStaysInsideTheBudget(_ piece: String, _ count: Int) throws {
        let values = (0..<4096).map { Array(("a" + String(format: "%05d", $0)).utf16) }
        let index = PrivacyOccurrenceIndex(values)
        let text = Array(String(repeating: piece, count: count).utf16)
        let elapsed = ContinuousClock().measure { _ = index.wholeOccurrences(in: text) }
        #expect(elapsed < .seconds(5))
    }

    /// Values that end inside one another ("1", "1!1", "1!1!1", ...): every end in the text walks the whole chain, so
    /// the cost is the text's length times the chain. The test takes the longest chain the byte bound allows (about k²
    /// bytes for k values), longer than detection can produce (a password is capped in length), so it bounds the
    /// search alone.
    @Test func hostileSuffixChainStaysInsideTheBudget() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        var chain = 0
        while (chain + 1) * (chain + 1) <= config.context.maximumBytes { chain += 1 }
        let values = (0..<chain).map { Array((String(repeating: "1!", count: $0) + "1").utf16) }
        let index = PrivacyOccurrenceIndex(values)
        let text = Array(String(repeating: "1!", count: 50_000).utf16)
        let elapsed = ContinuousClock().measure { _ = index.wholeOccurrences(in: text) }
        #expect(elapsed < .seconds(5))
    }

    /// The whole call with known values that end inside one another (`!1!1!1`, ... as long as a password runs), none
    /// of them whole in the text, inside one kept link of about 100,000 characters: the link is searched in each
    /// of its readings and then by the second pass, and finishes inside the limit.
    @Test(arguments: ["https://example.com/?q=", "https://example.com/", "https://example.com/?q=%2D",
                      "https://example.com/#a=%21?q=%21&amp;b=1", "https://example.com/#/x?q=%21&amp;b=1"])
    func hostileChainInsideAKeptLinkStaysInsideTheBudget(_ prefix: String) throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let values = (3...(config.detection.password.maximumLength / 2)).map { String(repeating: "!1", count: $0) }
        let context = try Self.contextAtTheBound(config, values: values)
        let text = prefix + String(repeating: "1!", count: 50_000)
        let filter = try PrivacyRequestFilter(config: config)
        var result: PrivacyRequestFilter.Filtered?
        let elapsed = try ContinuousClock().measure { result = try filter.filter(texts: [text], context: context) }
        let texts = result?.texts
        // Debug builds get 10 s: this shape runs 3 to 4 s in debug alone and went past 5 s with two simulators
        // running at once. Optimized builds keep 5 s; the input stays at the longest chain detection allows.
        #if DEBUG
        let budget = Duration.seconds(10)
        #else
        let budget = Duration.seconds(5)
        #endif
        #expect(elapsed < budget)
        #expect(texts == [text])
    }

    /// One kept link of about 100,000 characters made of thousands of components (path segments, or parameters):
    /// each component is read once, so the call finishes inside the limit.
    @Test(arguments: [String(repeating: "a/", count: 50_000), "?" + String(repeating: "a=b&", count: 25_000)])
    func linkWithThousandsOfComponentsStaysInsideTheBudget(_ tail: String) throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        let text = "https://example.com/" + tail
        var result: PrivacyRequestFilter.Filtered?
        let elapsed = try ContinuousClock().measure {
            result = try filter.filter(texts: [Self.code("482193"), text], context: PrivacyFilterContext(config: config))
        }
        let kept = result?.texts.last
        #expect(elapsed < .seconds(5))
        #expect(kept == text)
    }

    /// Random texts of Markdown links and loose pieces (empty and unbalanced angle brackets, read-through characters
    /// alone or inside a destination, escapes, percent-encoding, a known value) never trap, and every offset map stays
    /// inside its filtered text and never moves backwards. Destinations draw from a few pieces, so the edge shapes come
    /// up often. Fixed seeds, so a failure reproduces.
    @Test(arguments: [UInt64(7), 0x5EED, 0xBADC0DE])
    func linkEdgesNeverTrap(seed: UInt64) throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filter = try PrivacyRequestFilter(config: config)
        var random = SplitMix64(seed: seed)
        let loose = ["[", "]", "(", ")", "<", ">", "\u{200B}", "\u{FFFD}", "https://", "mailto:", "example.com", "/", "?x=",
                     "#", "@", "482193", "%34%38", " ", "\\", "&amp;", "\u{1F600}", "a", "\n"]
        let inner = ["<", ">", "\u{200B}", "\u{00AD}", "https://example.com/a?x=", "482193", "%34", "\\", "("]
        func draw(_ pieces: [String], upTo count: Int) -> String {
            (0..<Int.random(in: 0...count, using: &random)).map { _ in pieces[Int.random(in: 0..<pieces.count, using: &random)] }.joined()
        }
        for round in 0..<1_000 {
            var text = ""
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                text += Bool.random(using: &random) ? "[" + draw(inner, upTo: 2) + "](" + draw(inner, upTo: 3) + ")" : draw(loose, upTo: 4)
            }
            let context = PrivacyFilterContext(config: config)
            let result = try filter.filter(texts: [Self.code("482193"), text], context: context)
            let filtered = try #require(result.texts.last, "seed \(seed) round \(round)")
            let map = try #require(result.offsets.last, "seed \(seed) round \(round)")
            var previous = 0
            for offset in 0...text.utf16.count {
                let moved = map.filteredOffset(offset)
                let inside = moved >= previous && moved <= filtered.utf16.count
                #expect(inside, "seed \(seed) round \(round) offset \(offset)")
                if !inside { return }
                previous = moved
            }
        }
    }

    /// A context holding `values`, each as its own original and spread value, counted once as the search counts it.
    static func contextAtTheBound(_ config: PrivacyFilterConfig, values: [String]) throws -> PrivacyFilterContext {
        let context = PrivacyFilterContext(config: config)
        try context.transaction { map in
            for (number, value) in values.enumerated() {
                let placeholder = PrivacyPlaceholder(kind: "CODE", id: String(format: "t%09d", number), site: nil)
                map.byOriginal[Array(value.utf16)] = placeholder
                map.bySpread[Array(value.utf16)] = placeholder
                map.bytes += value.utf8.count
            }
        }
        return context
    }

    /// Whole calls on about 100,000 characters with the context one entry short of its bound (room for the value a
    /// call detects): no value present, every value present (each a replacement), one value detected thousands of
    /// times, and thousands of kept links. Each finishes well inside the limit.
    @Test(arguments: [0, 1, 2, 3])
    func hostileRequestAtTheBoundStaysInsideTheBudget(_ shape: Int) throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let values = (0..<(config.context.maximumEntries - 1)).map { "a" + String(format: "%05d", $0) }
        let context = try Self.contextAtTheBound(config, values: values)
        let text: String
        switch shape {
        case 0: text = String(repeating: "a0000x ", count: 14_285)
        case 1: text = String(repeating: values.joined(separator: " ") + " ", count: 4)
        case 2: text = String(repeating: "PIN 4829 ", count: 11_111)
        // Thousands of kept links, each read, decoded and searched.
        default: text = (0..<3_000).map { "https://example.com/docs/page-\($0) " }.joined()
        }
        let filter = try PrivacyRequestFilter(config: config)
        let elapsed = try ContinuousClock().measure { _ = try filter.filter(texts: [text], context: context) }
        #expect(elapsed < .seconds(5))
    }

    /// The context one entry short of its bound with long hidden links (4095 of 6,000 characters, as written and as
    /// read, each its own after the shared start), which cost the byte bound nothing: the search is never built from
    /// them, so one call on about 100,000 characters finishes inside the limit and the count stays 0. A search built
    /// from them would hold about 24 million states.
    @Test func hostileRequestWithHeldLinksStaysInsideTheBudget() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let filler = String(repeating: "a", count: 6_000)
        let links = (0..<(config.context.maximumEntries - 1)).map { number in
            String(("https://example.com/track?token=\(number)-" + filler).prefix(6_000))
        }
        let context = PrivacyFilterContext(config: config)
        try context.transaction { map in
            for (number, link) in links.enumerated() {
                let placeholder = PrivacyPlaceholder(kind: config.siteKind, id: String(format: "t%09d", number), site: "example.com")
                map.byOriginal[Array(link.utf16)] = placeholder
                map.bySpread[Array(link.utf16)] = placeholder
            }
        }
        let text = String(repeating: "a0000x ", count: 14_285)
        let filter = try PrivacyRequestFilter(config: config)
        let elapsed = try ContinuousClock().measure { _ = try filter.filter(texts: [text], context: context) }
        #expect(elapsed < .seconds(5))
        #expect(context.snapshot.bytes == 0)
    }

    /// The byte bound filled with long values (the entry bound's count, each `maximumBytes / maximumEntries`
    /// characters long): one call on about 100,000 characters, every value planted, finishes inside the limit.
    @Test func hostileRequestAtTheByteBoundStaysInsideTheBudget() throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        var random = SplitMix64(seed: 0x5EED)
        // Letters and dots only, so no value holds a new value of its own: a value mixing letters and digits is a
        // random-looking id, and `_` or `-` lets a key prefix form (`hf_` and 16 letters, as this seed gave), either of
        // which the filter would hide as a new value, passing the bound by design. So the run measures the search over
        // known values.
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz.")
        let length = config.context.maximumBytes / config.context.maximumEntries
        let values = (0..<config.context.maximumEntries).map { _ in
            String((0..<length).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &random)] })
        }
        let context = try Self.contextAtTheBound(config, values: values)
        #expect(context.snapshot.bytes == config.context.maximumBytes)
        let text = values.prefix(100_000 / (length + 1)).joined(separator: " ")
        let filter = try PrivacyRequestFilter(config: config)
        let elapsed = try ContinuousClock().measure { _ = try filter.filter(texts: [text], context: context) }
        #expect(elapsed < .seconds(5))
    }
}

/// The highest heap-in-use reading recorded (every malloc zone's bytes in use).
final class HeapPeak: Sendable {
    private let state = Mutex<UInt64>(0)
    func record(_ value: UInt64) { state.withLock { $0 = max($0, value) } }
    var value: UInt64 { state.withLock { $0 } }

    static func inUse() -> UInt64 {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return UInt64(statistics.size_in_use)
    }
}
