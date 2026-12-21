/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import GRDB
@testable import TabMail

/// A forward starts a thread of its own (ADR-IOS-043, forward split): it never
/// joins the thread of the email it forwards, a reply to it joins it, and the
/// related-messages search keeps the two threads apart.
///
/// The Message-IDs are chosen so the source's sorts BEFORE the forward's: an
/// `IN` probe over the `rfc822MessageId` index visits its values in key order,
/// so a probe that takes the first match (`LIMIT 1`) answers with the source,
/// which these tests must never accept.
@Suite("ThreadUtils.assignComputedThreadId — a forward starts its own thread")
struct AssignComputedThreadIdForwardSplitTests {

    private static let source = "a-source@example.com"
    private static let sourceThread = "T-source"
    private static let forward = "f-forward@example.com"

    private func makeDB() throws -> DatabaseQueue {
        let db = try TestDatabase.make()
        try TestDatabase.insertAccount(db, id: "acc1")
        try TestDatabase.insertFolder(db, name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc1")
        return db
    }

    private func make(
        messageId: String,
        subject: String,
        rfc822: String,
        inReplyTo: String? = nil,
        references: [String] = []
    ) -> MessageHeader {
        var h = MessageHeader(
            messageId: messageId, subject: subject, from: "a", fromAddress: "a@example.com",
            to: "b@example.com", date: Date(), snippet: "", folderId: "acc1:INBOX",
            accountId: "acc1", folderPath: "INBOX", isInInbox: true
        )
        h.rfc822MessageId = rfc822
        h.inReplyTo = inReplyTo
        h.referencesJSON = MessageHeader.encodeReferences(references)
        return h
    }

    /// Assigns the thread as the sync does, then stores the row.
    @discardableResult
    private func store(
        _ header: MessageHeader, nativeThreadId: String?, sentAsForward: Bool = false, in db: DatabaseQueue
    ) throws -> MessageHeader {
        var h = header
        try db.write { db in
            try ThreadUtils.assignComputedThreadId(
                to: &h, nativeThreadId: nativeThreadId, sentAsForward: sentAsForward, db: db)
            try h.insert(db)
            try ThreadUtils.insertMessageReferences(for: h, db: db)
        }
        return h
    }

    /// The source email, in its own Gmail conversation.
    private func storeSource(in db: DatabaseQueue) throws {
        let s = try store(
            make(messageId: "uid-source", subject: "Plans", rfc822: Self.source),
            nativeThreadId: Self.sourceThread, in: db)
        #expect(s.computedThreadId == Self.sourceThread)
    }

    @Test("a forward whose References name its source, filed in the source's Gmail conversation, starts its own thread")
    func forwardWithReferencesStartsOwnThread() throws {
        let db = try makeDB()
        try storeSource(in: db)
        let f = try store(
            make(messageId: "uid-forward", subject: "Fwd: Plans", rfc822: Self.forward, references: [Self.source]),
            nativeThreadId: Self.sourceThread, in: db)
        #expect(f.computedThreadId == Self.forward)
    }

    @Test("a forward that names its source in In-Reply-To (Thunderbird's shape) starts its own thread")
    func forwardWithInReplyToStartsOwnThread() throws {
        let db = try makeDB()
        try storeSource(in: db)
        let f = try store(
            make(messageId: "uid-forward", subject: "Fw: Plans", rfc822: Self.forward,
                 inReplyTo: Self.source, references: [Self.source]),
            nativeThreadId: nil, in: db)
        #expect(f.computedThreadId == Self.forward)
    }

    @Test("a forward the send recorded starts its own thread when its subject reads as an ordinary email")
    func sentAsForwardWithRewrittenSubject() throws {
        let db = try makeDB()
        try storeSource(in: db)
        let f = try store(
            make(messageId: "uid-forward", subject: "Plans for Friday", rfc822: Self.forward, references: [Self.source]),
            nativeThreadId: Self.sourceThread, sentAsForward: true, in: db)
        #expect(f.computedThreadId == Self.forward)
    }

    @Test("a reply to a forward joins the forward's thread, though its References also name the source")
    func replyToForwardJoinsForward() throws {
        let db = try makeDB()
        try storeSource(in: db)
        let f = try store(
            make(messageId: "uid-forward", subject: "Fwd: Plans", rfc822: Self.forward, references: [Self.source]),
            nativeThreadId: Self.sourceThread, in: db)
        // "Re: Fwd:" answers the forward: it is not a forward itself.
        let r = try store(
            make(messageId: "uid-reply", subject: "Re: Fwd: Plans", rfc822: "r-reply@example.com",
                 inReplyTo: Self.forward, references: [Self.source, Self.forward]),
            nativeThreadId: Self.sourceThread, in: db)
        #expect(r.computedThreadId == f.computedThreadId)
        #expect(r.computedThreadId != Self.sourceThread)
    }

    @Test("another copy of a forward joins the forward's thread")
    func forwardCopyJoinsForward() throws {
        let db = try makeDB()
        try storeSource(in: db)
        let f = try store(
            make(messageId: "uid-forward", subject: "Fwd: Plans", rfc822: Self.forward, references: [Self.source]),
            nativeThreadId: "T-other", in: db)
        let copy = try store(
            make(messageId: "uid-forward-copy", subject: "Fwd: Plans", rfc822: Self.forward, references: [Self.source]),
            nativeThreadId: Self.sourceThread, in: db)
        #expect(copy.computedThreadId == f.computedThreadId)
        #expect(copy.computedThreadId != Self.sourceThread)
    }

    @Test("an email joins its own stored copy first: the sync's copy of a sent forward whose subject was rewritten")
    func copyBeforeAncestors() throws {
        let db = try makeDB()
        try storeSource(in: db)
        let sent = "m-sent@example.com"
        let placeholder = try store(
            make(messageId: "sent-outbox", subject: "Plans for Friday", rfc822: sent, references: [Self.source]),
            nativeThreadId: nil, sentAsForward: true, in: db)
        #expect(placeholder.computedThreadId == sent)
        // The server's copy: nothing marks it a forward.
        let copy = try store(
            make(messageId: "uid-sent", subject: "Plans for Friday", rfc822: sent, references: [Self.source]),
            nativeThreadId: nil, in: db)
        #expect(copy.computedThreadId == sent)
    }

    @Test("a reply with References only joins the newest stored ancestor's thread")
    func referencesNewestFirst() throws {
        let db = try makeDB()
        let older = try store(make(messageId: "uid-1", subject: "Plans", rfc822: "a1@example.com"),
                              nativeThreadId: "T-older", in: db)
        let newer = try store(make(messageId: "uid-2", subject: "Re: Plans", rfc822: "b2@example.com"),
                              nativeThreadId: "T-newer", in: db)
        #expect(older.computedThreadId == "T-older")
        #expect(newer.computedThreadId == "T-newer")
        let r = try store(
            make(messageId: "uid-3", subject: "Re: Plans", rfc822: "c3@example.com",
                 references: ["a1@example.com", "b2@example.com"]),
            nativeThreadId: nil, in: db)
        #expect(r.computedThreadId == "T-newer")
    }

    @Test("an ordinary reply still joins its source's thread")
    func ordinaryReplyJoinsSource() throws {
        let db = try makeDB()
        try storeSource(in: db)
        let r = try store(
            make(messageId: "uid-reply", subject: "Re: Plans", rfc822: "r-reply@example.com",
                 inReplyTo: Self.source, references: [Self.source]),
            nativeThreadId: "T-elsewhere", in: db)
        #expect(r.computedThreadId == Self.sourceThread)
    }

    @Test("a forward joins its own stored copy, even one stored before the split in its source's thread")
    func forwardJoinsCopyStoredBeforeSplit() throws {
        let db = try makeDB()
        try storeSource(in: db)
        // Stored by an earlier build: in its source's thread.
        var old = make(messageId: "uid-forward", subject: "Fwd: Plans", rfc822: Self.forward, references: [Self.source])
        old.computedThreadId = Self.sourceThread
        try db.write { db in try old.insert(db) }
        let copy = try store(
            make(messageId: "uid-forward-archive", subject: "Fwd: Plans", rfc822: Self.forward, references: [Self.source]),
            nativeThreadId: nil, in: db)
        #expect(copy.computedThreadId == Self.sourceThread)
    }

    @Test("a forward stored after a reply to it joins the reply's thread")
    func forwardStoredAfterItsReply() throws {
        let db = try makeDB()
        let r = try store(
            make(messageId: "uid-reply", subject: "Re: Fwd: Plans", rfc822: "r-reply@example.com",
                 inReplyTo: Self.forward, references: [Self.forward]),
            nativeThreadId: nil, in: db)
        let f = try store(
            make(messageId: "uid-forward", subject: "Fwd: Plans", rfc822: Self.forward),
            nativeThreadId: nil, in: db)
        #expect(f.computedThreadId == r.computedThreadId)
    }
}

/// The related-messages search (the email's screen, the chat's emails) keeps a
/// forward's thread and its source's apart.
@Suite("ThreadDetection — a forward's thread and its source's stay apart")
struct ThreadDetectionForwardSplitTests {

    /// `results` less the emails `ThreadDetection.idsAcrossForwards` names: the filter `related` applies.
    private func kept(_ results: [MessageHeader], of msg: MessageHeader) -> [MessageHeader] {
        let across = ThreadDetection.idsAcrossForwards(results, of: msg)
        return results.filter { !across.contains($0.id) }
    }

    private func header(
        _ id: String, subject: String, rfc822: String, thread: String,
        inReplyTo: String? = nil, references: [String] = [], minutesAgo: Double
    ) -> MessageHeader {
        var h = MessageHeader(
            messageId: id, subject: subject, from: "a", fromAddress: "a@example.com",
            to: "b@example.com", date: Date().addingTimeInterval(-minutesAgo * 60), snippet: "",
            folderId: "acc1:INBOX", accountId: "acc1", folderPath: "INBOX", isInInbox: true)
        h.rfc822MessageId = rfc822
        h.inReplyTo = inReplyTo
        h.referencesJSON = MessageHeader.encodeReferences(references)
        h.computedThreadId = thread
        return h
    }

    private var source: MessageHeader {
        header("s1", subject: "Plans", rfc822: "s1@example.com", thread: "T-source", minutesAgo: 30)
    }
    private var sourceReply: MessageHeader {
        header("s2", subject: "Re: Plans", rfc822: "s2@example.com", thread: "T-source",
               inReplyTo: "s1@example.com", references: ["s1@example.com"], minutesAgo: 25)
    }
    private var forward: MessageHeader {
        header("f1", subject: "Fwd: Plans", rfc822: "f1@example.com", thread: "f1@example.com",
               references: ["s1@example.com", "s2@example.com"], minutesAgo: 20)
    }
    private var forwardReply: MessageHeader {
        header("r1", subject: "Re: Fwd: Plans", rfc822: "r1@example.com", thread: "f1@example.com",
               inReplyTo: "f1@example.com", references: ["s1@example.com", "s2@example.com", "f1@example.com"],
               minutesAgo: 10)
    }

    @Test("from the source: the forward and the replies to it are left out")
    func fromSource() {
        let kept = kept([sourceReply, forward, forwardReply], of: source)
        #expect(kept.map(\.messageId) == ["s2"])
    }

    @Test("from the forward: the source's thread is left out, the replies to it stay")
    func fromForward() {
        let kept = kept([source, sourceReply, forwardReply], of: forward)
        #expect(kept.map(\.messageId) == ["r1"])
    }

    @Test("from a reply to the forward: the source's thread is left out, the forward stays")
    func fromForwardReply() {
        let kept = kept([source, sourceReply, forward], of: forwardReply)
        #expect(kept.map(\.messageId) == ["f1"])
    }

    @Test("an email not stored yet (no thread) keeps every related email, forwards and their sources")
    func unstoredEmailKeepsEverything() {
        let staged = header("n1", subject: "Re: Plans", rfc822: "n1@example.com", thread: "",
                            inReplyTo: "s2@example.com", references: ["s1@example.com", "s2@example.com"], minutesAgo: 1)
        let kept = kept([source, sourceReply, forward, forwardReply], of: staged)
        #expect(kept.map(\.messageId) == ["s1", "s2", "f1", "r1"])
    }

    @Test("a source with no thread leaves no email out: emails with no thread always stay")
    func sourceWithNoThreadLeavesNothingOut() {
        let unthreadedSource = header("s1", subject: "Plans", rfc822: "s1@example.com", thread: "", minutesAgo: 30)
        let unthreadedOther = header("u1", subject: "Lunch", rfc822: "u1@example.com", thread: "", minutesAgo: 15)
        let kept = kept([unthreadedSource, unthreadedOther, forwardReply], of: forward)
        #expect(kept.map(\.messageId) == ["s1", "u1", "r1"])
    }

    @Test("a forward stored before the split shares its source's thread and still shows with it")
    func storedForwardStaysWithSource() {
        let stored = header("f0", subject: "Fwd: Plans", rfc822: "f0@example.com", thread: "T-source",
                            references: ["s1@example.com"], minutesAgo: 22)
        let fromSource = kept([sourceReply, stored], of: source)
        #expect(fromSource.map(\.messageId) == ["s2", "f0"])
        let fromStored = kept([source, sourceReply], of: stored)
        #expect(fromStored.map(\.messageId) == ["s1", "s2"])
    }

    // MARK: - One side stored under several thread ids (#1668)

    /// The source side of a conversation stored out of order: the root, its reply stored before
    /// it under the root's thread, and a reply to that reply stored before its parent, so under a
    /// thread id of its own (the native one).
    private var root: MessageHeader {
        header("a1", subject: "Plans", rfc822: "a1@example.com", thread: "T-root", minutesAgo: 40)
    }
    private var parent: MessageHeader {
        header("p1", subject: "Re: Plans", rfc822: "p1@example.com", thread: "T-root",
               inReplyTo: "a1@example.com", references: ["a1@example.com"], minutesAgo: 35)
    }
    private var earlyReply: MessageHeader {
        header("e1", subject: "Re: Plans", rfc822: "e1@example.com", thread: "T-native",
               inReplyTo: "p1@example.com", references: ["p1@example.com"], minutesAgo: 30)
    }
    private var forwardOfParent: MessageHeader {
        header("g1", subject: "Fwd: Plans", rfc822: "g1@example.com", thread: "g1@example.com",
               references: ["a1@example.com", "p1@example.com"], minutesAgo: 20)
    }
    /// A reply to the forward stored under another thread id than the forward's (the mirror case).
    private var strayForwardReply: MessageHeader {
        header("h1", subject: "Re: Fwd: Plans", rfc822: "h1@example.com", thread: "T-native-2",
               inReplyTo: "g1@example.com", references: ["a1@example.com", "p1@example.com", "g1@example.com"],
               minutesAgo: 10)
    }

    /// The bug this guards (#1668): the forward's view removed only the thread of the email it
    /// names, so a source-side reply stored under another thread id showed with the forward, and
    /// the two directions disagreed. THE SYSTEM PROPERTY: each side of a forward sees the same
    /// boundary, whatever thread ids its emails were stored under.
    @Test("from a forward: every source-side email leaves, whatever thread it was stored under; the reply to the forward stays")
    func fromForwardWithFragmentedSource() {
        let kept = kept([root, parent, earlyReply, strayForwardReply], of: forwardOfParent)
        #expect(kept.map(\.messageId) == ["h1"])
    }

    @Test("from a source-side email stored under another thread: the forward and every reply to it leave, the source stays")
    func fromFragmentedSourceReply() {
        let kept = kept([root, parent, forwardOfParent, strayForwardReply], of: earlyReply)
        #expect(kept.map(\.messageId) == ["a1", "p1"])
    }

    @Test("from the source's root: a reply to the forward stored under another thread leaves with the forward")
    func fromRootTheStrayForwardReplyLeaves() {
        let kept = kept([parent, earlyReply, forwardOfParent, strayForwardReply], of: root)
        #expect(kept.map(\.messageId) == ["p1", "e1"])
    }

    /// A forward of the forward: on its source forward's side (it names it) and on its own.
    private var secondForward: MessageHeader {
        header("k1", subject: "Fwd: Fwd: Plans", rfc822: "k1@example.com", thread: "k1@example.com",
               references: ["a1@example.com", "p1@example.com", "g1@example.com"], minutesAgo: 5)
    }

    @Test("a forward of a forward stands apart from the forward it forwards and from the source, seen from each")
    func forwardOfAForward() {
        #expect(kept([root, parent, earlyReply, secondForward], of: forwardOfParent).isEmpty,
                "from the first forward: the source and the second forward leave")
        #expect(kept([root, parent, earlyReply, forwardOfParent, strayForwardReply], of: secondForward).isEmpty,
                "from the second forward: the first forward, its reply and the source leave")
        #expect(kept([parent, earlyReply, forwardOfParent, secondForward], of: root).map(\.messageId) == ["p1", "e1"],
                "from the source: both forwards leave")
    }

    /// A reply to the forward of a forward, stored outside that forward's thread, naming both
    /// forwards: on the second forward's side, which also holds the forward it names.
    @Test("a reply to a forward of a forward stored under another thread stays with it, seen from each side; the first forward and the source see it leave")
    func strayReplyToTheSecondForward() {
        let reply = header("z1", subject: "Re: Fwd: Fwd: Plans", rfc822: "z1@example.com", thread: "T-z",
                           inReplyTo: "k1@example.com",
                           references: ["a1@example.com", "p1@example.com", "g1@example.com", "k1@example.com"],
                           minutesAgo: 2)
        #expect(kept([root, forwardOfParent, reply], of: secondForward).map(\.messageId) == ["z1"],
                "from the second forward: its reply stays, the first forward and the source leave")
        #expect(kept([root, parent, forwardOfParent, secondForward], of: reply).map(\.messageId) == ["k1"],
                "from the reply: the second forward stays, the first forward and the source leave")
        #expect(kept([root, parent, secondForward, reply], of: forwardOfParent).isEmpty,
                "from the first forward: the second forward and its reply leave")
        #expect(kept([parent, earlyReply, forwardOfParent, reply], of: root).map(\.messageId) == ["p1", "e1"],
                "from the source: the forwards and the reply leave")
    }

    /// A reply to the forward that names it in References only (no In-Reply-To), and one that names
    /// it in In-Reply-To only, each stored under another thread id: each is on the forward's side.
    @Test("a reply naming the forward in References only, or in In-Reply-To only, stays on the forward's side, seen from each side",
          arguments: [true, false])
    func replyNamingTheForwardOneWay(byReferences: Bool) {
        let reply = header("q1", subject: "Re: Fwd: Plans", rfc822: "q1@example.com", thread: "T-q",
                           inReplyTo: byReferences ? nil : "g1@example.com",
                           references: byReferences ? ["a1@example.com", "p1@example.com", "g1@example.com"] : [],
                           minutesAgo: 8)
        #expect(kept([root, parent, earlyReply, reply], of: forwardOfParent).map(\.messageId) == ["q1"],
                "from the forward: the reply stays, the source leaves")
        #expect(kept([parent, earlyReply, forwardOfParent, reply], of: root).map(\.messageId) == ["p1", "e1"],
                "from the source: the reply leaves with the forward")
        #expect(kept([root, parent, forwardOfParent], of: reply).map(\.messageId) == ["g1"],
                "from the reply: the forward stays, the source leaves")
    }

    /// A reply to a forward of a forward, in that forward's thread, naming only it (a client that
    /// writes In-Reply-To or a trimmed chain): it is in the thread the list shows with that forward.
    @Test("a reply in a forward of a forward's thread that names only that forward stays with it, seen from each")
    func replyNamingOnlyTheSecondForward() {
        let reply = header("m1", subject: "Re: Fwd: Fwd: Plans", rfc822: "m1@example.com", thread: "k1@example.com",
                           inReplyTo: "k1@example.com", references: ["k1@example.com"], minutesAgo: 3)
        #expect(kept([root, forwardOfParent, reply], of: secondForward).map(\.messageId) == ["m1"],
                "from the second forward: its reply stays, the first forward and the source leave")
        #expect(kept([root, forwardOfParent, secondForward], of: reply).map(\.messageId) == ["k1"],
                "from the reply: the second forward stays, the first forward and the source leave")
    }

    /// A forward stored before the split shares its source's thread, so that thread is its side
    /// (IOS-THREAD-002 case 8): seen from it, the conversation's emails stored under another
    /// thread leave; seen from them, the whole shared thread does.
    @Test("a forward stored before the split: its shared thread and the conversation's other threads stay apart, seen from each")
    func storedForwardWithAFragmentedConversation() {
        let stored = header("f0", subject: "Fwd: Plans", rfc822: "f0@example.com", thread: "T-source",
                            references: ["s1@example.com"], minutesAgo: 22)
        let fragment = header("x1", subject: "Re: Plans", rfc822: "x1@example.com", thread: "T-other",
                              inReplyTo: "s1@example.com", references: ["s1@example.com"], minutesAgo: 12)
        #expect(kept([sourceReply, stored, fragment], of: source).map(\.messageId) == ["s2", "f0"])
        #expect(kept([source, sourceReply, stored], of: fragment).isEmpty)
    }

    // MARK: - The search end to end

    private func makePool() throws -> (pool: DatabasePool, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_forward_split_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let pool = try DatabasePool(path: directory.appendingPathComponent("test.sqlite").path, configuration: config)
        try AppDatabase.runMigrations(on: pool)
        try pool.write { db in
            var account = Account(emailAddress: "test@example.com", displayName: "Test", provider: .gmail)
            account.id = "acc1"
            try account.insert(db)
            try Folder(name: "INBOX", path: "INBOX", role: .inbox, accountId: "acc1").insert(db)
        }
        return (pool, directory)
    }

    /// Stores `h` as the sync does: its thread assigned at insert, under Gmail's
    /// conversation id for all of them (Gmail files a forward with its source).
    private func store(_ h: MessageHeader, in pool: DatabasePool) throws -> MessageHeader {
        var stored = h
        stored.threadId = "gm-conversation"
        try pool.write { db in
            try ThreadUtils.assignComputedThreadId(to: &stored, nativeThreadId: stored.threadId, db: db)
            try stored.insert(db)
            try ThreadUtils.insertMessageReferences(for: stored, db: db)
        }
        return stored
    }

    @Test("Gmail: the search from each email stays on its side of the forward")
    func searchStaysOnItsSide() throws {
        let (pool, directory) = try makePool()
        defer { TestDatabaseTeardown.retire(pool: pool, directory: directory) }
        let s1 = try store(source, in: pool)
        let s2 = try store(sourceReply, in: pool)
        let f1 = try store(forward, in: pool)
        let r1 = try store(forwardReply, in: pool)
        #expect(s1.computedThreadId == s2.computedThreadId)
        #expect(f1.computedThreadId == r1.computedThreadId)
        #expect(f1.computedThreadId != s1.computedThreadId)

        let fromSource = try Set(ThreadDetection.related(to: s1, in: pool).messages.map(\.id))
        let fromForward = try Set(ThreadDetection.related(to: f1, in: pool).messages.map(\.id))
        let fromForwardReply = try Set(ThreadDetection.related(to: r1, in: pool).messages.map(\.id))
        #expect(fromSource == [s2.id])
        #expect(fromForward == [r1.id])
        #expect(fromForwardReply == [f1.id])
    }
}
