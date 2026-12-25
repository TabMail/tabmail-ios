/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB
import Synchronization
import Testing
@testable import TabMail

/// ADR-IOS-114 (amendment 2026-12-05): a chat bubble's attachment chips, its "+N" and its invite
/// card are kept on the email's header row (`messageHeader.chatExtrasJSON`, `ChatExtras`), so a
/// cleanup of the cached body never takes them.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. After each cleanup that deletes a cached body (the stale-body evict, the storage prune, the
///     attachment budget's drop, "Delete All Email Attachments"), the chat still shows the email's
///     chips, "+N" and invite card, and a chip still names the section its tap downloads.
///  2. The body writers store the value, and it always describes the STORED body: a writer
///     writes it only when its own body write lands (a replace, or an insert that changed a row),
///     so an insert a kept body ignores, and the extension's body dropped for unresolved images,
///     leave the stored value as it is.
///  3. A header whose value is not computed (NULL: a body cached before v119) is shown from its
///     cached body as before; a computed value with nothing to show (`{}`) never reads the body.
///  4. Every carry of a body across a header's drop and re-insert carries the value with it
///     (`BodyCarry`), also after a cleanup took the body: the re-key here and the duplicate merge;
///     the change apply's, the listing's placeholder and the pre-sync reclaim's carries are pinned
///     beside their own fixtures (`ChangeApplyTests`, `PlaceholderCopyRekeyTests`,
///     `RFC822IdentityMergeGuardTests`).
///     A placeholder whose body is left behind still gives its value (#2049).
///  5. A whole-record write of a header copy read before the value was stored never clears it.
///  6. Add to Calendar reads the calendar file from the cached body, and fetches the body again
///     only when a cleanup took it.
///  7. An all-day invite shows its own calendar days in every time zone; the people line says how
///     many names it leaves out.
///
/// `.processGlobalState`: the tests swap `AppDatabase.shared` and the asset store's environment.
@Suite("Chat extras on the header", .serialized, .processGlobalState)
struct ChatExtrasTests {

    static let accountId = "acc1"

    static let ics = """
        BEGIN:VCALENDAR
        VERSION:2.0
        METHOD:REQUEST
        BEGIN:VEVENT
        SUMMARY:Planning
        DTSTART:20990105T170000Z
        DTEND:20990105T180000Z
        ORGANIZER;CN=Alex Doe:mailto:alex@example.com
        ATTENDEE;CN=Bo Lee:mailto:bo@example.com
        ATTENDEE:mailto:cy@example.com
        END:VEVENT
        END:VCALENDAR
        """

    /// An invite's calendar file, three files and a file inside an attached email: two chips
    /// (agenda, notes), "+1" (slides), and the card standing for the calendar file.
    static let attachments = [
        AttachmentInfo(filename: "invite.ics", contentType: "text/calendar; method=REQUEST", section: "2", size: 10, encoding: nil),
        AttachmentInfo(filename: "agenda.pdf", contentType: "application/pdf", section: "3", size: 20, encoding: "base64"),
        AttachmentInfo(filename: "notes.pdf", contentType: "application/pdf", section: "4", size: 30, encoding: "base64"),
        AttachmentInfo(filename: "inner.png", contentType: "image/png", section: "5.2", size: 10, encoding: nil, parentEmlSection: "5"),
        AttachmentInfo(filename: "slides.pdf", contentType: "application/pdf", section: "6", size: 40, encoding: "base64"),
    ]

    static func attachmentsJSON(_ list: [AttachmentInfo] = attachments) -> String {
        String(decoding: (try? JSONEncoder().encode(list)) ?? Data(), as: UTF8.self)
    }

    static func header(_ uid: String, folder: String = "INBOX", date: Date = Date()) -> MessageHeader {
        MessageHeader(
            messageId: uid, subject: "Plans", from: "Alex", fromAddress: "alex@example.com",
            to: "acc1@example.com", date: date, snippet: "snippet",
            folderId: MessageIdentity.folderId(accountId: accountId, folderPath: folder),
            accountId: accountId, folderPath: folder, isInInbox: folder == "INBOX")
    }

    /// A migrated app database with one account, an INBOX and an Archive.
    static func makeDB(trace: (@Sendable (String) -> Void)? = nil) throws -> (pool: DatabasePool, dir: URL, previous: AppDatabase?) {
        let made = try FolderEpochTestFixture.makeAppDB(trace: trace)
        _ = try FolderEpochTestFixture.makeAccount(id: accountId, provider: .imap, pool: made.pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "INBOX", role: .inbox, pool: made.pool)
        try FolderEpochTestFixture.insertFolder(accountId: accountId, path: "Archive", role: .archive, pool: made.pool)
        return made
    }

    /// A cached body with the fixture's attachments and calendar file, and its header's value as
    /// the body writers store it, in one write.
    static func insertBodyAndExtras(_ db: Database, headerId: String, fetchedAt: Date = Date()) throws {
        try db.execute(
            sql: "INSERT INTO messageBody (id, htmlContent, attachmentsJSON, fetchedAt, icsText) VALUES (?, ?, ?, ?, ?)",
            arguments: [headerId, "<p>Plans</p>", attachmentsJSON(), fetchedAt, ics])
        try ChatExtras.write(db, headerId: headerId, extras: ChatExtras.make(attachments: attachments, icsText: ics))
    }

    /// The body fetch of `email` as the body queues run it.
    static func fetch(
        _ email: MessageHeader, html: String, attachments: [AttachmentInfo] = attachments, icsText: String? = ics,
        plainText: String? = "Plans", hasAttachments: Bool = true, hasUnresolvedICS: Bool = false,
        replace: Bool = false
    ) async -> BodyFetchProcessor.Result {
        var body = MessageBody.create(contentKey: ContentKey(rawValue: email.id), htmlBody: html)
        body.attachmentsJSON = attachmentsJSON(attachments)
        body.icsText = icsText
        let (result, _) = await BodyFetchProcessor.process(fetchResult: .init(
            item: .init(headerId: email.id, accountId: email.accountId, folderPath: email.folderPath,
                        messageId: email.messageId, isInInbox: email.isInInbox),
            renderedBody: body, plainText: plainText, hasAttachments: hasAttachments,
            hasUnresolvedICS: hasUnresolvedICS, fetchedRfc822MessageId: nil),
            enableAI: false, replaceExistingBody: replace)
        return result
    }

    static func bodyHTML(_ pool: DatabasePool, _ id: String) throws -> String? {
        try pool.read { db in try MessageBody.fetchOne(db, key: ContentKey(rawValue: id))?.htmlContent }
    }

    /// The extension's staged copy of the email "m-1" in the INBOX of `accountId`.
    static func staged(attachments: [AttachmentInfo], icsText: String?, hasUnresolvedCIDs: Bool) -> NSEDataBridge.StagedMessage {
        NSEDataBridge.StagedMessage(
            id: "acc1:m-1", accountId: accountId, accountEmail: "acc1@example.com", provider: "imap",
            messageId: "m-1", rfc822MessageId: "staged@example.com", threadId: nil, folderPath: "INBOX",
            subject: "Plans", senderName: "Alex", senderEmail: "alex@example.com", snippet: "snippet",
            date: Date().addingTimeInterval(-3600).timeIntervalSince1970,
            to: "acc1@example.com", cc: "", bcc: "", replyTo: nil, inReplyTo: nil, references: [],
            isRead: false, isFlagged: false, hasAttachments: true, isReplied: false, isForwarded: false,
            providerLabels: [],
            summaryBlurb: nil, summaryTodos: nil, actionTag: nil,
            reminderDate: nil, reminderTime: nil, reminderContent: nil,
            processedAt: Date().timeIntervalSince1970, aiCompleted: false, notified: false,
            htmlContent: "<p>Plans</p>", textContent: "Plans", attachmentsJSON: attachmentsJSON(attachments),
            icsText: icsText, hasUnresolvedCIDs: hasUnresolvedCIDs)
    }

    /// The chat of `header` after a cleanup takes its cached body: what it shows comes from the
    /// stored value alone.
    static func extrasAfterCleanup(_ pool: DatabasePool, _ header: MessageHeader) async throws -> ChatMemberExtras? {
        let id = header.id
        try await pool.write { db in try db.execute(sql: "DELETE FROM messageBody WHERE id = ?", arguments: [id]) }
        let context = await ChatThreadContext.load(members: [header], pool: PrioritizedDatabase(pool: pool))
        return context.extras[id]
    }

    static func bodyExists(_ pool: DatabasePool, _ id: String) throws -> Bool {
        try pool.read { db in try MessageBody.filter(Column("id") == id).fetchCount(db) > 0 }
    }

    static func storedValue(_ pool: DatabasePool, _ id: String) throws -> String? {
        try pool.read { db in try ChatExtras.storedValue(db, headerId: id) }
    }

    /// What the chat shows for the fixture's email.
    static func expectFixtureExtras(_ extras: ChatMemberExtras?, _ when: String) {
        #expect(extras?.attachmentNames == ["agenda.pdf", "notes.pdf"], "\(when): the chips")
        #expect(extras?.attachments.map(\.section) == ["3", "4"], "\(when): the sections a chip tap downloads")
        #expect(extras?.attachments.map(\.encoding) == ["base64", "base64"], "\(when): the encodings a chip tap decodes")
        #expect(extras?.moreAttachments == 1, "\(when): +1 for slides.pdf")
        #expect(extras?.invite?.title == "Planning", "\(when): the invite card")
        #expect(extras?.invite?.people == ["Alex Doe", "Bo Lee", "cy@example.com"], "\(when): the invite's people")
    }

    // MARK: - The value

    @Test("The value holds the first chips, the count of the rest and the invite; nothing to show is {}")
    func theValue() throws {
        let extras = ChatExtras.make(attachments: Self.attachments, icsText: Self.ics)
        #expect(extras.chips?.map(\.filename) == ["agenda.pdf", "notes.pdf"])
        #expect(extras.chips?.count == ChatViewLayout.attachmentChipCount)
        #expect(extras.moreAttachments == 1)
        #expect(extras.invite?.title == "Planning")
        #expect(extras.invite?.isAllDay == false)
        #expect(extras.invite?.end != nil)
        let decoded = try #require(ChatExtras.decoded(extras.encoded))
        #expect(decoded == extras, "the stored text reads back the same")
        #expect(!extras.encoded.contains("BEGIN:VCALENDAR"), "never the calendar file itself")

        // A cancel is no card, so its calendar file is a chip.
        let cancel = Self.ics.replacingOccurrences(of: "METHOD:REQUEST", with: "METHOD:CANCEL")
        let cancelled = ChatExtras.make(attachments: Self.attachments, icsText: cancel)
        #expect(cancelled.invite == nil)
        #expect(cancelled.chips?.map(\.filename) == ["invite.ics", "agenda.pdf"])
        #expect(cancelled.moreAttachments == 2)

        let empty = ChatExtras.make(attachments: [], icsText: nil)
        #expect(empty.isEmpty)
        #expect(empty.encoded == "{}")
        #expect(ChatExtras.make(attachmentsJSON: nil, icsText: nil).encoded == "{}")
        #expect(ChatExtras.decoded("not json") == nil)
    }

    @Test("An invite names at most inviteNameCount people, the organizer first, each once")
    func inviteNames() throws {
        let attendees = (1...(ChatViewLayout.inviteNameCount + 3))
            .map { "ATTENDEE;CN=Person \($0):mailto:p\($0)@example.com" }
            .joined(separator: "\n")
        let ics = Self.ics.replacingOccurrences(
            of: "ATTENDEE;CN=Bo Lee:mailto:bo@example.com",
            with: "ATTENDEE;CN=Alex Doe:mailto:alex@example.com\n" + attendees)
        let invite = try #require(ChatInvite.from(icsText: ics))
        #expect(invite.people.count == ChatViewLayout.inviteNameCount)
        #expect(invite.people.first == "Alex Doe")
        #expect(invite.people.filter { $0 == "Alex Doe" }.count == 1, "the organizer listed again as an attendee shows once")
        // Alex Doe, Person 1 to Person inviteNameCount+3, cy@example.com: five past the cap.
        #expect(invite.morePeople == 5, "the names left out are counted")
        #expect(invite.peopleLine.hasSuffix(" and 5 more"), "and said: \(invite.peopleLine)")
        let decoded = ChatExtras.decoded(ChatExtras.make(attachments: [], icsText: ics).encoded)?.invite
        #expect(decoded == invite, "the count is stored")

        let short = try #require(ChatInvite.from(icsText: Self.ics))
        #expect(short.morePeople == nil)
        #expect(short.peopleLine == "Alex Doe, Bo Lee, cy@example.com")
    }

    @Test("An all-day invite shows its own calendar days in every time zone; a timed one its instants")
    func allDayInviteKeepsItsDays() throws {
        let allDay = Self.ics
            .replacingOccurrences(of: "DTSTART:20990105T170000Z", with: "DTSTART;VALUE=DATE:20991210")
            .replacingOccurrences(of: "DTEND:20990105T180000Z", with: "DTEND;VALUE=DATE:20991211")
        let parsed = try #require(ChatInvite.from(icsText: allDay))
        #expect(parsed.isAllDay)
        #expect(parsed.startDay == "2099-12-10")
        #expect(parsed.endDay == "2099-12-11")
        #expect(parsed.start == nil && parsed.end == nil, "no instant read at one zone's midnight")
        // As stored and read back on a later day, wherever the phone then is.
        let invite = try #require(ChatExtras.decoded(ChatExtras.make(attachments: [], icsText: allDay).encoded)?.invite)
        #expect(invite == parsed)
        for identifier in ["Asia/Tokyo", "America/New_York", "Pacific/Kiritimati", "Pacific/Pago_Pago"] {
            let zone = try #require(TimeZone(identifier: identifier))
            let times = try #require(invite.shownTimes(in: zone))
            let day = FixedDateFormat.formatter(ChatInvite.dayFormat, timeZone: zone)
            #expect(day.string(from: times.start) == "2099-12-10", "\(identifier): the first day")
            #expect(day.string(from: times.end) == "2099-12-11", "\(identifier): the end day")
        }

        let timed = try #require(ChatExtras.decoded(ChatExtras.make(attachments: [], icsText: Self.ics).encoded)?.invite)
        #expect(!timed.isAllDay)
        let expectedStart = try #require(ISO8601DateFormatter().date(from: "2099-01-05T17:00:00Z"))
        let expectedEnd = try #require(ISO8601DateFormatter().date(from: "2099-01-05T18:00:00Z"))
        for identifier in ["Asia/Tokyo", "America/New_York"] {
            let zone = try #require(TimeZone(identifier: identifier))
            let times = try #require(timed.shownTimes(in: zone))
            #expect(times.start == expectedStart && times.end == expectedEnd, "\(identifier): the same instants")
        }
    }

    // MARK: - 1. Every cleanup of the body

    enum Cleanup: String, CaseIterable, Sendable {
        case staleEvict, storagePrune, attachmentBudgetDrop, deleteAllAttachments
    }

    @Test("The chips, +N and invite card stay after each cleanup takes the cached body", arguments: Cleanup.allCases)
    func extrasSurviveEachCleanup(_ cleanup: Cleanup) async throws {
        let (pool, dir, previous) = try Self.makeDB()
        let assets = FileManager.default.temporaryDirectory.appendingPathComponent("chat-extras-assets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        BodyAssetStore._setTestEnvironment(containerURL: assets, queue: try BodyAssetStore._makeTestQueue())
        defer {
            BodyAssetStore._resetForTesting()
            try? FileManager.default.removeItem(at: assets)
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        // The email is in the Archive behind the folder's newest bodyCacheRecentPerFolder, with a
        // body cached before the stale cutoff: every cleanup may take it.
        let email = Self.header("1", folder: "Archive", date: Date().addingTimeInterval(-30 * 86_400))
        let stale = Date().addingTimeInterval(-Double(SyncConfig.bodyCacheTTLHours + 1) * 3600)
        try await pool.write { db in
            for index in 0..<SyncConfig.bodyCacheRecentPerFolder {
                try Self.header(String(1_000 + index), folder: "Archive",
                                date: Date().addingTimeInterval(-Double(index) * 60)).insert(db)
            }
            try email.insert(db)
            try Self.insertBodyAndExtras(db, headerId: email.id, fetchedAt: stale)
            try SyncEngine.createDeferredIndexes(db)
        }
        let database = PrioritizedDatabase(pool: pool)
        let before = await ChatThreadContext.load(members: [email], pool: database)
        Self.expectFixtureExtras(before.extras[email.id], "control, before the cleanup")

        switch cleanup {
        case .staleEvict:
            await SyncEngine.runEvictStaleBodies(dbPool: database, undoProtectedBodyIds: [], afterEachPage: {})
        case .storagePrune:
            _ = await SyncEngine.pruneBodies(
                dbPool: database, folders: [SyncEngine.PruneFolder(id: email.folderId, mode: .uid)], floor: 0,
                chunkSize: SyncConfig.pruneChunkSize, aboveTarget: { true }, afterEachBatch: {})
        case .attachmentBudgetDrop:
            _ = await BodyAssetMaintenance.dropMessage(contentKey: ContentKey(rawValue: email.id), inlineCount: 1)
        case .deleteAllAttachments:
            let pixel = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            let written = BodyAssetStore.writeInlineImage(
                contentKey: ContentKey(rawValue: email.id), contentId: "cid-1", contentType: "image/png", data: pixel)
            #expect(written != nil, "setup: the email has an inline image")
            await BodyAssetMaintenance.wipeAll(kind: .inlineImage)
        }

        let bodyLeft = try Self.bodyExists(pool, email.id)
        #expect(!bodyLeft, "\(cleanup): the cleanup took the cached body")
        let after = await ChatThreadContext.load(members: [email], pool: database)
        Self.expectFixtureExtras(after.extras[email.id], "\(cleanup), after the cleanup")
    }

    // MARK: - 2. The writers

    @Test("The body fetch stores the value on the header with the body")
    func theBodyFetchStoresTheValue() async throws {
        let (pool, dir, previous) = try Self.makeDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let email = Self.header("1")
        try await pool.write { try email.insert($0) }
        #expect(try Self.storedValue(pool, email.id) == nil, "setup: not computed before the body")

        var body = MessageBody.create(contentKey: ContentKey(rawValue: email.id), htmlBody: "<p>Plans</p>")
        body.attachmentsJSON = Self.attachmentsJSON()
        body.icsText = Self.ics
        let (result, _) = await BodyFetchProcessor.process(fetchResult: .init(
            item: .init(headerId: email.id, accountId: email.accountId, folderPath: email.folderPath,
                        messageId: email.messageId, isInInbox: true),
            renderedBody: body, plainText: "Plans", hasAttachments: true, hasUnresolvedICS: false,
            fetchedRfc822MessageId: nil), enableAI: false)
        guard case .success = result else {
            Issue.record("the body fetch did not store the body: \(result)")
            return
        }

        let stored = try #require(try Self.storedValue(pool, email.id))
        #expect(ChatExtras.decoded(stored) == ChatExtras.make(attachments: Self.attachments, icsText: Self.ics))
        // Then a cleanup takes the body: the chat still shows everything.
        try await pool.write { db in try db.execute(sql: "DELETE FROM messageBody WHERE id = ?", arguments: [email.id]) }
        let context = await ChatThreadContext.load(members: [email], pool: PrioritizedDatabase(pool: pool))
        Self.expectFixtureExtras(context.extras[email.id], "after the body fetch and a cleanup")
    }

    @Test("The body fetch of an email with nothing to show stores {}")
    func theBodyFetchStoresEmpty() async throws {
        let (pool, dir, previous) = try Self.makeDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let email = Self.header("1")
        try await pool.write { try email.insert($0) }
        let (result, _) = await BodyFetchProcessor.process(fetchResult: .init(
            item: .init(headerId: email.id, accountId: email.accountId, folderPath: email.folderPath,
                        messageId: email.messageId, isInInbox: true),
            renderedBody: MessageBody.create(contentKey: ContentKey(rawValue: email.id), htmlBody: "<p>Hi</p>"),
            plainText: "Hi", hasAttachments: false, hasUnresolvedICS: false,
            fetchedRfc822MessageId: nil), enableAI: false)
        guard case .success = result else {
            Issue.record("the body fetch did not store the body: \(result)")
            return
        }
        #expect(try Self.storedValue(pool, email.id) == "{}")
    }

    @Test("The notification extension's merge stores the value on the header it inserts")
    func theExtensionMergeStoresTheValue() throws {
        let db = try TestDatabase.make()
        try TestDatabase.insertAccount(db, id: Self.accountId, email: "acc1@example.com")
        try TestDatabase.insertFolder(db, name: "INBOX", path: "INBOX", role: .inbox, accountId: Self.accountId)
        let staged = Self.staged(attachments: Self.attachments, icsText: Self.ics, hasUnresolvedCIDs: false)
        var fts: [NSEDataBridge.NSEFTSBodyItem] = []
        try db.write { conn in _ = try NSEDataBridge.insertNewHeaderFromStaging(staged, db: conn, ftsBatch: &fts) }
        let id = MessageIdentity.headerId(accountId: Self.accountId, folderPath: "INBOX", messageId: "m-1")
        let stored = try #require(try db.read { try ChatExtras.storedValue($0, headerId: id) })
        #expect(ChatExtras.decoded(stored) == ChatExtras.make(attachments: Self.attachments, icsText: Self.ics))
    }

    @Test("A body fetch confirmed empty stores the value of the body it writes: its attachment list, or {}",
          arguments: [true, false])
    func theConfirmedEmptyFetchStoresTheValue(withAttachments: Bool) async throws {
        let (pool, dir, previous) = try Self.makeDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let email = Self.header("1")
        let emailId = email.id
        try await pool.write { db in
            try email.insert(db)
            // Two misses already: this fetch confirms the email empty.
            try db.execute(sql: "UPDATE messageHeader SET emptyFetchCount = 2 WHERE id = ?", arguments: [emailId])
        }
        // An invite whose calendar part never resolved keeps its attachment list; an empty
        // email has none.
        let listed = withAttachments ? Self.attachments : []
        let result = await Self.fetch(
            email, html: "", attachments: listed, icsText: nil, plainText: nil,
            hasAttachments: withAttachments, hasUnresolvedICS: withAttachments)
        guard case .confirmedEmpty = result else {
            Issue.record("setup: the fetch did not confirm the email empty: \(result)")
            return
        }

        let expected = ChatExtras.make(attachments: listed, icsText: nil)
        let stored = try #require(try Self.storedValue(pool, emailId))
        #expect(ChatExtras.decoded(stored) == expected)
        if withAttachments {
            let after = try await Self.extrasAfterCleanup(pool, email)
            #expect(after?.attachmentNames == expected.chips?.map(\.filename), "the chips after a cleanup")
            #expect(after?.moreAttachments == expected.moreAttachments)
        } else {
            #expect(stored == "{}", "computed, nothing to show")
        }
    }

    @Test("A refetch that replaces the body replaces the value; a fetch whose insert a kept body ignores leaves it")
    func theValueFollowsTheStoredBody() async throws {
        let (pool, dir, previous) = try Self.makeDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let email = Self.header("1")
        let emailId = email.id
        try await pool.write { try email.insert($0) }
        let first = await Self.fetch(email, html: "<p>Hi</p>", attachments: [], icsText: nil, plainText: "Hi", hasAttachments: false)
        guard case .success = first else {
            Issue.record("setup: the first fetch did not store the body: \(first)")
            return
        }
        #expect(try Self.storedValue(pool, emailId) == "{}", "setup: the first body has nothing to show")

        // A second fetch that does not replace: its insert is ignored and the kept body's value stays.
        let ignored = await Self.fetch(email, html: "<p>Plans</p>")
        guard case .success = ignored else {
            Issue.record("setup: the second fetch failed: \(ignored)")
            return
        }
        #expect(try Self.bodyHTML(pool, emailId) == "<p>Hi</p>", "precondition: the kept body is unchanged")
        #expect(try Self.storedValue(pool, emailId) == "{}", "the value still describes the kept body")

        // A refetch that replaces the body (pull to refresh) replaces the value with it.
        let replaced = await Self.fetch(email, html: "<p>Plans</p>", replace: true)
        guard case .success = replaced else {
            Issue.record("setup: the replacing fetch failed: \(replaced)")
            return
        }
        #expect(try Self.bodyHTML(pool, emailId) == "<p>Plans</p>", "precondition: the body was replaced")
        let stored = try #require(try Self.storedValue(pool, emailId))
        #expect(ChatExtras.decoded(stored) == ChatExtras.make(attachments: Self.attachments, icsText: Self.ics))
        Self.expectFixtureExtras(try await Self.extrasAfterCleanup(pool, email), "after the replacing fetch and a cleanup")
    }

    @Test("A confirmed-empty fetch whose insert a kept body ignores leaves that body's value")
    func theConfirmedEmptyFetchKeepsAKeptBodysValue() async throws {
        let (pool, dir, previous) = try Self.makeDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let email = Self.header("1")
        let emailId = email.id
        try await pool.write { db in
            try email.insert(db)
            // A body and its value are already cached; two misses already, so this fetch
            // confirms the email empty, and its insert is ignored.
            try Self.insertBodyAndExtras(db, headerId: emailId)
            try db.execute(sql: "UPDATE messageHeader SET emptyFetchCount = 2 WHERE id = ?", arguments: [emailId])
        }
        let result = await Self.fetch(
            email, html: "", attachments: [], icsText: nil, plainText: nil, hasAttachments: false)
        guard case .confirmedEmpty = result else {
            Issue.record("setup: the fetch did not confirm the email empty: \(result)")
            return
        }

        let keptHTML = try Self.bodyHTML(pool, emailId)
        #expect(keptHTML == "<p>Plans</p>", "precondition: the kept body is unchanged")
        let value = try Self.storedValue(pool, emailId)
        let stored = try #require(value)
        let expected = ChatExtras.make(attachments: Self.attachments, icsText: Self.ics)
        #expect(ChatExtras.decoded(stored) == expected, "the value still describes the kept body")
    }

    @Test("The extension writes no value for a body it drops for unresolved images, and never over the app's")
    func theExtensionNeverOverwritesTheAppsValue() throws {
        let db = try TestDatabase.make()
        try TestDatabase.insertAccount(db, id: Self.accountId, email: "acc1@example.com")
        try TestDatabase.insertFolder(db, name: "INBOX", path: "INBOX", role: .inbox, accountId: Self.accountId)
        let id = MessageIdentity.headerId(accountId: Self.accountId, folderPath: "INBOX", messageId: "m-1")
        let other = [AttachmentInfo(filename: "other.pdf", contentType: "application/pdf", section: "2", size: 10, encoding: "base64")]
        var fts: [NSEDataBridge.NSEFTSBodyItem] = []

        // 1. The extension's body has unresolved images: dropped, and so is its value.
        let unresolved = Self.staged(attachments: other, icsText: nil, hasUnresolvedCIDs: true)
        try db.write { conn in _ = try NSEDataBridge.insertNewHeaderFromStaging(unresolved, db: conn, ftsBatch: &fts) }
        let headerStored = try db.read { conn in try MessageHeader.fetchOne(conn, key: id) != nil }
        #expect(headerStored, "precondition: the header is stored")
        let bodyAfterDrop = try db.read { conn in try MessageBody.fetchOne(conn, key: ContentKey(rawValue: id)) }
        #expect(bodyAfterDrop == nil, "precondition: the body is dropped")
        let valueAfterDrop = try db.read { conn in try ChatExtras.storedValue(conn, headerId: id) }
        #expect(valueAfterDrop == nil, "no value without its body")

        // 2. The app's fetch stores its body and value.
        let appValue = ChatExtras.make(attachments: Self.attachments, icsText: Self.ics)
        try db.write { conn in try Self.insertBodyAndExtras(conn, headerId: id) }

        // 3. The extension merges a resolved copy: its body insert is ignored, so is its value.
        let resolved = Self.staged(attachments: other, icsText: nil, hasUnresolvedCIDs: false)
        try db.write { conn in _ = try NSEDataBridge.insertNewHeaderFromStaging(resolved, db: conn, ftsBatch: &fts) }
        let valueAfterMerge = try db.read { conn in try ChatExtras.storedValue(conn, headerId: id) }
        let stored = try #require(valueAfterMerge)
        #expect(ChatExtras.decoded(stored) == appValue, "the app's card stays")
    }

    // MARK: - 3. Not computed, and nothing to show

    @Test("A header not computed yet (a body cached before v119) shows its chips from the cached body")
    func notComputedReadsTheBody() async throws {
        let statements = Mutex<[String]>([])
        let (pool, dir, previous) = try Self.makeDB(trace: { sql in statements.withLock { $0.append(sql) } })
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let email = Self.header("1")
        try await pool.write { db in
            try email.insert(db)
            try db.execute(
                sql: "INSERT INTO messageBody (id, htmlContent, attachmentsJSON, fetchedAt, icsText) VALUES (?, ?, ?, ?, ?)",
                arguments: [email.id, "<p>Plans</p>", Self.attachmentsJSON(), Date(), Self.ics])
        }
        #expect(try Self.storedValue(pool, email.id) == nil, "setup: the value is not computed")
        statements.withLock { $0.removeAll() }

        let context = await ChatThreadContext.load(members: [email], pool: PrioritizedDatabase(pool: pool))

        Self.expectFixtureExtras(context.extras[email.id], "from the cached body")
        let bodyReads = statements.withLock { $0 }.filter { $0.contains("\"messageBody\"") }
        #expect(!bodyReads.isEmpty, "the not-computed member is read from its body")
        #expect(bodyReads.allSatisfy { !$0.contains("htmlContent") && !$0.contains("*") },
                "only the attachment list and calendar file: \(bodyReads)")
        #expect(try Self.storedValue(pool, email.id) == nil, "the read writes nothing")
    }

    @Test("A stored value that does not decode is read from the cached body, as a value not computed is")
    func undecodableReadsTheBody() async throws {
        let (pool, dir, previous) = try Self.makeDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let email = Self.header("1")
        let emailId = email.id
        try await pool.write { db in
            try email.insert(db)
            try db.execute(
                sql: "INSERT INTO messageBody (id, htmlContent, attachmentsJSON, fetchedAt, icsText) VALUES (?, ?, ?, ?, ?)",
                arguments: [emailId, "<p>Plans</p>", Self.attachmentsJSON(), Date(), Self.ics])
            // Written by another build, or damaged.
            try ChatExtras.setStoredValue(db, "{\"a\": 7}", headerId: emailId)
        }
        #expect(ChatExtras.decoded("{\"a\": 7}") == nil, "setup: the value does not decode")

        let context = await ChatThreadContext.load(members: [email], pool: PrioritizedDatabase(pool: pool))

        Self.expectFixtureExtras(context.extras[emailId], "from the cached body")
        #expect(try Self.storedValue(pool, emailId) == "{\"a\": 7}", "the read writes nothing")
    }

    @Test("A computed value never reads the body, {} included; a not-computed member does")
    func computedNeverReadsTheBody() async throws {
        let statements = Mutex<[String]>([])
        let (pool, dir, previous) = try Self.makeDB(trace: { sql in statements.withLock { $0.append(sql) } })
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let nothing = Self.header("1")
        let invite = Self.header("2")
        try await pool.write { db in
            try nothing.insert(db)
            try invite.insert(db)
            // The body of the email computed as {} lists attachments: a body read would show them.
            try db.execute(
                sql: "INSERT INTO messageBody (id, htmlContent, attachmentsJSON, fetchedAt, icsText) VALUES (?, ?, ?, ?, ?)",
                arguments: [nothing.id, "<p>Hi</p>", Self.attachmentsJSON(), Date(), Self.ics])
            try ChatExtras.write(db, headerId: nothing.id, extras: ChatExtras.make(attachments: [], icsText: nil))
            try Self.insertBodyAndExtras(db, headerId: invite.id)
        }
        #expect(try Self.storedValue(pool, nothing.id) == "{}", "setup")
        let database = PrioritizedDatabase(pool: pool)
        statements.withLock { $0.removeAll() }

        let context = await ChatThreadContext.load(members: [nothing, invite], pool: database)

        #expect(context.extras[nothing.id] == nil, "{} shows nothing")
        Self.expectFixtureExtras(context.extras[invite.id], "computed")
        let bodyReads = statements.withLock { $0 }.filter { $0.contains("messageBody") }
        #expect(bodyReads.isEmpty, "no computed member reads the body: \(bodyReads)")

        // Control: the same thread with one member not computed reads the body.
        try await pool.write { db in try ChatExtras.setStoredValue(db, nil, headerId: nothing.id) }
        statements.withLock { $0.removeAll() }
        let control = await ChatThreadContext.load(members: [nothing, invite], pool: database)
        #expect(control.extras[nothing.id]?.attachmentNames == ["agenda.pdf", "notes.pdf"], "control: read from its body")
        #expect(!statements.withLock { $0 }.filter { $0.contains("messageBody") }.isEmpty, "control: the trace sees a body read")
    }

    @Test("Writing the value a header already holds changes no row")
    func rewritingTheSameValueWritesNothing() async throws {
        let (pool, dir, previous) = try Self.makeDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let email = Self.header("1")
        let extras = ChatExtras.make(attachments: Self.attachments, icsText: Self.ics)
        let changes = try await pool.write { db -> [Int] in
            try email.insert(db)
            try ChatExtras.write(db, headerId: email.id, extras: extras)
            let first = db.changesCount
            try ChatExtras.write(db, headerId: email.id, extras: extras)
            return [first, db.changesCount]
        }
        #expect(changes == [1, 0])
    }

    // MARK: - 4. Re-key

    @Test("A re-key carries the value to the new id, also after a cleanup took the body")
    func aRekeyCarriesTheValue() async throws {
        let (pool, dir, previous) = try Self.makeDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let old = Self.header("1")
        let dropped = Self.header("3")
        try await pool.write { db in
            for header in [old, dropped] {
                try header.insert(db)
                try Self.insertBodyAndExtras(db, headerId: header.id)
            }
            // A cleanup took both bodies.
            try db.execute(sql: "DELETE FROM messageBody")
        }
        let value = try #require(try Self.storedValue(pool, old.id))
        let droppedValue = try #require(try Self.storedValue(pool, dropped.id))
        let migrated = Self.header("2")
        let droppedMigrated = Self.header("4")
        #expect(migrated.id != old.id)

        try await pool.write { db in
            let inserted = try MessageHeaderRekey.apply(from: old, to: migrated, db: db)
            #expect(inserted, "setup: the re-key inserted the new header")
            // A placeholder whose body is dropped, not carried: the value goes on without it, until the
            // next body fetch computes the copy's own.
            _ = try MessageHeaderRekey.apply(from: dropped, to: droppedMigrated, carryingBody: false, db: db)
        }

        #expect(try Self.storedValue(pool, migrated.id) == value)
        #expect(try Self.storedValue(pool, droppedMigrated.id) == droppedValue, "carried without the dropped body")
        let context = await ChatThreadContext.load(members: [migrated], pool: PrioritizedDatabase(pool: pool))
        Self.expectFixtureExtras(context.extras[migrated.id], "after the re-key")
    }

    @Test("A duplicate merge gives the survivor the value of the body it keeps")
    func aDuplicateMergeCarriesTheValue() async throws {
        let (pool, dir, previous) = try Self.makeDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        // Two rows of one Archive message: the survivor under the canonical key with no body and
        // no value, a duplicate under another key with the body and its value.
        let survivor = Self.header("7", folder: "Archive")
        var duplicate = Self.header("7", folder: "Archive")
        duplicate.id = MessageIdentity.headerId(accountId: Self.accountId, folderPath: "INBOX", messageId: "7")
        let duplicateRow = duplicate
        try await pool.write { db in
            try survivor.insert(db)
            try duplicateRow.insert(db)
            try Self.insertBodyAndExtras(db, headerId: duplicateRow.id)
        }

        let kept = try await pool.write { db in
            try SyncEngine.canonicalizeLocalRows(
                accountId: Self.accountId, folderPath: "Archive", folderId: survivor.folderId,
                messageId: "7", isInInbox: false, windowMode: .date, sourceBoundEpoch: nil,
                incomingRfc822Identity: nil, db: db
            ).row?.id
        }
        #expect(kept == survivor.id, "precondition: the canonical row survives")
        #expect(try Self.bodyExists(pool, survivor.id), "precondition: the duplicate's body moved to it")
        Self.expectFixtureExtras(try await Self.extrasAfterCleanup(pool, survivor), "after the merge and a cleanup")
    }

    /// The merge's re-key arm: no row sits under the canonical key, so the survivor is re-keyed
    /// (`MessageHeaderRekey.apply`, its body deleted first) and the richest body is reattached
    /// under the canonical key with its value.
    enum RekeyMerge: String, CaseIterable, Sendable {
        /// One row, its body already taken by a cleanup: its own value travels with the re-key.
        case noBodyAnywhere
        /// The survivor's body is empty and a duplicate's is not: the duplicate's body and value win.
        case duplicateHasTheBetterBody
    }

    @Test("A duplicate merge that re-keys the survivor leaves the canonical row the value of the body it ends with",
          arguments: RekeyMerge.allCases)
    func aRekeyingMergeCarriesTheValue(_ merge: RekeyMerge) async throws {
        let (pool, dir, previous) = try Self.makeDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let canonical = Self.header("8", folder: "Archive")
        var first = Self.header("8", folder: "Archive")
        first.id = MessageIdentity.headerId(accountId: Self.accountId, folderPath: "INBOX", messageId: "8")
        var second = Self.header("8", folder: "Archive")
        second.id = MessageIdentity.headerId(accountId: Self.accountId, folderPath: "Other", messageId: "8")
        let firstRow = first, secondRow = second
        try await pool.write { db in
            try firstRow.insert(db)
            switch merge {
            case .noBodyAnywhere:
                try Self.insertBodyAndExtras(db, headerId: firstRow.id)
                try db.execute(sql: "DELETE FROM messageBody WHERE id = ?", arguments: [firstRow.id])
            case .duplicateHasTheBetterBody:
                // The survivor (inserted first): an empty body computed as nothing to show.
                try db.execute(
                    sql: "INSERT INTO messageBody (id, htmlContent, fetchedAt) VALUES (?, ?, ?)",
                    arguments: [firstRow.id, "", Date()])
                try ChatExtras.write(db, headerId: firstRow.id, extras: ChatExtras.make(attachments: [], icsText: nil))
                try secondRow.insert(db)
                try Self.insertBodyAndExtras(db, headerId: secondRow.id)
            }
        }

        let kept = try await pool.write { db in
            try SyncEngine.canonicalizeLocalRows(
                accountId: Self.accountId, folderPath: "Archive", folderId: canonical.folderId,
                messageId: "8", isInInbox: false, windowMode: .date, sourceBoundEpoch: nil,
                incomingRfc822Identity: nil, db: db
            ).row?.id
        }
        #expect(kept == canonical.id, "precondition: the survivor is re-keyed to the canonical key")
        if merge == .duplicateHasTheBetterBody {
            #expect(try Self.bodyHTML(pool, canonical.id) == "<p>Plans</p>", "precondition: the better body is kept")
        }
        Self.expectFixtureExtras(try await Self.extrasAfterCleanup(pool, canonical), "\(merge), after a cleanup")
    }

    // MARK: - 5. Whole-record writes

    @Test("Saving or updating a header copy read before the value was stored never clears it")
    func aStaleRecordWriteKeepsTheValue() async throws {
        let (pool, dir, previous) = try Self.makeDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let email = Self.header("1")
        try await pool.write { try email.insert($0) }
        let emailId = email.id
        // A copy read before the body arrived.
        var stale = try #require(try await pool.read { try MessageHeader.fetchOne($0, key: emailId) })
        try await pool.write { db in try Self.insertBodyAndExtras(db, headerId: emailId) }
        let value = try #require(try Self.storedValue(pool, emailId))

        stale.subject = "Saved"
        let saved = stale
        try await pool.write { db in try saved.save(db) }
        #expect(try Self.storedValue(pool, emailId) == value, "after save")
        stale.subject = "Updated"
        let updated = stale
        try await pool.write { db in try updated.update(db) }
        #expect(try Self.storedValue(pool, emailId) == value, "after update")
        let subject = try await pool.read { try MessageHeader.fetchOne($0, key: emailId)?.subject }
        #expect(subject == "Updated", "control: the record writes landed")
    }

    // MARK: - 6. Add to Calendar

    @Test("Add to Calendar reads the cached calendar file, and fetches the body again only when it is gone")
    func addToCalendarText() async throws {
        let (pool, dir, previous) = try Self.makeDB()
        defer {
            AppDatabase.shared.withLock { $0 = previous }
            TestDatabaseTeardown.retire(pool: pool, directory: dir)
        }
        let email = Self.header("1")
        try await pool.write { db in
            try email.insert(db)
            try Self.insertBodyAndExtras(db, headerId: email.id)
        }
        let database = PrioritizedDatabase(pool: pool)
        let fetches = Mutex(0)
        let emailId = email.id
        let refetch: @Sendable (MessageHeader) async throws -> Void = { _ in
            fetches.withLock { $0 += 1 }
            try await pool.write { db in
                try db.execute(
                    sql: "INSERT INTO messageBody (id, htmlContent, attachmentsJSON, fetchedAt, icsText) VALUES (?, ?, ?, ?, ?)",
                    arguments: [emailId, "<p>Plans</p>", Self.attachmentsJSON(), Date(), Self.ics])
            }
        }

        let cached = try await ChatInvite.calendarText(for: email, pool: database, fetchBody: refetch)
        #expect(cached == Self.ics)
        #expect(fetches.withLock { $0 } == 0, "a cached body is not fetched again")

        try await pool.write { db in try db.execute(sql: "DELETE FROM messageBody WHERE id = ?", arguments: [emailId]) }
        let fetched = try await ChatInvite.calendarText(for: email, pool: database, fetchBody: refetch)
        #expect(fetched == Self.ics, "read from the body fetched again")
        #expect(fetches.withLock { $0 } == 1)

        try await pool.write { db in try db.execute(sql: "DELETE FROM messageBody WHERE id = ?", arguments: [emailId]) }
        let nothing = try await ChatInvite.calendarText(for: email, pool: database, fetchBody: { _ in })
        #expect(nothing == nil, "a fetch that stores no body gives no calendar file")

        struct Offline: Error {}
        await #expect(throws: Offline.self) {
            _ = try await ChatInvite.calendarText(for: email, pool: database, fetchBody: { _ in throw Offline() })
        }
    }
}
