/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// Each site that reads mail or a page for the agent hands its text to the round's recorder or sends a text the app
/// holds whole: `web_read` streams to a raw cap and cuts through the recorder, `email_search` aligns each snippet with
/// its own FTS row (`SearchIndex.hitColumns`), `email_read` and a recomputed reply card send the FTS body only while
/// the row is still the email.
@Suite("Privacy tool sites", .serialized, .processGlobalState)
struct PrivacyToolSitesTests {
    static var sources: PrivacyFilterConfig.ToolSources {
        get throws { try PrivacyFilterConfigTests.bundledConfig().toolSources }
    }

    /// The text after the output's `Content:` line.
    static func content(_ output: String) throws -> String {
        let range = try #require(output.range(of: "\nContent:\n"))
        return String(output[range.upperBound...])
    }

    static func filler(_ units: Int) -> String {
        String(String(repeating: "lorem ipsum ", count: units / 12 + 1).prefix(units))
    }

    // MARK: - web_read

    /// Serves pages from memory: a fixed page at once, or an endless one a chunk every millisecond until the session
    /// stops the load.
    final class WebPageStub: URLProtocol, @unchecked Sendable {
        struct Page: Sendable {
            let contentType: String
            let body: Data
            var endless = false
        }

        static let pages = Mutex<[String: Page]>([:])
        static let delivered = Mutex(0)
        static let stops = Mutex(0)
        private let stopped = Mutex(false)

        static func session() -> URLSession {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [WebPageStub.self]
            return URLSession(configuration: configuration)
        }

        /// Serves `page` and returns its address.
        static func serve(_ page: Page) -> String {
            let path = "/page-\(UUID().uuidString)"
            pages.withLock { $0[path] = page }
            return "https://example.com\(path)"
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url, let page = Self.pages.withLock({ $0[url.path] }),
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                 headerFields: ["Content-Type": page.contentType]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            guard page.endless else {
                client?.urlProtocol(self, didLoad: page.body)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            feed(page.body)
        }

        private func feed(_ chunk: Data) {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(1)) { [self] in
                guard !stopped.withLock({ $0 }) else { return }
                Self.delivered.withLock { $0 += 1 }
                client?.urlProtocol(self, didLoad: chunk)
                feed(chunk)
            }
        }

        override func stopLoading() {
            stopped.withLock { $0 = true }
            Self.stops.withLock { $0 += 1 }
        }
    }

    static func read(_ page: WebPageStub.Page) async throws -> String {
        let url = WebPageStub.serve(page)
        return try await PrivacyToolHarness.output(of: WebReadTool(session: WebPageStub.session()),
                                                   arguments: ["url": .string(url)])
    }

    @Test("A page under the raw cap is cut at exactly the text limit, with the cut note and no length line")
    func pageUnderTheCapIsCutAtTheLimit() async throws {
        let sources = try Self.sources
        let output = try await Self.read(.init(contentType: "text/plain; charset=utf-8",
                                               body: Data(Self.filler(150_000).utf8)))
        #expect(try Self.content(output).utf16.count == sources.webReadMaximumUnits)
        #expect(output.contains(sources.notes.webPageCut))
        #expect(!output.contains("Content-Length:"))
    }

    /// A value ending exactly at the text limit is sent when the page was read whole; read to the raw cap, the same
    /// text is kept back from the unread rest, so the value is not sent.
    @Test("The look-ahead applies only when the read stopped at the raw cap", arguments: [false, true])
    func lookAheadOnlyAtTheCap(atCap: Bool) async throws {
        let sources = try Self.sources
        let value = "code 482193"
        let text = Self.filler(sources.webReadMaximumUnits - value.utf16.count - 1) + " " + value
        #expect(text.utf16.count == sources.webReadMaximumUnits)
        // Empty elements the conversion turns into spaces, so the raw page passes the cap while its text does not.
        let html = "<p>" + text + "</p>" + String(repeating: "<i></i>", count: atCap ? 43_000 : 40_000)
        #expect((html.utf8.count > sources.webReadMaximumBytes) == atCap)
        let output = try await Self.read(.init(contentType: "text/html; charset=utf-8", body: Data(html.utf8)))
        let sent = try Self.content(output)
        #expect(!sent.contains("482193"))
        #expect(PrivacyToolLoopTests.placeholders(in: sent).isEmpty == atCap, "the code is sent hidden only when read whole")
        #expect(sent.hasPrefix("lorem ipsum"), "control: the page's text is sent")
        #expect(output.contains(sources.notes.webPageCut) == atCap)
        #expect(!output.contains("Content-Length:"))
    }

    /// A page whose raw cap falls inside a value or before its cue: the read text ends inside it, and nothing of the
    /// value is sent. The third page holds control characters the filter deletes after the value, so a look-ahead
    /// measured before deletion would keep the value.
    @Test("A value or its cue past the raw cap is never sent", arguments: [0, 1, 2])
    func valueAtTheCapIsNotSent(shape: Int) async throws {
        let sources = try Self.sources
        let (head, tail, fragment): (String, String, String) = switch shape {
        case 0: (" 482193 i", "s your verification code", "482193")
        case 1: (" Password: Xk7/m", "Q2p9 for the portal", "Xk7")
        default: (" 482193" + String(repeating: "\u{1}", count: 600), " is your verification code", "482193")
        }
        let read = "<p>" + Self.filler(1_008) + head
        let padding = sources.webReadMaximumBytes - read.utf8.count
        let html = String(repeating: "<i></i>", count: padding / 7) + String(repeating: " ", count: padding % 7)
            + read + tail + "</p>"
        #expect((String(repeating: "<i></i>", count: padding / 7) + String(repeating: " ", count: padding % 7) + read)
            .utf8.count == sources.webReadMaximumBytes)
        let output = try await Self.read(.init(contentType: "text/html; charset=utf-8", body: Data(html.utf8)))
        let sent = try Self.content(output)
        #expect(sent.hasPrefix("lorem ipsum"), "control: the page's text is sent")
        #expect(!sent.contains(fragment))
    }

    @Test("A page cut inside a multibyte character or a surrogate pair still returns text", arguments: [0, 1, 2])
    func pageCutInsideACharacter(shape: Int) async throws {
        let emoji = "a" + String(repeating: "\u{1F600}", count: 100_000)
        let (contentType, body, sample): (String, Data, String) = switch shape {
        case 0: ("text/plain; charset=utf-8", Data(String(repeating: "\u{6F22}", count: 140_000).utf8), "\u{6F22}")
        case 1: ("text/plain; charset=utf-8", Data(emoji.utf8), "\u{1F600}")
        default: ("text/plain; charset=utf-16le", try #require(emoji.data(using: .utf16LittleEndian)), "\u{1F600}")
        }
        #expect(body.count > (try Self.sources).webReadMaximumBytes)
        let output = try await Self.read(.init(contentType: contentType, body: body))
        #expect(!output.contains("Could not decode"))
        #expect(try Self.content(output).contains(sample))
    }

    @Test("UTF-16 pages decode in the byte order their label or byte-order mark names")
    func utf16PagesDecodeExactly() throws {
        let little = try #require("ab\u{1F600}".data(using: .utf16LittleEndian))
        let big = try #require("ab\u{1F600}".data(using: .utf16BigEndian))
        for (label, bytes) in [("utf-16le", little), ("utf-16be", big)] {
            let type = "text/plain; charset=\(label)"
            #expect(WebReadTool.decoded(bytes, contentType: type, stoppedAtCap: false) == "ab\u{1F600}", "\(label)")
            // Cut inside the surrogate pair, at an even and at an odd byte.
            #expect(WebReadTool.decoded(bytes.dropLast(2), contentType: type, stoppedAtCap: true) == "ab", "\(label)")
            #expect(WebReadTool.decoded(bytes.dropLast(1), contentType: type, stoppedAtCap: true) == "ab", "\(label)")
        }
        let type = "text/plain; charset=utf-16"
        #expect(WebReadTool.decoded(Data([0xFF, 0xFE]) + little, contentType: type, stoppedAtCap: false) == "ab\u{1F600}")
        #expect(WebReadTool.decoded(Data([0xFE, 0xFF]) + big, contentType: type, stoppedAtCap: false) == "ab\u{1F600}")
        #expect(WebReadTool.decoded(little, contentType: type, stoppedAtCap: false) == "ab\u{1F600}", "no mark: little-endian")
        #expect(WebReadTool.decoded(Data("a\u{1F600}".utf8).dropLast(1), contentType: "text/plain; charset=utf-8",
                                    stoppedAtCap: true) == "a")
    }

    @Test("An endless page stops at the raw cap and its transfer is cancelled")
    func endlessPageIsCancelled() async throws {
        let sources = try Self.sources
        WebPageStub.stops.withLock { $0 = 0 }
        let chunk = Data(Self.filler(16_384).utf8)
        let output = try await Self.read(.init(contentType: "text/plain; charset=utf-8", body: chunk, endless: true))
        #expect(try Self.content(output).utf16.count <= sources.webReadMaximumUnits)
        #expect(output.contains(sources.notes.webPageCut))
        #expect(WebPageStub.stops.withLock { $0 } >= 1, "the session stopped the load")
        let delivered = WebPageStub.delivered.withLock { $0 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(WebPageStub.delivered.withLock { $0 } == delivered, "nothing arrives after the tool returns")
    }

    /// The text a stopped read holds, 400,000 units of near-values, as one `.cut` piece with an unheld end, against a
    /// context one entry short of its bound: the filter call stays inside the time and heap budgets.
    // Code-shaped words; then the credential shapes' scans, each with no value to hide, as the context is full: an
    // address start every few characters whose password run never ends in an `@`, and key prefixes (one ignoring case)
    // whose bodies are too short.
    @Test("A hostile page read to the raw cap stays inside the budget", arguments: ["a09999 ", "a://b:", "Bearer sk-Ab9 "])
    func hostilePageStaysInsideTheBudget(piece: String) throws {
        let (config, filter) = try PrivacyCutTests.engine()
        let values = (0..<(config.context.maximumEntries - 1)).map { "a" + String(format: "%05d", $0) }
        let context = try PrivacyRequestFilterTests.contextAtTheBound(config, values: values)
        let text = String(repeating: piece, count: config.toolSources.webReadMaximumBytes / piece.utf8.count + 1)
        let piece = PrivacyRequestFilter.Piece.cut(text, limit: config.toolSources.webReadMaximumUnits, keepingEnd: false,
                                                   unheldEnd: true)
        let before = HeapPeak.inUse()
        let peak = HeapPeak()
        let sampler = Task.detached {
            while !Task.isCancelled {
                peak.record(HeapPeak.inUse())
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        // This thread's processor time, so a busy host's waits do not count (the call never leaves the thread).
        // Debug builds get 20 s: about 8 s alone, and up to 10.4 s by the clock on a loaded host (ios#1974).
        // Optimized builds keep 5 s.
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let sent = try filter.filter(parts: [.pieces([piece])], context: context).filtered.texts
        let elapsed = Duration.nanoseconds(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
        sampler.cancel()
        peak.record(HeapPeak.inUse())
        #if DEBUG
        let budget = Duration.seconds(20)
        #else
        let budget = Duration.seconds(5)
        #endif
        let grown = peak.value > before ? peak.value - before : 0
        #expect(elapsed < budget)
        #expect(grown < 64 * 1024 * 1024, "heap in use grew \(grown) bytes")
        #expect((sent.first?.utf16.count ?? .max) <= config.toolSources.webReadMaximumUnits)
    }

    /// A page as long as a read can be, made of one run a credential rule keeps measuring, is detected in linear time:
    /// a key prefix whose body runs on through every later prefix, recovery cues whose windows overlap, key headers
    /// with one end line after them all, and JSON web token starts back to back. The run becomes a value too long for
    /// the context, so this times the detector alone.
    @Test("A page of one long credential-shaped run is read in linear time", arguments: [
        ("sk-", ""),
        ("backup codes a1b2c3 ", ""),
        ("-----BEGIN " + "PRIVATE KEY-----\nAAAA\n", "-----END " + "PRIVATE KEY-----"),
        ("ey" + "Ja.", ""),
    ])
    func longCredentialRunIsLinear(piece: String, tail: String) throws {
        let config = try PrivacyFilterConfigTests.bundledConfig()
        let detector = try PrivacyDetector(config: config)
        let text = String(repeating: piece, count: config.toolSources.webReadMaximumUnits / piece.utf16.count) + tail
        var found: [PrivacyDetection] = []
        let elapsed = ContinuousClock().measure { found = detector.detect(inSentText: text) }
        #if DEBUG
        let budget = Duration.seconds(10)
        #else
        let budget = Duration.seconds(5)
        #endif
        #expect(elapsed < budget)
        #expect(!found.isEmpty)
    }

    // MARK: - email_search: the hit's own row

    static func dateMs(year: Int) throws -> Int64 {
        let date = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(timeZone: .gmt, year: year, month: 1, day: 2)))
        return Int64(date.timeIntervalSince1970 * 1000)
    }

    static func record(_ key: String, subject: String, dateMs: Int64) -> FTSHeaderRecord {
        // A message ID of its own, so a search's snippet comes from the subject or body it targets.
        FTSHeaderRecord(contentKey: ContentKey(rawValue: key), headerId: key, messageId: "mid\(abs(key.hashValue) % 100_000)", subject: subject,
                        from: "a@example.com", to: "b@example.com", dateMs: dateMs)
    }

    /// A search index of its own, in a fresh directory.
    static func withIndex(_ body: (SearchIndex, URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tool-sites-index-\(UUID().uuidString)", isDirectory: true)
        let index = SearchIndex(directoryForTesting: directory, statementTraceForTesting: { _ in })
        try await index.initialize()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(index, directory)
    }

    static func hits(_ index: SearchIndex, _ word: String) async throws -> [FTSSearchResult] {
        try await index.searchFTSOnly(ftsQuery: word, fromDateMs: nil, toDateMs: nil, limit: 50, sort: .relevance)
    }

    /// The seven columns together at the per-source size are read; one unit over is refused. The units spread across
    /// `subject` and `body`, and in the astral rows two units per character, so a count of the body alone or of code
    /// points passes the row one unit over.
    @Test("A row at the per-source size is read and one unit over is refused",
          arguments: [(false, 0), (false, 1), (true, 0), (true, 1)])
    func perSourceBoundary(astral: Bool, over: Int) async throws {
        let size = try Self.sources.excerptSourceMaximumUnits
        try await Self.withIndex { index, _ in
            let spread = astral ? String(repeating: "\u{1F600}", count: 5_000) : String(repeating: "s", count: 10_000)
            let key = "toolsites:INBOX:boundary"
            _ = try await index.indexHeaders([Self.record(key, subject: "boundaryword " + spread, dateMs: try Self.dateMs(year: 2094))])
            let hits = try await Self.hits(index, "boundaryword")
            let rowid = try #require(hits.first?.ftsRowid)
            let headers = try #require(try await index.hitColumns(hits, maxUTF16Units: .max)[rowid])
            let rest = size + over - headers.columns.reduce(0) { $0 + $1.utf16.count }
            let body = astral ? String(repeating: "\u{1F600}", count: rest / 2) + String(repeating: "b", count: rest % 2)
                : String(repeating: "b", count: rest)
            try await index.updateBody(contentKey: ContentKey(rawValue: key), body: body)
            let all = try #require(try await index.hitColumns(hits, maxUTF16Units: .max)[rowid])
            #expect(all.columns.reduce(0) { $0 + $1.utf16.count } == size + over, "control: the row's size")
            let read = try await index.hitColumns(hits, maxUTF16Units: size)
            #expect((read[rowid] != nil) == (over == 0))
        }
    }

    @Test("A hit whose row now holds another email is refused; the matching hit is read")
    func reseatedRowIsRefused() async throws {
        try await Self.withIndex { index, _ in
            let date = try Self.dateMs(year: 2094)
            _ = try await index.indexHeaders([Self.record("toolsites:INBOX:one", subject: "reseatword one", dateMs: date),
                                              Self.record("toolsites:INBOX:two", subject: "other two", dateMs: date)])
            let hit = try #require(try await Self.hits(index, "reseatword").first)
            let rowid = try #require(hit.ftsRowid)
            let reseated = FTSSearchResult(contentKey: ContentKey(rawValue: "toolsites:INBOX:two"), messageId: hit.messageId,
                                           snippet: hit.snippet, rank: hit.rank, dateMs: hit.dateMs, ftsRowid: rowid,
                                           shardYear: hit.shardYear)
            #expect(try await index.hitColumns([reseated], maxUTF16Units: 30_000).isEmpty)
            #expect(try await index.hitColumns([hit], maxUTF16Units: 30_000)[rowid]?.columns[1] == "reseatword one")
        }
    }

    @Test("A row with a NULL column is still read")
    func nullColumnIsRead() async throws {
        try await Self.withIndex { index, directory in
            _ = try await index.indexHeaders([Self.record("toolsites:INBOX:null", subject: "nullword", dateMs: try Self.dateMs(year: 2094))])
            let hits = try await Self.hits(index, "nullword")
            let rowid = try #require(hits.first?.ftsRowid)
            let queue = try DatabaseQueue(path: directory.appendingPathComponent("fts.db").path)
            try await queue.write { db in
                try db.execute(sql: "UPDATE messages_fts_2094 SET cc = NULL WHERE rowid = ?", arguments: [rowid])
            }
            try queue.close()
            #expect(try await index.hitColumns(hits, maxUTF16Units: 30_000)[rowid]?.columns[4] == "")
        }
    }

    @Test("A header-only row (no body fetched yet) is read with its header columns")
    func headerOnlyRowIsRead() async throws {
        try await Self.withIndex { index, directory in
            let key = "toolsites:INBOX:headeronly"
            _ = try await index.indexHeaders([Self.record(key, subject: "headeronlyword plan", dateMs: try Self.dateMs(year: 2094))])
            let hits = try await Self.hits(index, "headeronlyword")
            let rowid = try #require(hits.first?.ftsRowid)
            // The body sentinel of a header indexed before its body (`updateBody` ignores a blank body, so it is
            // written directly).
            let queue = try DatabaseQueue(path: directory.appendingPathComponent("fts.db").path)
            try await queue.write { db in
                try db.execute(sql: "UPDATE messages_fts_2094 SET body = ' ' WHERE rowid = ?", arguments: [rowid])
            }
            #expect(try await queue.read { db in try String.fetchOne(db, sql: "SELECT body FROM messages_fts_2094 WHERE rowid = ?", arguments: [rowid]) } == " ",
                    "control: the body is the sentinel")
            try queue.close()
            #expect(try await index.hitColumns(hits, maxUTF16Units: 30_000)[rowid]?.columns[1] == "headeronlyword plan")
        }
    }

    /// Hits in two year shards, from the keyword path and the hybrid path: each hit carries its own shard, so every
    /// hit's row is read.
    @Test("Hits in two year shards are each read, on both search paths", arguments: [false, true])
    func hitsInTwoShards(hybrid: Bool) async throws {
        try await Self.withIndex { index, _ in
            var vector = [Float](repeating: 0, count: SearchConfig.embeddingDims)
            vector[1] = 1
            for year in [2094, 2095] {
                let key = "toolsites:INBOX:shard\(year)"
                _ = try await index.indexHeaders([Self.record(key, subject: "shardword \(year)", dateMs: try Self.dateMs(year: year))])
                try await index.storeEmbedding(contentKey: ContentKey(rawValue: key), embedding: vector)
            }
            let hits = hybrid
                ? try await index.hybridSearch(ftsQuery: "shardword", queryEmbedding: vector, fromDateMs: nil, toDateMs: nil,
                                               limit: 10, folderIds: nil, sort: .relevance)
                : try await Self.hits(index, "shardword")
            #expect(Set(hits.compactMap(\.shardYear)) == [2094, 2095])
            let read = try await index.hitColumns(hits, maxUTF16Units: 30_000)
            let subjects = Set(hits.compactMap { $0.ftsRowid.flatMap { read[$0]?.columns[1] } })
            #expect(subjects == ["shardword 2094", "shardword 2095"])
        }
    }

    // MARK: - No recorder

    @Test("A tool that cuts or excerpts text, run with no recorder, throws and writes nothing", arguments: [0, 1, 2])
    func recordingToolNeedsItsRecorder(tool: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: directory.appendingPathComponent("test.sqlite").path)
        defer { TestDatabaseTeardown.retire(pool: pool, directory: directory) }
        _ = try AppDatabase(dbPool: pool)
        let context = ToolContext(db: pool, translator: MockChatIdTranslator())
        let (recording, arguments): (any AgentTool, [String: JSONValue]) = switch tool {
        case 0: (EmailSearchTool(context: context), ["query": .string("anything")])
        case 1: (MemorySearchTool(context: context), [:])
        default: (WebReadTool(session: WebPageStub.session()),
                  ["url": .string(WebPageStub.serve(.init(contentType: "text/plain", body: Data("page".utf8))))])
        }
        await #expect(throws: PrivacyFilterError.noRecorder) { try await recording.execute(arguments: arguments) }
        await #expect(throws: PrivacyFilterError.noRecorder) {
            try await recording.execute(arguments: arguments, invocation: .noninteractive)
        }
    }

    // MARK: - email_search through the tool

    /// Indexes `records` (with a body each) into the shared index, runs `body` with a tool reading headers from a
    /// database that holds their emails, then removes them.
    static func withSearch(_ records: [(FTSHeaderRecord, String)], _ body: (EmailSearchTool) async throws -> Void) async throws {
        let keys = records.map(\.0.contentKey)
        defer { Task { try? await SearchIndex.shared.removeMessages(contentKeys: keys) } }
        _ = try await SearchIndex.shared.indexHeaders(records.map(\.0))
        for (record, text) in records { try await SearchIndex.shared.updateBody(contentKey: record.contentKey, body: text) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: directory.appendingPathComponent("test.sqlite").path)
        defer { TestDatabaseTeardown.retire(pool: pool, directory: directory) }
        _ = try AppDatabase(dbPool: pool)
        try await SearchHitEmails.store(records.map(\.0), in: pool)
        try await body(EmailSearchTool(context: ToolContext(db: pool, translator: MockChatIdTranslator())))
    }

    static func snippetLines(_ output: String) throws -> [String] {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        let results = try #require(object["results"] as? String)
        return results.components(separatedBy: "\n").filter { $0.hasPrefix("search snippet: ") }
    }

    /// The snippet's window holds the code but not its cue: aligned with the row, the code is not sent; with no cue
    /// in the email the same digits are sent.
    @Test("A search snippet whose window left out its code's cue does not send the code", arguments: [true, false])
    func searchSnippetKeepsACueOutsideItsWindow(cued: Bool) async throws {
        // Letters only: the marker is the token after the code, and a token of letters and digits there is read as
        // part of the candidate.
        let marker = "toolsitescue" + String(UUID().uuidString.lowercased().filter(\.isLetter).prefix(6))
        let lead = cued ? "Your verification code is:" : "Your shopping list is:"
        let key = "toolsites:INBOX:\(marker)"
        let record = Self.record(key, subject: "Weekly notes", dateMs: try Self.dateMs(year: 2093))
        try await Self.withSearch([(record, "\(lead) a b c d e f g h i j k l m n o p q r s t 482193 \(marker)")]) { tool in
            let output = try await PrivacyToolHarness.output(of: tool, arguments: ["query": .string(marker)])
            let lines = try Self.snippetLines(output)
            #expect(lines.count == 1 && lines.first?.contains(marker) == true, "control: the hit's snippet is sent: \(lines)")
            #expect(output.contains("482193") == !cued)
        }
    }

    @Test("An over-size hit is sent the note; the page's other hit sends its snippet")
    func overSizeHitIsWithheld() async throws {
        let sources = try Self.sources
        let marker = "toolsitessize" + String(UUID().uuidString.lowercased().filter(\.isLetter).prefix(6))
        let date = try Self.dateMs(year: 2093)
        let small = Self.record("toolsites:INBOX:\(marker)-small", subject: "\(marker) small", dateMs: date)
        let large = Self.record("toolsites:INBOX:\(marker)-large", subject: "\(marker) large", dateMs: date + 1)
        let long = String(repeating: "b", count: sources.excerptSourceMaximumUnits)
        try await Self.withSearch([(small, "short body"), (large, long)]) { tool in
            let lines = try Self.snippetLines(try await PrivacyToolHarness.output(of: tool, arguments: ["query": .string(marker)]))
            #expect(lines.count == 2)
            #expect(lines.filter { $0 == "search snippet: " + sources.notes.excerptWithheld }.count == 1, "\(lines)")
            #expect(lines.contains { $0.contains("\(marker) small") }, "\(lines)")
        }
    }

    /// A date-range search (no words to match) returns hits with no snippet: each has no snippet line and records
    /// nothing, where a keyword search of the same rows sends theirs.
    @Test("A hit with no snippet has no snippet line and records nothing; a keyword search of the same rows sends them")
    func hitWithNoSnippetHasNoLine() async throws {
        let marker = "toolsitesbare" + String(UUID().uuidString.lowercased().filter(\.isLetter).prefix(6))
        // A year no other test here uses, so the date range holds only these rows.
        let date = try Self.dateMs(year: 2087)
        let first = Self.record("toolsites:INBOX:\(marker)-1", subject: "\(marker) first", dateMs: date)
        let second = Self.record("toolsites:INBOX:\(marker)-2", subject: "\(marker) second", dateMs: date + 1)
        try await Self.withSearch([(first, "first body"), (second, "second body")]) { tool in
            let ranged = try await PrivacyToolHarness.output(of: tool, arguments: [
                "query": .string("*"), "from_date": .string("2087-01-01"), "to_date": .string("2087-01-03"),
            ])
            let results = try #require(try JSONSerialization.jsonObject(with: Data(ranged.utf8)) as? [String: Any])["results"] as? String
            #expect(results?.components(separatedBy: "\n").filter { $0.hasPrefix("unique_id: ") }.count == 2,
                    "control: the date range finds both rows: \(ranged)")
            #expect(try Self.snippetLines(ranged).isEmpty, "no snippet line, not even the withheld note: \(ranged)")

            let keyword = try Self.snippetLines(try await PrivacyToolHarness.output(of: tool, arguments: ["query": .string(marker)]))
            #expect(keyword.count == 2 && keyword.allSatisfy { $0.contains(marker) }, "control: a keyword search sends both snippets: \(keyword)")
        }
    }

    // MARK: - email_read and the reply card's recompute

    @Test("email_read with no body held sends the stored snippet through the filter")
    func emailReadSnippetIsFiltered() async throws {
        let db = try TestDatabase.make()
        let translator = MockChatIdTranslator()
        try TestDatabase.insertAccount(db)
        try TestDatabase.insertFolder(db)
        let header = try TestDatabase.insertMessageHeader(db, messageId: "toolsites-snippet", subject: "Sign in",
                                                          snippet: "Your verification code is 482193")
        await translator.seed(header.id, as: 7)
        let output = try await PrivacyToolHarness.output(of: EmailReadTool(context: ToolContext(db: db, translator: translator)),
                                                         arguments: ["unique_id": .int(7)])
        #expect(output.contains("Your verification code is"), "control: the snippet is sent")
        #expect(!output.contains("482193"))
    }

    /// An email with no `MessageBody` and an FTS body, whose row is still the email (a stable-id account) or cannot be
    /// shown to be (an IMAP row with no Message-ID and no observed numbering).
    static func withIndexedEmail(provider: AccountProvider, indexed: Bool = true,
                                 _ body: (MessageHeader, Account, DatabasePool) async throws -> Void) async throws {
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: directory)
        }
        let accountId = "toolsites-\(UUID().uuidString.prefix(8).lowercased())"
        let account = try FolderEpochTestFixture.makeAccount(id: accountId, provider: provider, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "INBOX", role: .inbox, pool: pool)
        let header = MessageHeader(messageId: "indexed", subject: "Details", from: "Sender", fromAddress: "sender@example.com",
                                   to: "recipient@example.com", date: Date(), snippet: "Stored preview line",
                                   folderId: "\(accountId):INBOX", accountId: accountId, folderPath: "INBOX", isInInbox: true)
        try await pool.write { db in try header.insert(db) }
        let key = ContentKey(rawValue: header.id)
        defer { Task { try? await SearchIndex.shared.removeMessages(contentKeys: [key]) } }
        _ = try await SearchIndex.shared.indexHeaders([FTSHeaderRecord(contentKey: key, headerId: header.id,
            messageId: header.messageId, subject: header.subject, from: header.fromAddress, to: header.to,
            dateMs: Int64(header.date.timeIntervalSince1970 * 1000))])
        if indexed { try await SearchIndex.shared.updateBody(contentKey: key, body: "The indexed body text, whole.") }
        try await body(header, account, pool)
    }

    @Test("email_read sends the FTS body only while the row is still the email", arguments: [AccountProvider.gmail, .imap])
    func emailReadChecksTheRowAfterTheFTSRead(provider: AccountProvider) async throws {
        try await Self.withIndexedEmail(provider: provider) { header, _, pool in
            let translator = MockChatIdTranslator()
            await translator.seed(header.id, as: 9)
            let output = try await PrivacyToolHarness.output(of: EmailReadTool(context: ToolContext(db: pool, translator: translator)),
                                                             arguments: ["unique_id": .int(9)])
            #expect(output.contains("The indexed body text, whole.") == (provider == .gmail))
            #expect(output.contains("Stored preview line") == (provider == .imap))
        }
    }

    /// The row is checked again only after the FTS body is in hand, in both sites: a check before the read, or none,
    /// lets an email seated at the address during the read lend its body. The interleaving cannot be staged without a
    /// seam in the search actor, so the order is fenced in the code (comments blanked, whitespace folded).
    @Test("The FTS body is used only when the row is checked again after its read, in email_read and the reply card")
    func rowIsCheckedAfterTheFTSRead() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func code(_ path: String) throws -> String {
            let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            return String(FixedDateFormatFenceTests.codeOnly(text, keepStrings: true)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let read = try code("TabMail/Services/AI/Tools/EmailReadTool.swift")
        let compose = try code("TabMail/Views/Compose/ComposeView.swift")
        let readArm = "guard let indexed = try? await SearchIndex.shared.bodyText(contentKey: ContentKey(rawValue: header.id)), !indexed.isEmpty, "
            + "(try? await ctx.db.read({ db in try AIWriteTarget.stillHolds(header, db: db) })) == true else { return (page, nil) } return (page, indexed)"
        let composeArm = "} else if let ftsBody = try? await SearchIndex.shared.bodyText(contentKey: ContentKey(rawValue: reply.id)), !ftsBody.isEmpty, "
            + "(try? await dbPool.read({ db in try AIWriteTarget.stillHolds(reply, db: db) })) == true { bodyText = ftsBody }"
        #expect(read.components(separatedBy: readArm).count == 2, "email_read checks the row after its FTS read")
        #expect(compose.components(separatedBy: composeArm).count == 2, "the reply card's recompute checks the row after its FTS read")
        #expect(read.components(separatedBy: "SearchIndex.shared.bodyText(").count == 2, "control: email_read has one FTS read")
        #expect(compose.components(separatedBy: "SearchIndex.shared.bodyText(").count == 2, "control: the compose view has one FTS read")
    }

    @Test("A recomputed reply card sends the FTS body when no MessageBody is held", arguments: [true, false])
    func recomputedReplySendsTheFTSBody(indexed: Bool) async throws {
        try await AITestSetting.with(aiOff: false) {
            try await Self.withIndexedEmail(provider: .gmail, indexed: indexed) { header, account, _ in
                let http = FakeHTTP.Scenario()
                defer { http.close() }
                http.register(path: "/", method: "POST", response: .status(500))
                let service = AIService(backendClient: BackendClient(llmSession: http.session, isAIOff: { false }),
                                        peerProbe: { _ in nil })
                _ = await ComposeView.recomputedReply(for: header, account: account, kbText: "", compositionPrompt: "",
                                                      aiService: service, dbPool: AppDatabase.dbPool)
                let sent = http.recordedCalls().compactMap { $0.body.flatMap { String(data: $0, encoding: .utf8) } }
                #expect(!sent.isEmpty, "control: the reply request went out")
                #expect(sent.contains { $0.contains("The indexed body text, whole.") } == indexed)
                #expect(sent.contains { $0.contains("Stored preview line") } == !indexed)
            }
        }
    }
}
