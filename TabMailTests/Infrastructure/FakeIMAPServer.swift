/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
@testable import TabMail
#if canImport(Glibc)
import Glibc
#endif

/// A minimal IMAP4rev1 server for provider-level tests, adapted from
/// `IMAPTestServer.swift` in the SwiftMail fork's `Tests/SwiftIMAPTests/`
/// (github.com/TabMail/SwiftMail).
/// Uses POSIX sockets directly because `Network.framework`'s NWListener has
/// known issues in the iOS simulator.
///
/// Differences from the SwiftMail reference:
/// - Accepts an in-memory `[Message]` array instead of loading from a Maildir.
/// - BODYSTRUCTURE builder will grow to emit nested `message/rfc822` parts as
///   test coverage expands. Today it emits single-part
///   BODYSTRUCTURE for flat messages only — enough to prove the IMAPProvider
///   round-trip works against a fake server on localhost:ephemeral-port.
///
/// Wire format references (for every response this server emits):
/// - RFC 3501 §6.4.5 (FETCH), §7.4.2 (FETCH response), §7.1 (OK/BAD/NO/BYE)
/// - RFC 9051 (IMAP4rev2)
/// - RFC 2087 (QUOTA), RFC 2177 (IDLE) — if/when added
///
/// Discipline: do NOT invent response shapes. Every literal below is checked
/// against the cited RFC sections in `TabMailTests/Fixtures/README.md`.
final class FakeIMAPServer: @unchecked Sendable {
    struct Message: Sendable {
        let uid: Int
        let raw: Data            // full RFC 2822 message bytes (must use CRLF line endings)
        let subject: String
        let from: String
        let to: String
        let date: String          // RFC 2822 Date header value
        let internalDate: String  // IMAP format: "DD-Mon-YYYY HH:MM:SS +ZZZZ"
        let messageID: String
        let contentType: String
        let charset: String
        let body: Data
        let headerData: Data
        /// When set, the fake server emits this raw BODYSTRUCTURE literal
        /// instead of its auto-generated flat single-part structure. Used by
        /// tests that need multipart or nested `message/rfc822` BODYSTRUCTURE
        /// shapes.
        /// The literal must be a valid RFC 3501 §7.4.2 body-type-1part or
        /// body-type-mpart — no outer parentheses added by the server.
        let customBodystructure: String?
        /// When set, requests for `BODY[N]` / `BODY.PEEK[N]` look up the raw
        /// bytes here (keyed by section string, e.g. `"1"`, `"2"`, `"2.1"`).
        /// Falls back to slicing `body` only when nil.
        let partBodies: [String: Data]?
        /// When set, the fake server emits this raw ENVELOPE literal instead of
        /// its auto-generated one, which carries only From and To. Used by tests
        /// that need named Cc/Bcc mailboxes or groups. The literal must be a
        /// valid RFC 3501 §7.4.2 envelope, outer parentheses included; a group
        /// starts with a NIL-host address naming it and ends with an all-NIL one.
        var customEnvelope: String? = nil

        /// The same message with a different server-side `INTERNALDATE`.
        ///
        /// Needed because `makeMessage(uid:rfc822Text:)` DERIVES `internalDate` from
        /// the `Date:` header, so a fixture whose `Date:` is deliberately
        /// unparseable also loses the timestamp UID SEARCH windows on
        /// (`honorSearchDateCriteria`). Setting it back here keeps the message
        /// findable by a date-range SEARCH while its envelope date stays broken —
        /// which, paired with `suppressFetchInternalDate(in:uids:)`, is the wire
        /// shape where the SERVER covers a message the CLIENT cannot materialise.
        func replacingInternalDate(_ internalDate: String) -> Message {
            Message(
                uid: uid,
                raw: raw,
                subject: subject,
                from: from,
                to: to,
                date: date,
                internalDate: internalDate,
                messageID: messageID,
                contentType: contentType,
                charset: charset,
                body: body,
                headerData: headerData,
                customBodystructure: customBodystructure,
                partBodies: partBodies,
                customEnvelope: customEnvelope
            )
        }

        func replacingUID(_ uid: Int) -> Message {
            Message(
                uid: uid,
                raw: raw,
                subject: subject,
                from: from,
                to: to,
                date: date,
                internalDate: internalDate,
                messageID: messageID,
                contentType: contentType,
                charset: charset,
                body: body,
                headerData: headerData,
                customBodystructure: customBodystructure,
                partBodies: partBodies,
                customEnvelope: customEnvelope
            )
        }
    }

    /// One queued injected failure: skip this many further matches of the
    /// fragment before firing, then respond with `message` (default: the
    /// original generic "Injected test failure" text). The optional custom
    /// message lets a test manufacture a server-reported error whose text a
    /// production classifier keys off (e.g. `max_userip_connections=N`,
    /// ADR-IOS-061 item B/R8-F2's limit-retry path) without needing a real
    /// server that actually enforces a connection cap.
    private struct InjectedFailure {
        var skip: Int
        let message: String
        /// Two-tier fuzzer (Testing Rule 11) seam — see
        /// `killConnectionOnNextCommand(containing:)`'s doc comment.
        var killConnection: Bool = false
        /// `failEveryCommand(containing:message:)`: answers every match, never
        /// consumed, until `stopFailingCommands(containing:)`.
        var persistent: Bool = false
        /// The tagged status the injected failure answers with: "NO" or "BAD".
        var status: String = "NO"
        /// Instead of a tagged answer, these bytes alone: a malformed answer
        /// the client's response parser fails on.
        var malformedAnswer: String? = nil
        /// When set, the failure matches only while this mailbox is selected.
        var mailbox: String? = nil
    }

    /// One deterministic mailbox reset applied only after the matching
    /// command's successful response has been written to the client. This
    /// models an epoch change at an await boundary without pausing either
    /// side of the socket.
    private struct PostResponseMailboxReset {
        let commandFragment: String
        let mailbox: String
        let uidValidity: Int
        let messages: [Message]
        let flagsByUID: [Int: Set<String>]
    }

    private enum MoveFailureAfterCommit {
        case none
        /// The server changed mailbox state, supplied no trustworthy mapping,
        /// then ended UID MOVE with tagged NO. `committedMemberLimit` caps how
        /// many of the requested members were actually committed — `nil` means
        /// all of them, which is the shape every caller before #115 round 4b
        /// used; a value of N models RFC 6851 §3.3's genuinely PARTIAL move,
        /// where some members changed mailbox and the rest did not.
        case possiblePartialCompletion(committedMemberLimit: Int?)
        /// The server supplied an untagged COPYUID for the changed state, then
        /// ended UID MOVE with tagged NO.
        case verifiedPartialCompletion
    }

    struct QResyncMailbox {
        var epoch: Int
        var highestModSeq: Int
        var modSeqByUID: [Int: Int]
        var flagsByUID: [Int: Set<String>]
        var expunged: [(uid: Int, modSeq: Int)] = []
        var maxUID: Int
        /// The modseq at which each message was first seen.
        var addedModSeq: [Int: Int] = [:]
    }

    private struct State {
        var messagesByMailbox: [String: [Message]]
        var flagsByMailbox: [String: [Int: Set<String>]] = [:]
        var commandLog: [String] = []
        /// The same commands, by connection (its fd), in order.
        var commandLogByConnection: [Int32: [String]] = [:]
        /// Parallel to `commandLog`: the mailbox the command's connection had
        /// selected when the command arrived (nil: none).
        var commandMailboxLog: [String?] = []
        var injectedFailureCountdowns: [String: [InjectedFailure]] = [:]
        var consumedInjectedFailureCount = 0
        /// `setStatusStaleUntilNoop`: each connection's STATUS answers as of its
        /// last NOOP (or its first STATUS), per mailbox and attribute list.
        var statusStaleUntilNoop = false
        var staleStatusByFd: [Int32: [String: String]] = [:]
        /// `setMaxLoggedInSessions`: a LOGIN past this many live sessions is
        /// refused with Dovecot's connection-limit wording. Nil = no limit.
        var maxLoggedInSessions: Int?
        /// `refuseNextLogins`: how many coming LOGINs are refused with the same
        /// wording whatever the live count, so a retry after an eviction is
        /// refused too (a slot taken by another client meanwhile).
        var forcedLoginRefusals = 0
        var refusedLoginCount = 0
        var postResponseMailboxResets: [PostResponseMailboxReset] = []
        /// Mailboxes SELECT must reject as gone. Value = whether the NO
        /// response carries the RFC 5530 `[NONEXISTENT]` response code (the
        /// "hint" shape) or is a plain unstructured NO (the non-RFC-5530
        /// shape some real servers send). LIST also excludes these names
        /// regardless of shape — the LIST probe is the authority either way.
        var deletedMailboxes: [String: Bool] = [:]
        /// Mailboxes LIST omits while they still fully EXIST — SELECT works,
        /// `UID MOVE` into them works, `STATUS` works. The standards-valid
        /// shape `deletedMailboxes` cannot express (GitHub #115): RFC 4314 §4
        /// makes the `l` lookup right that governs LIST visibility independent
        /// of the `i` insert right a MOVE target needs, and RFC 9051 §6.3.9
        /// lets a server silently ignore a LIST pattern under a tagged OK. So
        /// "the exact-name LIST did not return it" and "it is gone" are
        /// different states, and only this seam produces the first without the
        /// second. Empty for every pre-existing test.
        var listHiddenMailboxes: Set<String> = []
        /// Hierarchy delimiter on every LIST line and in the NAMESPACE reply.
        /// "/" for every pre-existing test.
        var hierarchyDelimiter = "/"
        /// Personal namespace prefix in the NAMESPACE reply (for example
        /// `"INBOX."` on a server that keeps every folder under INBOX). Empty
        /// for every pre-existing test.
        var personalNamespacePrefix = ""
        /// RFC 6154 special-use attributes per mailbox (for example `\Sent`).
        /// `onPlainList` decides whether a plain LIST carries them too, or only
        /// a `LIST ... RETURN (SPECIAL-USE)` (RFC 6154 §2 makes the plain-LIST
        /// copy a MAY). Empty for every pre-existing test.
        var specialUseAttributes: [String: (attribute: String, onPlainList: Bool)] = [:]
        /// When set, SELECT/EXAMINE and APPEND refuse a mailbox that does not
        /// exist (`NO [TRYCREATE]` for APPEND, RFC 3501 §6.3.11), as a real
        /// server does; CREATE is then the only way to make one. Off for every
        /// pre-existing test, where any name SELECTs and APPEND makes it.
        var requireExistingMailboxes = false
        /// When set, ENVELOPE carries the message's own In-Reply-To (RFC 3501
        /// §7.4.2), read from its stored header, as a real server reports it. Off
        /// for every pre-existing test, whose envelopes carry NIL there.
        var envelopeCarriesInReplyTo = false
        /// Per-mailbox UIDVALIDITY reported by SELECT/EXAMINE (RFC 3501
        /// §2.3.1.1). Missing entry defaults to 1 — every pre-existing test
        /// relies on that fixed value, so this is purely additive. ADR-IOS-060
        /// residual-closure tests (`setUidValidity`) bump it to simulate a
        /// server-side mailbox reset without this fake needing to model full
        /// mailbox recreation (message list churn is separately simulated via
        /// `setMessages`).
        var uidValidityByMailbox: [String: Int] = [:]
        /// CONDSTORE/QRESYNC (RFC 7162) model, used when the fake advertises
        /// `CONDSTORE` or `QRESYNC`: per mailbox, each message's MODSEQ and the
        /// expunge log. It is brought up to date lazily, at every STATUS, SELECT
        /// and MODSEQ-carrying FETCH, by diffing the mailbox against the last
        /// observation: a new or re-flagged message and an expunge each get the
        /// next modseq (one bump per observation), so ANY mutation path — a test
        /// seam, STORE, EXPUNGE, MOVE, APPEND — raises it, and it never
        /// decreases. A client cannot tell this from a server assigning modseqs
        /// at mutation time. Reset (the history dropped) when the mailbox's
        /// UIDVALIDITY changes. (Before #755 a CONDSTORE-only fake kept a
        /// per-mailbox fingerprint counter instead; its STATUS answers were the
        /// same, one bump per observed change.)
        var qresyncByMailbox: [String: QResyncMailbox] = [:]
        /// `setUidValidity(_:for:highestModSeq:)`: the HIGHESTMODSEQ the next
        /// epoch's model starts at, in place of one past the old epoch's.
        var qresyncModSeqStartByMailbox: [String: Int] = [:]
        /// Mailboxes whose expunges do not raise HIGHESTMODSEQ (RFC 7162 lets a
        /// CONDSTORE-only server do so: only MESSAGES shows them).
        var expungeKeepsHighestModSeqMailboxes: Set<String> = []
        /// UIDs a mailbox's UID SEARCH leaves out although they are present (a
        /// server answering from a stale index).
        var searchOmittedUIDsByMailbox: [String: Set<Int>] = [:]
        /// A compact `* ESEARCH … UID ALL <set>` answer every UID SEARCH in the
        /// mailbox gets instead of its real one (an overbroad server answer).
        var searchAnswerAllByMailbox: [String: String] = [:]
        /// A FETCH answer that also carries a conflicting record: after the
        /// record of `templateUID`, a copy of it at sequence `sequence` with UID
        /// `uid` (a faulty server naming two UIDs for one slot). Per mailbox.
        var conflictingFetchRecordByMailbox: [String: (templateUID: Int, sequence: Int, uid: Int)] = [:]
        /// `ENABLE CONDSTORE` is answered with an empty `* ENABLED`.
        var ignoresEnableCondStore = false
        /// `setLine(bytesPerSecond:roundTrip:)`: nil = no pace. `lineFreeAt`: when the bytes given to it are through.
        var line: (bytesPerSecond: Double, roundTrip: TimeInterval)?
        var lineFreeAt = Date.distantPast
        var namedHeaderAnswer = NamedHeaderAnswer.asAsked
        /// Every `ENABLE CONDSTORE` by connection and every `SELECT … (CONDSTORE)`.
        var enableCondStoreCountByConnection: [Int32: Int] = [:]
        /// Every ENABLE a connection sent after a SELECT (refused, RFC 5161 §3.1).
        var enableInSelectedStateCount = 0
        var condStoreSelectCount = 0
        /// Every `UID FETCH … (CHANGEDSINCE n)` answered.
        var changedSinceFetchCount = 0

        /// STATUS attributes a mailbox's answer leaves out (a server may omit one).
        var statusOmittedAttributesByMailbox: [String: Set<String>] = [:]
        /// Mailboxes whose QRESYNC SELECT reports no FETCH for messages added
        /// since the client's modseq (RFC 7162 §3.2.5.1 requires flag changes and
        /// expunges only).
        var qresyncOmitsArrivalsMailboxes: Set<String> = []
        /// Mailboxes whose SELECT answers `[NOMODSEQ]` (no modseqs kept).
        var noModSeqMailboxes: Set<String> = []
        /// Mailboxes whose `VANISHED (EARLIER)` reports every UID up to the
        /// highest ever seen, not only the expunged ones (a server without an
        /// exact expunge history; RFC 7162 §3.2.5 lets it send a superset).
        var lossyExpungeHistoryMailboxes: Set<String> = []
        /// `ENABLE QRESYNC` is answered with an empty `* ENABLED` (not acknowledged).
        var ignoresEnableQResync = false
        /// Every `ENABLE QRESYNC` a connection sent, by connection (its fd), and
        /// every QRESYNC SELECT answered, by connection: the wire oracle for
        /// "QRESYNC is enabled once per session, on one connection only".
        var enableQResyncCountByConnection: [Int32: Int] = [:]
        var qresyncSelectCountByConnection: [Int32: Int] = [:]
        /// SELECT with a QRESYNC parameter on a connection that never enabled it
        /// (answered BAD, RFC 7162 §3.2.5).
        var qresyncSelectWithoutEnableCount = 0
        /// Mailboxes whose SELECT/EXAMINE response OMITS the
        /// `* OK [UIDVALIDITY n]` line entirely (T1.2b, `suppressSelectUidValidity`).
        /// RFC 3501 §6.3.1 says a server SHOULD send it, not MUST, and SwiftMail
        /// therefore defaults `Mailbox.Selection.uidValidity` to `UIDValidity(0)` —
        /// so this models the one wire shape that can hand the app a `0` and let
        /// it be mistaken for a real epoch. Empty for every pre-existing test.
        var selectUidValiditySuppressed: Set<String> = []
        /// Mailboxes whose SELECT/EXAMINE response OMITS the
        /// `* OK [UIDNEXT n]` line entirely (`suppressSelectUidNext`). The
        /// exact sibling of `selectUidValiditySuppressed`, for the exact same
        /// reason: RFC 3501 §6.3.1 lists UIDNEXT among SELECT's REQUIRED OK
        /// untagged responses and §2.3.1.1 types it `nz-number`, so a server
        /// omitting it is NONCONFORMING and `0` is not a value any conformant
        /// server can send — yet SwiftMail defaults
        /// `Mailbox.Selection.uidNext` to `UID(0)`, so omission is the only
        /// deterministic way to produce the "the server did not say" wire
        /// shape. Empty for every pre-existing test.
        var selectUidNextSuppressed: Set<String> = []
        /// Mailboxes whose SELECT/EXAMINE omits `* n EXISTS` (#755,
        /// `suppressSelectExists`): NONCONFORMING (RFC 3501 §6.3.1 REQUIRES it);
        /// SwiftMail reads the omission as `messageCount == 0`.
        var selectExistsSuppressed: Set<String> = []
        /// Mailboxes whose SELECT/EXAMINE reports this EXISTS count instead of
        /// the real one (#755, `setSelectExists`): a server whose count is wrong
        /// (an explicit `* 0 EXISTS` while messages are present).
        var selectExistsOverride: [String: Int] = [:]
        var selectExistsOverrideUses: [String: Int] = [:]
        /// Mailboxes whose SELECT/EXAMINE reports this HIGHESTMODSEQ instead of
        /// the model's (#755 boundary values, `setSelectHighestModSeq`).
        var selectHighestModSeqOverride: [String: UInt64] = [:]
        /// Mailboxes whose SELECT/EXAMINE omits the HIGHESTMODSEQ line without
        /// sending NOMODSEQ (#755, `suppressSelectHighestModSeq`).
        var selectHighestModSeqSuppressed: Set<String> = []
        /// T3.4 — source UIDs this server COPIES normally but deliberately
        /// leaves OUT of its `COPYUID` response code. RFC 4315 §3 makes sending
        /// `COPYUID` a MAY, so a real UIDPLUS server withholding it (for some
        /// or all of a set) is conformant, and the app must treat an unreported
        /// member as unproven rather than as copied. Withholding EVERY member
        /// leaves nothing to report, and the response code is then omitted
        /// entirely — the shape a non-UIDPLUS server always produces. Empty for
        /// every pre-existing test.
        var copyUidWithheldSourceUIDs: Set<Int> = []
        /// G1 — this server writes the DESTINATION half of its `COPYUID`
        /// response code in DESCENDING order while the source half stays
        /// ascending, i.e. it states a correspondence that positional pairing
        /// gets exactly backwards. `CopyUID.init(nio:)` zips the two expanded
        /// lists POSITIONALLY and checks only their cardinality, so nothing
        /// downstream can detect the swap from the parsed mapping alone — the
        /// app must refuse the ORDERING. `false` for every pre-existing test.
        var copyUidDestinationsDescending = false
        /// Round-4 H3 — this server COMMITS the copy and answers with a tagged
        /// `OK`, but the `COPYUID` response code it attaches states one MORE
        /// destination UID than source UID. That is exactly the shape
        /// `CopyUID.init(nio:)` rejects with
        /// `IMAPError.commandFailed("COPYUID source/destination cardinality
        /// mismatch: …")`, and it is the ONLY way to reach that throw from the
        /// wire — the other two throw sites need an inverted range or a
        /// >1,000,000-UID expansion. It models a nonconforming server whose copy
        /// PROVABLY HAPPENED (RFC 3501 §6.4.7: an unsuccessful COPY MUST leave
        /// the destination as it was, so a tagged OK is a positive statement)
        /// but whose description of it cannot be parsed. `false` for every
        /// pre-existing test.
        var copyUidCardinalityMismatch = false
        /// Atomic MOVE equivalent of `copyUidWithheldSourceUIDs`. The server
        /// completes UID MOVE but omits these members from the optional
        /// COPYUID response. Empty means ordinary conforming evidence.
        var moveUidWithheldSourceUIDs: Set<Int> = []
        /// Atomic MOVE equivalent of `copyUidCardinalityMismatch`: the move is
        /// committed and tagged OK, but its COPYUID mapping cannot be parsed.
        var moveUidCardinalityMismatch = false
        /// Close the client socket after the next UID MOVE has mutated server
        /// state but before its tagged response is sent. This is the exact
        /// ambiguous-success boundary atomic retry is meant to survive.
        var disconnectAfterUIDMoveCommitCount = 0
        /// Command fragments whose next match is answered in full, then has its
        /// connection closed (the session ends between two commands).
        var closeAfterAnsweringFragments: [String] = []
        /// SwiftMail PR #208's post-completion failure contract. The mutation
        /// lands first; only the evidence accompanying tagged NO differs.
        /// Fires on the NEXT UID MOVE only, then clears (#115): a retry is
        /// served normally, which is what lets a test assert that the queue
        /// CONVERGES after the failure rather than counting commands.
        var moveFailureAfterCommit: MoveFailureAfterCommit = .none
        /// Whether UID SEARCH honours the RFC 3501 §6.4.4 `SINCE` / `BEFORE` date
        /// keys. `false` for every pre-existing test: this fake has always answered
        /// UID SEARCH with the WHOLE mailbox regardless of the window asked for, and
        /// the fixtures that page by date window (`1970 → now`) get the same answer
        /// either way, so flipping the default would be a suite-wide behaviour edit
        /// disguised as a test-infrastructure fix. A fixture whose SUBJECT is the
        /// window — infinite-scroll paging, whose cursor IS the window — opts in via
        /// `honorSearchDateCriteria()`.
        var honorsSearchDateCriteria = false
        /// Whether UID SEARCH honours a `TEXT` search key; see `honorSearchTextCriterion()`. Off by default: the
        /// answer then ignores the key.
        var honorsSearchTextCriterion = false
        /// Whether UID SEARCH honours a `UID <set>` search key (RFC 3501 §6.4.4):
        /// a conforming server answers only UIDs in the set, where `n:*` with the
        /// mailbox's highest UID below `n` still matches that highest UID (§6.4.8,
        /// §9 `seq-number`). `true` by default (#1076): answering outside the set
        /// made catch-up and change-read fixtures fail on a server no real client
        /// meets. An ADVERSARIAL fixture that pins the client's refusal of an
        /// over-broad answer opts out via `ignoreSearchUIDSetCriterion()`.
        var honorsSearchUIDSetCriterion = true
        /// B1 (ADR-IOS-068/D4) — mailboxes whose APPEND is accepted, assigned a
        /// UID and acknowledged normally, but whose tagged OK omits the
        /// `APPENDUID` response code even though this server advertises UIDPLUS.
        /// The exact `COPYUID` twin of `copyUidWithheldSourceUIDs`: RFC 4315 §3
        /// covers both codes with one SHOULD "with limited exceptions", and those
        /// exceptions (a mailbox the client may APPEND to but not SELECT/EXAMINE;
        /// a `UIDNOTSTICKY` mail store) are properties of the MAILBOX, not of the
        /// server or of the attempt — so a fully UIDPLUS-advertising server that
        /// never names an appended message is CONFORMANT. This is the only way to
        /// model "no attempt-correlated identity" while UID EXPUNGE is still
        /// available, which is the combination that makes a wrong address
        /// irreversible. Empty for every pre-existing test.
        var appendUidWithheldMailboxes: Set<String> = []
        /// B1 (ADR-IOS-068/D4) — mailboxes where the appended copy is REMOVED
        /// immediately after the APPEND's tagged OK, modelling a CONCURRENT IMAP
        /// actor (a second TabMail instance, the Thunderbird addon, any other
        /// client) that moves or expunges it in the window between that OK and
        /// this client's next command. **Not a nonconforming server:** RFC 3501
        /// gives a client no exclusivity over a mailbox between two commands, so
        /// every other client's COPY/MOVE/EXPUNGE there is legal. What this makes
        /// deterministic is the RACE, not an illegal response. Empty for every
        /// pre-existing test.
        var vanishAppendedMailboxes: Set<String> = []
        /// Highest UID this server has ever handed to an APPEND that then
        /// vanished, per mailbox. RFC 3501 §2.3.1.1 requires UIDs to ascend
        /// strictly and never be reused within a UIDVALIDITY generation, and a
        /// vanished message is no longer in `messagesByMailbox` to raise the max —
        /// so without this high-water mark a later APPEND would reuse its UID.
        /// Consulted ONLY for mailboxes in `vanishAppendedMailboxes`, so UID
        /// assignment is byte-identical for every pre-existing test.
        var vanishedAppendUidHighWater: [String: Int] = [:]
        /// Opt-in (`enforceUidNonReuse()`): every mailbox's highest UID ever
        /// assigned, so APPEND, MOVE and COPY never hand out a UID a message
        /// that has since left the mailbox once held, and UIDNEXT never goes
        /// back (RFC 3501 §2.3.1.1). `nil`: off, and UID assignment is
        /// byte-identical for every test that does not opt in.
        var uidHighWater: [String: Int]?
        /// Audit round 5 — per-mailbox UIDs whose FETCH records omit the `UID`
        /// data item entirely (`suppressFetchUid(in:uids:)`). RFC 3501 §6.4.8
        /// makes that item MANDATORY in any FETCH response caused by a UID
        /// command, so this is a NONCONFORMING wire shape modelled on purpose:
        /// it is the only way to give the app a `MessageInfo` with a nil `uid`
        /// and prove that an unanswerable probe never retires an operation.
        /// Empty for every pre-existing test.
        var fetchUidSuppressedByMailbox: [String: Set<Int>] = [:]
        /// Per-mailbox UIDs whose FETCH records omit the `INTERNALDATE` data item
        /// (`suppressFetchInternalDate(in:uids:)`). Paired with a fixture whose
        /// `Date:` header is not an RFC 5322 date, this is the wire shape
        /// `IMAPProvider.mapMessageInfo` already refuses — both date sources
        /// unusable — so the SERVER covers the message and the CLIENT cannot
        /// materialise it. Empty for every pre-existing test.
        var fetchInternalDateSuppressedByMailbox: [String: Set<Int>] = [:]
        /// Per-mailbox UIDs for which FETCH emits NO record at all
        /// (`suppressFetchRecord(in:uids:)`) — the SHORT FETCH already observed in
        /// production as the `[IMAP-FETCH-GAP]` diagnostic: `SELECT` reports N
        /// messages, the FETCH over a range covering all N returns fewer than N.
        /// Empty for every pre-existing test.
        var fetchRecordSuppressedByMailbox: [String: Set<Int>] = [:]
        /// The mailboxes in which such a UID's flags are sent, and nothing else of it.
        var flagsForSuppressedRecords: Set<String> = []
        /// `injectUnsolicitedFetch(in:uid:flags:)`: one extra untagged FETCH
        /// (UID and FLAGS) sent with the next FETCH in the mailbox, whatever it asked.
        var unsolicitedFetchByMailbox: [String: [Int: [String]]] = [:]
        /// The same, sent after the answers that were asked for.
        var unsolicitedFetchAfterByMailbox: [String: [Int: [String]]] = [:]
        /// `holdListingFetches(in:overRecords:)`: per mailbox, the record count
        /// above which a flags-only FETCH is held.
        var listingHoldByMailbox: [String: Int] = [:]
        /// Per mailbox, how many times its held listing FETCHes were let go
        /// (`releaseListingFetches(in:)`): a held FETCH answers once the count
        /// passes the one it was held at.
        var listingReleasesByMailbox: [String: Int] = [:]
        /// Flags-only FETCHes answered in each mailbox, with how many records each matched.
        var listingFetchSizesByMailbox: [String: [Int]] = [:]
        /// Per-mailbox ESEARCH data for the next UID SEARCHes, in order
        /// (`answerNextUIDSearch(in:all:)`, `answerNextUIDSearch(in:esearchData:)`):
        /// each is sent as `* ESEARCH (TAG …) UID <data>` and consumed. Empty for
        /// every pre-existing test.
        var compactUIDSearchAnswersByMailbox: [String: [String?]] = [:]
        var compactUIDSearchAnswersServed = 0
        /// Invariant test layer (2026-07-16) — wrong-message wire oracle,
        /// deliverable 1. The rfc822 Message-ID(s) the CURRENT test's user
        /// intention(s) target, registered via `expectMutation(rfc822MessageId:)`.
        /// OPT-IN: while this stays empty (every pre-existing test — nothing
        /// before this addition ever calls the registration API), every
        /// mutating-command check below is a single `isEmpty` branch — zero
        /// behavioral change to the other ~7,900 tests.
        var expectedMutationRfcs: Set<String> = []
        /// Every wrong-message violation recorded so far: a mutating command
        /// (STORE/MOVE/COPY/EXPUNGE) resolved its target UID to a CURRENT
        /// occupant whose Message-ID was not in `expectedMutationRfcs` at
        /// that instant.
        var wrongMessageViolations: [WrongMessageViolation] = []
        /// Two-tier fuzzer (Testing Rule 11), tier-1 invariant (d) — fds that
        /// have completed a successful LOGIN and have not since sent LOGOUT
        /// (or had their socket closed). A connection `IMAPProvider` creates
        /// but then loses track of WITHOUT logging out (the leak class R6-1
        /// Part 2 / R8-F1 fix) stays in this set forever — `liveSessionCount()`
        /// is the oracle a fuzz round asserts drops to 0 once every
        /// `IMAPProvider` connection lane has been torn down.
        ///
        /// R12-F1 CORRECTION: this set is cleared by `closeClientFd` the
        /// instant ANY close happens — a clean LOGOUT and an abandoned
        /// session's own socket EOF-closing (the class R11-H2 fixed) are
        /// INDISTINGUISHABLE to `liveSessionCount()`, which reads 0 either
        /// way once the fd is gone. It genuinely catches a *different*, still
        /// real leak class (a connection whose socket is STILL OPEN and
        /// still logged in, nothing ever having closed it at all — e.g. a
        /// pool slot the provider still thinks is live). The abandoned-and-
        /// already-disconnected class needs `sessionsEndedWithoutLogout`
        /// below, which is NOT cleared on close — see that field's and
        /// `closeClientFd`'s doc comments.
        var loggedInFds: Set<Int32> = []
        /// The most sessions logged in at once since the last
        /// `resetPeakSessionCount()`.
        var peakLoggedIn = 0
        /// R12-F1: every fd that has EVER completed a successful LOGIN —
        /// unlike `loggedInFds` above (which `closeClientFd` unconditionally
        /// clears on ANY close, logout or not), this one is only consulted
        /// (and removed) inside `closeClientFd` itself, at the moment the fd
        /// is actually torn down, so it still reads "yes, this fd logged in"
        /// even for a session that jumped straight from LOGIN to socket-EOF
        /// with no LOGOUT in between — the abandoned-session class
        /// `liveSessionCount()` cannot see (its doc comment above).
        var everLoggedInFds: Set<Int32> = []
        /// The fd of the session whose LOGIN was accepted last;
        /// `dropLastLoggedInSession()` ends it.
        var lastLoggedInFd: Int32?
        /// R12-F1: every fd whose LOGOUT command was actually processed
        /// (set in the `LOGOUT` command handler, consulted+removed in
        /// `closeClientFd`) — the "ended cleanly" half of the
        /// `sessionsEndedWithoutLogout` predicate.
        var loggedOutFds: Set<Int32> = []
        /// R12-F1 exclusions: fds whose upcoming close is TEST-INITIATED, not
        /// something a production leak could ever trigger for a real
        /// abandoned session. Marked BEFORE the actual close in exactly two
        /// seams (audited — see `sessionsEndedWithoutLogout`'s doc comment
        /// for why each is excluded): `killConnectionOnNextCommand`'s kill
        /// branch, and `stop()`'s test-teardown sweep. Consulted+removed in
        /// `closeClientFd`.
        var testInitiatedCloseFds: Set<Int32> = []
        /// Client fds currently inside an IDLE command (set when IDLE is
        /// answered, cleared on DONE). `endIdleSessionsFromServer()` ends them.
        var idlingFds: Set<Int32> = []
        /// R12-F1 (Round 12 finding F1) — the wire-level "abandoned logged-in
        /// session" oracle. `liveSessionCount()` (`loggedInFds.count` above)
        /// cannot distinguish "logged out cleanly" from "abandoned, then the
        /// transport eventually tore down" — both clear `loggedInFds` via
        /// `closeClientFd`, so `liveSessionCount() == 0` passes even with
        /// R11-H2's fix reverted. This counter is MONOTONIC (never reset,
        /// never self-heals) and increments in `closeClientFd` exactly when a
        /// session reached LOGIN and closed WITHOUT ever receiving LOGOUT —
        /// EXCLUDING the two test-initiated closes tracked in
        /// `testInitiatedCloseFds` above. Exposed via `abandonedSessionCount()`.
        ///
        /// ⚠️ SOUND ONLY IN CHURN-FREE (deterministic) ENVIRONMENTS — R12
        /// verification-pass finding: under fault/latency injection,
        /// SwiftMail's TRANSPARENT RECONNECT layer ("Channel is nil,
        /// re-establishing…" / "not authenticated; re-authenticating…")
        /// legitimately opens N channels over one `IMAPServer` object's life
        /// and silently closes every superseded channel WITHOUT a LOGOUT
        /// line — a mid-life re-auth channel that completed LOGIN and was
        /// then replaced increments this counter even though the OBJECT was
        /// never abandoned (it logs out later, on a newer channel). So the
        /// pool FUZZER must NOT assert on this counter (it false-positives
        /// at a seed-dependent rate); it uses the client-side
        /// object-lifecycle oracle instead (`IMAPProvider`'s
        /// `serverCreatedTestHook`/`logoutAttemptTestHook` + the fuzzer's
        /// `CreatedServerRegistry`: every created instance must mark a
        /// disposition (logout attempt / explicit proved-dead drop) before
        /// it deinits — instance-identity-based,
        /// immune to channel churn). This counter remains load-bearing in
        /// the DETERMINISTIC R11-H2 pin (`IMAPProviderPoolInvariantTests`),
        /// which runs with no injection and therefore no reconnect churn.
        var sessionsEndedWithoutLogout = 0
        /// Round 9 item D (NO-LOGOUT-WHILE-HELD oracle): the fd every LOGOUT
        /// command arrives on, in wire order. Supplementary wire-level
        /// evidence — the suite's PRIMARY detection for this oracle is
        /// client-side (`IMAPProvider`'s `beforeLogoutTestHook`, which fires
        /// with the exact `IMAPServer` instance about to be logged out,
        /// checked against a full-body holder registry): correlating a raw
        /// fd back to a specific client-side instance would need either a
        /// brittle accept/LOGIN ordering assumption (concurrent connection
        /// creations can complete LOGIN out of order) or protocol-level
        /// changes to this fake outside what a real IMAP server would do —
        /// both worse than the client-side seam for a false-positive-free
        /// oracle. Kept for diagnostics (a violation's surrounding context)
        /// and as a building block for any future wire-only oracle.
        var logoutFdLog: [Int32] = []
        /// Owner-directed adversarial fuzzer addendum (Testing Rule 11):
        /// seeded per-command latency injection. `nil` (the default) means
        /// off — zero behavioral change for every pre-existing test. When
        /// installed via `setSeededLatencyInjection`, EVERY command reply is
        /// delayed by a seeded random amount, weighted toward LOGIN/NOOP —
        /// the commands whose real round-trip HOSTS the pool's known narrow
        /// windows (`createServer()`'s connect+LOGIN RTT; the liveness-check
        /// /keepalive NOOP RTT) — turning a lottery-rare race into a
        /// routinely-reproducible one via REAL latency, not a pause hook.
        var latencyInjection: LatencyInjection?
        /// Command fragment (uppercased) → seconds to hold the NEXT matching
        /// command's response, one entry per match. See `stallNextCommand`.
        var stalls: [String: [Double]] = [:]
        /// `holdNextCommand(containing:)`: armed fragments, and whether one is held now.
        var heldGates: [String: Bool] = [:]
        var heldGateReleased: Set<String> = []
        /// Answers for held commands that are refused instead of carried out.
        var heldGateRefusals: [String: String] = [:]
        /// Set by `stop()`: a held command is let go so its handler can end.
        var heldGatesAbandoned = false
        /// How many requests a hold has stopped so far (`holdNextCommand`,
        /// `holdListingFetches`), and how many of those have since answered:
        /// `holdsStarted()`, `heldRequestsInProgress()`.
        var holdsStarted = 0
        var holdsFinished = 0
        /// How many malformed answers (`answerNextCommandWithOverLimitLiteral`,
        /// `answerNextCommandUndecodable`) the server began to send.
        var malformedAnswersSent = 0
        /// Like `stalls`, but the hold ends the session as soon as the client
        /// closes the connection. See `stallNextCommandWatchingClient`.
        var watchedStalls: [String: [Double]] = [:]
        /// Seconds to hold the answer to the NEXT IDLE `DONE`, one entry per
        /// DONE. See `delayNextIdleDoneReply`.
        var idleDoneReplyDelays: [Double] = []
        /// `holdGreetings()` is in place: new connections wait on `greetingGate`.
        var greetingsHeld = false
        /// Connections that waited for their greeting under a hold.
        var heldGreetingCount = 0
        /// Every connection accepted since `start()`.
        var acceptedConnectionCount = 0
    }

    /// See `State.latencyInjection`'s doc comment.
    private struct LatencyInjection {
        var rng: SplitMix64
        let maxMilliseconds: Int
    }

    /// One wrong-message wire oracle hit (invariant test layer, deliverable
    /// 1). Motivating history: ADR-IOS-061's Round-2 nil-stamp regression let
    /// an OLD-epoch token UID execute a STORE against whatever NEW-epoch
    /// message the reaction's resync had since planted at that UID — a unit
    /// test pinning the stamp function's mechanism stayed green throughout,
    /// because it never drove a mutating command against a live decoy. This
    /// oracle is that missing "did a mutation ever land on the wrong
    /// message" check, made mechanical instead of relying on every test
    /// author to hand-write `server.flags(in:uid:)`/`server.messageIDs(in:)`
    /// assertions (see `UIDValidityResetReactionTests
    /// .barrierE2EGestureSurvivesPurgeAndExecutesPostResync`, which does
    /// exactly that by hand today).
    struct WrongMessageViolation: Sendable, CustomStringConvertible {
        let command: String
        let mailbox: String
        let uid: Int
        let expectedRfcs: Set<String>
        let actualRfc: String

        var description: String {
            "[FakeIMAPServer oracle] \(command) mailbox=\(mailbox) uid=\(uid) mutated rfc822MessageId=\"\(actualRfc)\" — NOT in expected set \(expectedRfcs.sorted())"
        }
    }

    /// One epoch-stamp oracle hit (invariant test layer, T4.S6b / INV-2): a local
    /// row claims UID `uid` of `mailbox`, but the mailbox's CURRENT occupant of that
    /// UID is a different message.
    ///
    /// This is the same shape as `WrongMessageViolation` one step EARLIER in the
    /// causal chain. That oracle catches a mutation that has already landed on the
    /// wrong message; this one catches the state from which such a mutation is
    /// merely waiting for its first gesture — a folder carrying an epoch while its
    /// rows belong to a different numbering.
    struct EpochStampViolation: Sendable, CustomStringConvertible {
        let mailbox: String
        let uid: Int
        let localRfc: String
        let serverRfc: String

        var description: String {
            "[FakeIMAPServer oracle] epoch stamp mailbox=\(mailbox) uid=\(uid) local rfc822MessageId=\"\(localRfc)\" but the server serves \"\(serverRfc)\" at that UID"
        }
    }

    let host: String
    let username: String
    let password: String
    private(set) var port: Int

    /// Wire-order CAPABILITY tokens this server advertises, both in the
    /// connection greeting and the `CAPABILITY` command response. Defaults
    /// to the original hardcoded set. SPEC-B4 constructs a server WITHOUT
    /// `MOVE`/`UIDPLUS` to force SwiftMail's COPY+STORE+EXPUNGE fallback
    /// (RFC 6851 — see `IMAPServer+Manipulation.swift`'s `move` in the
    /// pinned SwiftMail fork).
    static let defaultCapabilities = ["IMAP4rev1", "AUTH=PLAIN", "LITERAL+", "ID", "NAMESPACE", "UIDPLUS", "MOVE", "IDLE"]
    /// Its own lock: read inside and outside `withState`.
    private let capabilitiesLock = NSLock()
    private var advertisedCapabilities: [String]
    private var capabilities: [String] {
        capabilitiesLock.lock()
        defer { capabilitiesLock.unlock() }
        return advertisedCapabilities
    }

    /// Test seam: what the server advertises from now on (a server upgraded or
    /// downgraded between sessions). A session already open keeps what it read.
    func setCapabilities(_ capabilities: [String]) {
        capabilitiesLock.lock()
        defer { capabilitiesLock.unlock() }
        advertisedCapabilities = capabilities
    }

    /// The per-message modseq model is kept when either is advertised.
    private var modelsModSeqs: Bool {
        let advertised = capabilities
        return advertised.contains("CONDSTORE") || advertised.contains("QRESYNC")
    }

    private var listenFd: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    /// Accepts connections and closes the listening socket. `LoopbackServerPortTests` holds it up.
    let queue = DispatchQueue(label: "FakeIMAPServer")
    private let stateLock = NSLock()
    private var state: State
    private var clientFds: [Int32] = []
    /// Entered while `holdGreetings()` is in place; see there.
    private let greetingGate = DispatchGroup()

    init(
        host: String = "localhost", port: Int = 0, username: String = "testuser", password: String = "testpass",
        capabilities: [String] = FakeIMAPServer.defaultCapabilities, messages: [Message]
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.advertisedCapabilities = capabilities
        self.state = State(messagesByMailbox: ["INBOX": messages])
    }

    init(
        host: String = "localhost", port: Int = 0, username: String = "testuser", password: String = "testpass",
        capabilities: [String] = FakeIMAPServer.defaultCapabilities, mailboxes: [String: [Message]]
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.advertisedCapabilities = capabilities
        self.state = State(messagesByMailbox: mailboxes)
    }

    private func withState<T>(_ body: (inout State) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body(&state)
    }

    // MARK: - Client fd lifecycle (exactly-once close)

    /// `clientFds` is touched from three contexts (the accept source's
    /// `queue`, each client's global-queue `handleClient`, and `stop()`'s
    /// caller thread) — every access goes through `stateLock`. More
    /// importantly, close is EXACTLY-ONCE: `handleClient` used to `close(fd)`
    /// directly on LOGOUT/EOF while `stop()` later closed every fd still in
    /// `clientFds` — a double close. When the kernel had re-used the fd
    /// number in between (e.g. for one of GRDB's GUARDED SQLite descriptors),
    /// the second `close` raised `EXC_GUARD` and killed the whole test host
    /// (observed repeatedly once a test disconnected its provider mid-test
    /// and kept doing GRDB work before `stop()`). Untracking under the lock
    /// BEFORE closing makes whichever side arrives second a no-op.
    ///
    /// Only the connection's own `handleClient` closes its fd; `stop()` shuts
    /// the socket down instead (`shutdownAllClientFds`). A `stop()` that
    /// closed the fd freed its NUMBER while the connection's thread could
    /// still be answering (a stalled command, `stallNextCommand`): the number
    /// went to a socket of a later test, the late answer was written into it
    /// and the thread went on reading that socket's commands (seen
    /// 2026-11-16: a stalled SELECT's `A008 OK` reached the next test's change
    /// connection as an unknown tag).
    private func trackClientFd(_ fd: Int32) {
        stateLock.lock()
        clientFds.append(fd)
        stateLock.unlock()
    }

    /// Close `fd` iff it is still tracked. Returns silently otherwise.
    private func closeClientFd(_ fd: Int32) {
        stateLock.lock()
        let wasTracked = clientFds.contains(fd)
        clientFds.removeAll { $0 == fd }
        stateLock.unlock()
        // A connection whose socket closes without ever sending LOGOUT
        // (a dropped/killed connection, or a leaked-but-abandoned one whose
        // underlying transport eventually tears down) must not stay "live"
        // forever — defensive cleanup alongside the LOGOUT command handler.
        withState { state in
            _ = state.loggedInFds.remove(fd)
            _ = state.idlingFds.remove(fd)
            // A later connection may reuse the fd: it starts with no cached view.
            _ = state.staleStatusByFd.removeValue(forKey: fd)
            // R12-F1: the REAL abandoned-logged-in-session oracle. Deliberately
            // keyed off `everLoggedInFds`/`loggedOutFds`, NOT the `loggedInFds`
            // removal just above — `loggedInFds` is ALREADY cleared by the
            // LOGOUT command handler and by the kill-connection branch below
            // before this ever runs, so checking IT here would silently
            // exclude exactly the sessions this oracle exists to catch (a
            // clean LOGOUT and a same-fd abandonment would both already read
            // "not present").
            let wasLoggedIn = state.everLoggedInFds.remove(fd) != nil
            let receivedLogout = state.loggedOutFds.remove(fd) != nil
            // Exclusions (i)/(ii) — see `testInitiatedCloseFds`'s doc comment.
            let isTestInitiated = state.testInitiatedCloseFds.remove(fd) != nil
            if wasLoggedIn && !receivedLogout && !isTestInitiated {
                state.sessionsEndedWithoutLogout += 1
            }
        }
        if wasTracked { close(fd) }
    }

    /// For `stop()`: mark every open connection test-initiated, then shut its
    /// socket down, under `stateLock`, so every fd is still open (a
    /// `closeClientFd` untracks under the same lock before it closes). The
    /// connection's thread sees end-of-file (or a failed write) and closes
    /// the fd itself, so its number stays taken until no thread uses it.
    private func shutdownAllClientFds() {
        stateLock.lock()
        let fds = clientFds
        stateLock.unlock()
        // R12-F1 exclusion (ii): mark these fds test-initiated BEFORE the
        // shutdown — this is test teardown ending every still-open connection
        // (including perfectly healthy, still-in-use ones), not an abandoned
        // session a production leak forgot to log out. `handleClient`'s
        // client-loop-exit path runs `closeClientFd(fd)` once it sees the
        // socket shut, and its `sessionsEndedWithoutLogout` bookkeeping needs
        // the exclusion in place by then.
        withState { state in
            for fd in fds { _ = state.testInitiatedCloseFds.insert(fd) }
        }
        stateLock.lock()
        for fd in clientFds { _ = shutdown(fd, SHUT_RDWR) }
        stateLock.unlock()
    }

    /// The stored messages, as bytes.
    func rawMessages(in mailbox: String) -> [String] {
        withState { state in (state.messagesByMailbox[mailbox] ?? []).map { String(decoding: $0.raw, as: UTF8.self) } }
    }

    func messageIDs(in mailbox: String) -> [String] {
        withState { state in
            (state.messagesByMailbox[mailbox] ?? []).map(\.messageID)
        }
    }

    func flags(in mailbox: String, uid: Int) -> Set<String> {
        withState { state in
            state.flagsByMailbox[mailbox]?[uid] ?? []
        }
    }

    /// Test convenience: the UIDs currently holding `rfc822MessageId` in
    /// `mailbox` (bracket-or-bare match).
    func uids(in mailbox: String, rfc822MessageId: String) -> [Int] {
        withState { state in
            let bracketSet = CharacterSet(charactersIn: "<>")
            let target = rfc822MessageId.trimmingCharacters(in: bracketSet)
            return (state.messagesByMailbox[mailbox] ?? [])
                .filter { $0.messageID.trimmingCharacters(in: bracketSet) == target }
                .map(\.uid)
        }
    }

    /// Test convenience: resolve the CURRENT uid holding `rfc822MessageId`
    /// in `mailbox` (bracket-or-bare match) and return its flags, or `nil`
    /// when no message with that identity currently exists there. Lets a
    /// caller assert "the op's server-side mutation landed" without needing
    /// to separately track a renumbered UID.
    func flags(in mailbox: String, rfc822MessageId: String) -> Set<String>? {
        withState { state -> Set<String>? in
            let bracketSet = CharacterSet(charactersIn: "<>")
            let target = rfc822MessageId.trimmingCharacters(in: bracketSet)
            guard let msg = (state.messagesByMailbox[mailbox] ?? []).first(where: {
                $0.messageID.trimmingCharacters(in: bracketSet) == target
            }) else { return nil }
            return state.flagsByMailbox[mailbox]?[msg.uid] ?? []
        }
    }

    func recordedCommands() -> [String] {
        withState { $0.commandLog }
    }

    /// `recordedCommands()`, each with the mailbox its connection had selected
    /// when it arrived (nil: none); a SELECT or EXAMINE carries the mailbox
    /// selected before it. Lets a test tell which folder a request went to.
    func recordedCommandsWithMailbox() -> [(command: String, mailbox: String?)] {
        withState { state in zip(state.commandLog, state.commandMailboxLog).map { (command: $0, mailbox: $1) } }
    }

    /// Two-tier fuzzer (Testing Rule 11), tier-1 invariant (d) — number of
    /// connections currently past a successful LOGIN with no LOGOUT/close
    /// observed since. A fuzz round's final teardown must drive this to 0:
    /// any provider-side leaked connection (planted-over-without-logout,
    /// the class of bug R6-1 Part 2 / R8-F1 fixed) leaves a positive residual
    /// here even after every `IMAPProvider`-tracked slot has been cleared.
    ///
    /// R12-F1 CORRECTION: this reads 0 the instant `closeClientFd` runs for
    /// ANY reason — a clean LOGOUT and an abandoned session's socket
    /// eventually EOF-closing are indistinguishable to it. It catches a
    /// STILL-OPEN leaked/logged-in socket, not an already-abandoned one.
    /// Use `abandonedSessionCount()` for the latter.
    func liveSessionCount() -> Int {
        withState { $0.loggedInFds.count }
    }

    /// The most sessions logged in at the same time since the last
    /// `resetPeakSessionCount()` (a server's per-account connection limit counts
    /// exactly these).
    func peakSessionCount() -> Int {
        withState { $0.peakLoggedIn }
    }

    /// Start the peak count again from the sessions logged in now.
    func resetPeakSessionCount() {
        withState { $0.peakLoggedIn = $0.loggedInFds.count }
    }

    /// R12-F1: the REAL "abandoned logged-in session" oracle — see
    /// `State.sessionsEndedWithoutLogout`'s and `closeClientFd`'s doc
    /// comments for the exact predicate (logged in, no LOGOUT, not a
    /// test-initiated close) and why `liveSessionCount()` structurally
    /// cannot make this claim. Monotonic: once a session is counted here it
    /// stays counted, even after this same test's own final `disconnect()`
    /// sweep — unlike `liveSessionCount()`, nothing "heals" this back to 0.
    func abandonedSessionCount() -> Int {
        withState { $0.sessionsEndedWithoutLogout }
    }

    /// Round 9 item D — see `State.logoutFdLog`'s doc comment for why this
    /// is supplementary/diagnostic rather than the oracle's primary signal.
    func logoutFdLog() -> [Int32] {
        withState { $0.logoutFdLog }
    }

    /// Hold the greeting of every connection accepted from now on until
    /// `releaseGreetings()`: a server slow to answer, so a client's connect stays
    /// in progress for exactly as long as the test chooses (an ordering latch,
    /// not a wall-clock delay). Connections accepted after the release are
    /// greeted at once. `stop()` releases a hold still in place.
    func holdGreetings() {
        let start = withState { state -> Bool in
            guard !state.greetingsHeld else { return false }
            state.greetingsHeld = true
            return true
        }
        if start { greetingGate.enter() }
    }

    /// Greet every connection waiting on `holdGreetings()`.
    func releaseGreetings() {
        let release = withState { state -> Bool in
            guard state.greetingsHeld else { return false }
            state.greetingsHeld = false
            return true
        }
        if release { greetingGate.leave() }
    }

    /// How many connections have waited for their greeting under a hold.
    func heldGreetingCount() -> Int {
        withState { $0.heldGreetingCount }
    }

    /// How many client sockets are open on the server's side now, logged in or not.
    func openConnectionCount() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return clientFds.count
    }

    /// How many connections the server has accepted: a client's connection
    /// attempts, counted whether or not the session got past the greeting.
    func acceptedConnectionCount() -> Int {
        withState { $0.acceptedConnectionCount }
    }

    /// Hold the response to the next command containing `fragment` for
    /// `seconds`: a stalled link, for a caller that must bound how long it waits.
    func stallNextCommand(containing fragment: String, seconds: Double) {
        withState { $0.stalls[fragment.uppercased(), default: []].append(seconds) }
    }

    /// Test seam: hold the next command containing `fragment`, before it is
    /// answered, until `releaseHeldCommand(containing:)`. Deterministic, unlike
    /// a timed stall: `isHoldingCommand(containing:)` reports when it is held.
    func holdNextCommand(containing fragment: String) {
        withState { $0.heldGates[fragment.uppercased()] = false }
    }

    func isHoldingCommand(containing fragment: String) -> Bool {
        withState { $0.heldGates[fragment.uppercased()] == true }
    }

    /// Releases the hold `fragment` names: a claimed one (a command waits at
    /// it) is let go; one armed but never claimed is disarmed. A release thus
    /// belongs to the hold it found, never to one armed later under the same
    /// fragment.
    func releaseHeldCommand(containing fragment: String) {
        let key = fragment.uppercased()
        withState { state in
            switch state.heldGates[key] {
            case true?: state.heldGateReleased.insert(key)
            case false?: state.heldGates[key] = nil
            case nil: break
            }
        }
    }

    /// Lets the held command go on with a refusal (`NO message`) instead of
    /// carrying it out. An injected failure (`failNextCommand`) answers before a
    /// hold is reached, so it can't refuse a held command.
    func refuseHeldCommand(containing fragment: String, message: String) {
        let key = fragment.uppercased()
        withState { state in
            guard state.heldGates[key] == true else { return }
            state.heldGateRefusals[key] = message
            state.heldGateReleased.insert(key)
        }
    }

    /// Test seam: hold the ANSWER to the next command containing `fragment`
    /// AFTER the server has applied it, until `releaseHeldAnswer(containing:)`.
    /// Other sessions then see the command's effect while its client still
    /// waits: a MOVE the server has done but not yet answered.
    func holdAnswerAfterApplying(containing fragment: String) {
        holdNextCommand(containing: Self.answerGateKey(fragment))
    }

    func isHoldingAnswer(containing fragment: String) -> Bool {
        isHoldingCommand(containing: Self.answerGateKey(fragment))
    }

    func releaseHeldAnswer(containing fragment: String) {
        releaseHeldCommand(containing: Self.answerGateKey(fragment))
    }

    private static let answerGatePrefix = "\u{2}ANSWER "

    private static func answerGateKey(_ fragment: String) -> String { answerGatePrefix + fragment.uppercased() }

    /// Test seam: hold the next FETCH in `mailbox` AFTER it has read the
    /// mailbox's messages (its snapshot), before it answers: whatever changes
    /// while it is held is invisible to that answer, the race a listing whose
    /// FETCH is overtaken really has. Released by `releaseFetchAfterSnapshot(in:)`.
    func holdNextFetchAfterSnapshot(in mailbox: String) {
        holdNextCommand(containing: Self.snapshotGateKey(mailbox))
    }

    func isHoldingFetchAfterSnapshot(in mailbox: String) -> Bool {
        isHoldingCommand(containing: Self.snapshotGateKey(mailbox))
    }

    func releaseFetchAfterSnapshot(in mailbox: String) {
        releaseHeldCommand(containing: Self.snapshotGateKey(mailbox))
    }

    /// Test seam: hold the next UID SEARCH in `mailbox` AFTER it has read the
    /// mailbox's messages, before it answers: the answer describes the mailbox
    /// as it was when read, whatever changes while it is held.
    func holdNextSearchAfterSnapshot(in mailbox: String) {
        holdNextCommand(containing: Self.searchSnapshotGateKey(mailbox))
    }

    func isHoldingSearchAfterSnapshot(in mailbox: String) -> Bool {
        isHoldingCommand(containing: Self.searchSnapshotGateKey(mailbox))
    }

    func releaseSearchAfterSnapshot(in mailbox: String) {
        releaseHeldCommand(containing: Self.searchSnapshotGateKey(mailbox))
    }

    private static func searchSnapshotGateKey(_ mailbox: String) -> String { "\u{1}SEARCH-SNAPSHOT \(mailbox)" }

    private static func snapshotGateKey(_ mailbox: String) -> String { "\u{1}FETCH-SNAPSHOT \(mailbox)" }

    /// Wait at the armed gate `key`, if any, until released or the server stops.
    private func passHeldGate(_ key: String) {
        let upperKey = key.uppercased()
        guard let claimed = claimHeldGate(where: { $0 == upperKey }) else { return }
        waitAtHeldGate(claimed)
    }

    /// Claims the first armed, unclaimed gate whose key `matches`, counting it
    /// in `holdsStarted`: the one claim path of every hold (a named gate and a
    /// command-fragment hold alike), so `holdsStarted()` and
    /// `heldRequestsInProgress()` count every held request.
    private func claimHeldGate(where matches: (String) -> Bool) -> String? {
        withState { state in
            guard let key = state.heldGates.keys.sorted().first(where: {
                matches($0) && state.heldGates[$0] == false
            }) else { return nil }
            state.heldGates[key] = true
            state.holdsStarted += 1
            return key
        }
    }

    /// Waits at the claimed gate `key` until released or the server stops, then
    /// frees it and counts it in `holdsFinished`: the one release path of every
    /// hold.
    private func waitAtHeldGate(_ key: String) {
        while !withState({ $0.heldGateReleased.contains(key) || $0.heldGatesAbandoned }) { usleep(2_000) }
        withState { state in
            state.heldGates[key] = nil
            state.heldGateReleased.remove(key)
            state.holdsFinished += 1
        }
    }

    /// How many requests a hold (`holdNextCommand`, `holdListingFetches`) has
    /// stopped since the server started. Only grows.
    func holdsStarted() -> Int {
        withState { $0.holdsStarted }
    }

    /// How many requests a hold stopped that have not gone on to answer yet: a
    /// released request counts until its handler has passed the hold.
    func heldRequestsInProgress() -> Int {
        withState { $0.holdsStarted - $0.holdsFinished }
    }

    /// Test seam: answer the next command containing `fragment` with one
    /// untagged FETCH whose ENVELOPE date is a literal of `literalBytes` bytes,
    /// and no tagged answer. A literal in a field the client does not stream
    /// is bounded by its parser's literal size limit, checked at the literal's
    /// `{n}` header before any of its bytes are read: one larger than that
    /// limit fails the request at once (`IMAPDecoderError` around
    /// `ExceededLiteralSizeLimitError`, and the client closes the connection),
    /// a genuine too-large answer, unlike a tagged NO that only names one.
    /// *Superseded (#1062):* one untagged line longer than the client's
    /// response buffer: the buffer's limit is checked only after each decode
    /// attempt, which re-parses the buffered line, so on a loaded machine the
    /// request timed out before the limit was reached.
    func answerNextCommandWithOverLimitLiteral(containing fragment: String, literalBytes: Int) {
        let line = "* 1 FETCH (UID 1 ENVELOPE ({\(literalBytes)}\r\n" + String(repeating: "x", count: literalBytes)
            + " NIL NIL NIL NIL NIL NIL NIL NIL NIL))\r\n"
        injectMalformedAnswer(line, containing: fragment)
    }

    /// Test seam: answer the next command containing `fragment` with one
    /// untagged FETCH whose UID is `uid`, not a number, and no tagged answer: the
    /// client's response parser cannot decode it (`IMAPDecoderError`).
    func answerNextCommandUndecodable(containing fragment: String, uid: String = "notanumber") {
        injectMalformedAnswer("* 1 FETCH (UID \(uid))\r\n", containing: fragment)
    }

    private func injectMalformedAnswer(_ bytes: String, containing fragment: String) {
        withState { state in
            state.injectedFailureCountdowns[fragment.uppercased(), default: []]
                .append(InjectedFailure(skip: 0, message: "", malformedAnswer: bytes))
        }
    }

    /// How many malformed answers the server began to send.
    func malformedAnswersSent() -> Int {
        withState { $0.malformedAnswersSent }
    }

    /// Test seam: like `stallNextCommand`, but while the answer is held the
    /// server watches the connection, and ends the session the moment the client
    /// closes it (as a real server does), instead of noticing only after the hold.
    func stallNextCommandWatchingClient(containing fragment: String, seconds: Double) {
        withState { $0.watchedStalls[fragment.uppercased(), default: []].append(seconds) }
    }

    /// Test seam: hold the tagged answer to the NEXT IDLE `DONE` for `seconds`
    /// (a server slow to end IDLE). `stallNextCommand` cannot reach DONE: it is
    /// an IDLE continuation line, never a tagged command.
    func delayNextIdleDoneReply(seconds: Double) {
        withState { $0.idleDoneReplyDelays.append(seconds) }
    }

    func consumedInjectedFailureCount() -> Int {
        withState { $0.consumedInjectedFailureCount }
    }

    /// A server that answers STATUS from a cached view (some real ones do): each
    /// connection's STATUS for a mailbox keeps answering what it answered first
    /// until that connection sends a NOOP. A client that reads changes with
    /// STATUS must NOOP first, or it sees an earlier state.
    func setStatusStaleUntilNoop(_ on: Bool) {
        withState { state in
            state.statusStaleUntilNoop = on
            state.staleStatusByFd = [:]
        }
    }

    /// A server that allows at most `max` logged-in sessions at once (Dovecot's
    /// `mail_max_userip_connections`): a LOGIN past it is refused with
    /// Dovecot's wording, which the provider learns the limit from. A session
    /// leaves the count when it logs out or closes. Nil removes the limit.
    func setMaxLoggedInSessions(_ max: Int?) {
        withState { $0.maxLoggedInSessions = max }
    }

    /// Refuse the next `count` LOGINs with the connection-limit wording, even
    /// with room under the limit (needs `setMaxLoggedInSessions`, whose limit
    /// the wording names): another client took the slot an eviction freed.
    func refuseNextLogins(_ count: Int) {
        withState { $0.forcedLoginRefusals = count }
    }

    /// How many LOGINs `setMaxLoggedInSessions` or `refuseNextLogins` refused.
    func refusedLoginCount() -> Int {
        withState { $0.refusedLoginCount }
    }

    func failNextCommand(containing fragment: String, message: String = "Injected test failure", status: String = "NO") {
        failCommand(containing: fragment, onMatch: 1, message: message, status: status)
    }

    /// `status` is the tagged answer, "NO" (default) or "BAD"; `message` is the
    /// response text and may start with a response code such as "[LIMIT] ".
    func failCommand(containing fragment: String, onMatch: Int, message: String = "Injected test failure", status: String = "NO") {
        withState { state in
            state.injectedFailureCountdowns[fragment.uppercased(), default: []]
                .append(InjectedFailure(skip: max(0, onMatch - 1), message: message, status: status))
        }
    }

    /// Answer every command containing `fragment` with NO `message` until
    /// `stopFailingCommands(containing:)`, so a caller that splits and retries
    /// on that answer (the date SEARCH halves its window on a too-large answer)
    /// is refused all the way down.
    func failEveryCommand(containing fragment: String, message: String) {
        withState { state in
            state.injectedFailureCountdowns[fragment.uppercased(), default: []]
                .append(InjectedFailure(skip: 0, message: message, persistent: true))
        }
    }

    /// Drop every failure injected for `fragment`, persistent or not.
    func stopFailingCommands(containing fragment: String) {
        withState { $0.injectedFailureCountdowns[fragment.uppercased()] = nil }
    }

    /// Apply one complete mailbox epoch replacement immediately after the
    /// next successful response for `fragment` is written. The replacement
    /// includes flags because flags, like UIDs, belong to the mailbox epoch.
    func resetMailboxAfterNextSuccessfulResponse(
        containing fragment: String,
        mailbox: String,
        uidValidity: Int,
        messages: [Message],
        flagsByUID: [Int: Set<String>] = [:]
    ) {
        withState { state in
            state.postResponseMailboxResets.append(PostResponseMailboxReset(
                commandFragment: fragment.uppercased(),
                mailbox: mailbox,
                uidValidity: uidValidity,
                messages: messages,
                flagsByUID: flagsByUID
            ))
        }
    }

    /// Two-tier fuzzer (Testing Rule 11) seam. UNLIKE `failNextCommand`
    /// (which sends a protocol-level NO response and leaves the connection
    /// otherwise healthy — the R8-F2 `max_userip_connections` scenario, an
    /// otherwise-fine connection rejecting ONE command), this closes the
    /// socket outright the next time `fragment` matches, with NO response
    /// sent at all — a real dead TCP connection. `IMAPProvider`'s four
    /// "NOOP/command failed ⇒ assume already dead, discard tracking WITHOUT
    /// an explicit logout()" sites (the action pool's dead-recreate branch,
    /// the folder pool's branch-1 dead-recreate leg, and both of
    /// `keepAlivePinnedConnections`'s failure legs) all rely on that
    /// precondition — a plain injected NO response leaves the fake server's
    /// session genuinely alive (this test infra never actually closes the
    /// socket for a plain NO), so `liveSessionCount()` would show a
    /// permanent, never-self-healing residual that is a fidelity gap in the
    /// simulated failure, not a real `IMAPProvider` leak. Use this instead of
    /// `failNextCommand`/`failCommand` whenever a test wants to drive one of
    /// those four "dead connection" branches.
    /// Server-side end of every active IDLE session, as a server going away
    /// does it (RFC 3501 §7.1.5): an untagged BYE, then the socket is shut
    /// down. The client's IDLE stream ends WITHOUT the client having cancelled
    /// anything. The close is marked test-initiated (see
    /// `testInitiatedCloseFds`), so it is not counted as an abandoned session.
    /// `shutdown`, not `close`: the client loop still owns the fd and closes it
    /// exactly once on its way out.
    ///
    /// `closingAfter`: how long the close follows the BYE. Until then the socket
    /// stays open and the server answers what the client sends.
    func endIdleSessionsFromServer(closingAfter seconds: Double = 0) {
        let fds = withState { state -> Set<Int32> in
            let fds = state.idlingFds
            state.idlingFds.removeAll()
            for fd in fds {
                _ = state.loggedInFds.remove(fd)
                _ = state.testInitiatedCloseFds.insert(fd)
            }
            return fds
        }
        for fd in fds {
            sendLine(fd: fd, "* BYE Server shutting down\r\n")
            if seconds == 0 { shutdown(fd, SHUT_RDWR) }
        }
        guard seconds > 0 else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
            // Not a socket the client has closed since: its number may belong to
            // a later session.
            for fd in fds where self?.withState({ $0.testInitiatedCloseFds.contains(fd) }) == true {
                shutdown(fd, SHUT_RDWR)
            }
        }
    }

    /// Drops the session whose LOGIN was accepted last, from the server's side and
    /// with no command in flight, as a network or server drops an open connection:
    /// the socket is shut down, so the client finds it closed before its next
    /// command. The close is marked test-initiated (see `testInitiatedCloseFds`),
    /// so it is not counted as an abandoned session. Returns false when that
    /// session has already ended.
    @discardableResult
    func dropLastLoggedInSession() -> Bool {
        let fd = withState { state -> Int32? in
            guard let fd = state.lastLoggedInFd, state.loggedInFds.contains(fd) else { return nil }
            state.lastLoggedInFd = nil
            _ = state.loggedInFds.remove(fd)
            _ = state.testInitiatedCloseFds.insert(fd)
            return fd
        }
        guard let fd else { return false }
        shutdown(fd, SHUT_RDWR)
        return true
    }

    /// How many sessions are in IDLE now: their `+ idling` is sent and no DONE
    /// or server end has followed. Wait on this, not on the logged IDLE
    /// command, before `endIdleSessionsFromServer()` or `notifyIdleSessions(_:)`:
    /// the command is logged before the session is marked idling.
    func idlingSessionCount() -> Int {
        withState { $0.idlingFds.count }
    }

    /// Sends one untagged response (`* 2 EXISTS`, `* VANISHED 1`) to every
    /// session in IDLE, as a server reports a change to the selected mailbox
    /// during IDLE (RFC 2177). The mailbox itself is changed separately
    /// (`setMessages`). Returns how many sessions it reached.
    @discardableResult
    func notifyIdleSessions(_ untagged: String) -> Int {
        let fds = withState { $0.idlingFds }
        for fd in fds {
            sendLine(fd: fd, "\(untagged)\r\n")
        }
        return fds.count
    }

    /// `killConnectionOnNextCommand(containing:)` for a command sent while
    /// `mailbox` is selected only (a listing's FETCH in one folder).
    func killConnectionOnNextCommand(containing fragment: String, inMailbox mailbox: String) {
        withState { state in
            state.injectedFailureCountdowns[fragment.uppercased(), default: []]
                .append(InjectedFailure(skip: 0, message: "", killConnection: true, mailbox: mailbox))
        }
    }

    func killConnectionOnNextCommand(containing fragment: String) {
        withState { state in
            state.injectedFailureCountdowns[fragment.uppercased(), default: []]
                .append(InjectedFailure(skip: 0, message: "", killConnection: true))
        }
    }

    /// Like `killConnectionOnNextCommand`, but for every command containing
    /// `fragment`, until `stopFailingCommands(containing:)`: a link that drops
    /// each time the client asks that one thing.
    func killConnectionOnEveryCommand(containing fragment: String) {
        withState { state in
            state.injectedFailureCountdowns[fragment.uppercased(), default: []]
                .append(InjectedFailure(skip: 0, message: "", killConnection: true, persistent: true))
        }
    }

    /// Owner-directed adversarial fuzzer addendum — see `State
    /// .latencyInjection`'s doc comment. `maxMilliseconds` bounds every
    /// injected delay (a fuzzer keeps this small — tens of ms — so a whole
    /// run still finishes within its wall-clock budget even under heavy
    /// concurrent connection churn).
    func setSeededLatencyInjection(seed: UInt64, maxMilliseconds: Int = 50) {
        withState { $0.latencyInjection = LatencyInjection(rng: SplitMix64(seed: seed), maxMilliseconds: maxMilliseconds) }
    }

    /// Per-command chance (out of 100) of a nonzero injected delay — LOGIN
    /// and NOOP are the commands whose REAL round-trip hosts the pool's
    /// documented narrow windows (`createServer()`, the liveness/keepalive
    /// checks), so they are weighted heavily; everything else gets an
    /// occasional smaller chance so the whole wire isn't uniformly slow.
    private static func latencyChancePercent(for command: String) -> Int {
        switch command {
        case "LOGIN": return 95
        case "NOOP": return 60
        case "CAPABILITY": return 30
        case "SELECT", "EXAMINE": return 25
        default: return 8
        }
    }

    /// Draws (and persists the RNG advance for) one delay decision for
    /// `command`, or `nil` when latency injection is off or the coin flip
    /// missed. Called from inside an already-held `withState` closure.
    private func drawLatencyDelayMs(command: String, state: inout State) -> Int? {
        guard var injection = state.latencyInjection else { return nil }
        defer { state.latencyInjection = injection }
        let chance = Self.latencyChancePercent(for: command)
        guard injection.rng.pick(100) < chance else { return nil }
        return 1 + injection.rng.pick(injection.maxMilliseconds)
    }

    func setFlags(_ flags: Set<String>, in mailbox: String, uid: Int) {
        withState { state in
            state.flagsByMailbox[mailbox, default: [:]][uid] = flags
        }
    }

    /// Simulate a mailbox deleted remotely between enqueue and drain: SELECT
    /// (and EXAMINE) of `name` now fails with a NO response, and LIST no
    /// longer reports it present. `includeNonexistentCode`:
    ///   - `true` — NO response carries `[NONEXISTENT]` (RFC 5530 §3), the
    ///     shape some servers send.
    ///   - `false` — plain unstructured `NO select failed` with no response
    ///     code, the non-RFC-5530 shape other real servers send. The provider
    ///     adapter must not rely on parsing this shape at all — the LIST
    ///     probe is the sole authority in both cases.
    func markMailboxDeleted(_ name: String, includeNonexistentCode: Bool) {
        withState { $0.deletedMailboxes[name] = includeNonexistentCode }
    }

    /// GitHub #115 — the mailbox is HIDDEN FROM LIST but otherwise entirely
    /// normal: SELECT succeeds, `UID MOVE` into it succeeds, STATUS succeeds.
    ///
    /// Deliberately a SECOND seam rather than a flag on `markMailboxDeleted`,
    /// which conflates "deleted" with "omitted from LIST" and therefore cannot
    /// produce this world state at all. Two RFCs make it reachable on a
    /// conforming server: RFC 4314 §4 defines `l` (visibility to LIST) and `i`
    /// (permission to COPY/MOVE into) as independent ACL rights, so revoking
    /// `l` alone hides a mailbox that remains a legal MOVE target; and RFC 9051
    /// §6.3.9 lets a server silently ignore a syntactically valid pattern with a
    /// tagged OK. An exact-name LIST that omits a name is therefore not proof
    /// the name is gone, and any code that treats it as proof drops the user's
    /// intention. `markMailboxDeleted` is kept unchanged — other suites use it
    /// for the genuine deletion it models.
    func hideMailboxFromList(_ name: String) {
        withState { _ = $0.listHiddenMailboxes.insert(name) }
    }

    /// The server's folder layout: the hierarchy delimiter on LIST lines and
    /// the personal namespace prefix NAMESPACE reports (for example `"."` and
    /// `"INBOX."` for a server that keeps every folder under INBOX).
    func setHierarchy(delimiter: String, personalNamespacePrefix: String) {
        withState {
            $0.hierarchyDelimiter = delimiter
            $0.personalNamespacePrefix = personalNamespacePrefix
        }
    }

    /// Gives `mailbox` an RFC 6154 special-use attribute such as `\Sent`.
    /// With `onPlainList == false` only `LIST ... RETURN (SPECIAL-USE)` reports
    /// it, which RFC 6154 §2 allows: the plain-LIST copy is a MAY. Advertising
    /// `SPECIAL-USE` (and `LIST-EXTENDED`, without which a RETURN option is
    /// answered BAD) is the caller's choice of `capabilities`.
    func setSpecialUse(_ attribute: String, for mailbox: String, onPlainList: Bool) {
        withState { $0.specialUseAttributes[mailbox] = (attribute, onPlainList) }
    }

    /// SELECT/EXAMINE and APPEND refuse a mailbox that does not exist, as a
    /// real server does, so only CREATE can bring one into being.
    func requireExistingMailboxes() {
        withState { $0.requireExistingMailboxes = true }
    }

    /// ENVELOPE carries each message's In-Reply-To from its stored header, as a
    /// real server's does, so a synced copy names the message it replies to.
    func reportInReplyToInEnvelopes() {
        withState { $0.envelopeCarriesInReplyTo = true }
    }

    /// Whether `mailbox` exists: it has an entry (possibly empty) and was not
    /// `markMailboxDeleted`. The same presence rule LIST uses.
    func mailboxExists(_ mailbox: String) -> Bool {
        withState { Self.mailboxExists(mailbox, in: $0) }
    }

    private static func mailboxExists(_ mailbox: String, in state: State) -> Bool {
        state.messagesByMailbox[mailbox] != nil && state.deletedMailboxes[mailbox] == nil
    }

    /// Undo `markMailboxDeleted` — the name exists again. Models the second half
    /// of the delete/re-create lifecycle: RFC 3501 §2.3.1.1 requires a re-created
    /// mailbox to report a NEW UIDVALIDITY, which the caller sets with
    /// `setUidValidity(_:for:)`.
    func markMailboxRestored(_ name: String) {
        // `state.…[name] = nil` (assignment ⇒ Void) rather than `removeValue(forKey:)`
        // (⇒ `Bool?`): `withState` is generic in its closure's result and is NOT
        // `@discardableResult` — several call sites genuinely consume the value — so a
        // value-returning body here produced "result of call to 'withState' is unused".
        withState { state in state.deletedMailboxes[name] = nil }
    }

    /// Test seam (ADR-IOS-060 residual closure — UIDVALIDITY reset,
    /// 2026-07-16): set the UIDVALIDITY a mailbox's SELECT/EXAMINE reports
    /// going forward, simulating a server-side reset noticed live by a
    /// client's next SELECT — independent of whatever the local `Folder`
    /// row's `lastKnownUidValidity` still says (that only updates when sync
    /// runs). RFC 3501 requires UIDVALIDITY to be non-decreasing across a
    /// mailbox's lifetime, so callers should only ever raise it.
    func setUidValidity(_ value: Int, for mailbox: String) {
        withState { $0.uidValidityByMailbox[mailbox] = value }
    }

    /// A renumbered mailbox whose MODSEQ restarted: the new UIDVALIDITY's
    /// HIGHESTMODSEQ is `highestModSeq`, which may equal the old epoch's (RFC
    /// 7162 gives a MODSEQ meaning only under its UIDVALIDITY).
    func setUidValidity(_ value: Int, for mailbox: String, highestModSeq: Int) {
        withState { state in
            state.uidValidityByMailbox[mailbox] = value
            state.qresyncModSeqStartByMailbox[mailbox] = highestModSeq
        }
    }

    /// Test-only authority read for id-reset disposition witnesses. The
    /// production parser observes the same default (`1`) when a fixture has
    /// not overridden a mailbox, and the state lock makes the read atomic
    /// with `setUidValidity` and post-response mailbox replacement.
    func uidValidity(for mailbox: String) -> Int {
        withState { $0.uidValidityByMailbox[mailbox] ?? 1 }
    }

    /// Test seam (T3.4): `UID COPY` still copies these source UIDs, but leaves
    /// them OUT of its `COPYUID` response code — the "the server did it and
    /// did not say so" shape RFC 4315 §3 permits by making the code a MAY.
    ///
    /// It separates the two things a naive fixture conflates: whether the copy
    /// LANDED (assert on `messageIDs(in:)`) and whether the server PROVED which
    /// destination UID it landed on (the only thing allowed to authorize
    /// deleting the source). Withholding every member of a set makes the fake
    /// omit the response code altogether, which is also what a server without
    /// UIDPLUS always does.
    func withholdCopyUID(forSourceUIDs uids: Set<Int>) {
        withState { $0.copyUidWithheldSourceUIDs = uids }
    }

    /// Test seam: make UID SEARCH answer only with the messages whose
    /// INTERNALDATE satisfies the `SINCE` / `BEFORE` keys of the search, instead
    /// of the whole mailbox. Required by any fixture that pages BY DATE WINDOW —
    /// the infinite scroller re-asks with a window derived from the oldest row it
    /// already has, so a server that ignores the window can only ever hand back
    /// the same page and no continuation is observable. Off by default; see
    /// `State.honorsSearchDateCriteria`.
    func honorSearchDateCriteria() {
        withState { $0.honorsSearchDateCriteria = true }
    }

    /// Test seam: make UID SEARCH answer only with the messages that hold the search's `TEXT` string. RFC 3501
    /// §6.4.4: a message matches when the string is a substring of its header or body, whatever the case. The text is
    /// compared as the fixture writes it, so a fixture that is searched uses no transfer encoding.
    func honorSearchTextCriterion() {
        withState { $0.honorsSearchTextCriterion = true }
    }

    /// The string of the `TEXT` key in a UID SEARCH's arguments, its `\"` and `\\` undone, or nil without the key.
    static func searchText(in args: String) -> String? {
        guard let key = args.range(of: "TEXT \"") else { return nil }
        var text = "", isEscaped = false
        for character in args[key.upperBound...] {
            if isEscaped { text.append(character); isEscaped = false; continue }
            if character == "\\" { isEscaped = true; continue }
            if character == "\"" { return text }
            text.append(character)
        }
        return nil
    }

    /// Test seam (adversarial): make UID SEARCH ignore the search's `UID <set>`
    /// key and answer with the whole mailbox, as a non-conforming server would.
    /// Only for fixtures that pin the client's refusal of an over-broad answer;
    /// see `State.honorsSearchUIDSetCriterion`.
    func ignoreSearchUIDSetCriterion() {
        withState { $0.honorsSearchUIDSetCriterion = false }
    }

    /// The `SINCE` / `BEFORE` keys of one UID SEARCH, read once per SEARCH.
    /// RFC 3501 §6.4.4 at DAY granularity, which is all the wire form carries
    /// (`date-day "-" date-month "-" date-year`, written unpadded by NIO IMAP as
    /// e.g. `4-Aug-2026`): `SINCE d` matches an INTERNALDATE **on or after** `d`,
    /// `BEFORE d` one **strictly earlier** than `d`. Keys this fake does not model
    /// are ignored, exactly as the un-filtered path ignores all of them.
    /// Built per SEARCH, never shared: its parser and calendar serve this
    /// search's messages only, so the cost of a search no longer grows with one
    /// formatter per message.
    private struct SearchDateCriteria {
        /// Each key's UTC day-start, in the order the search names them.
        let bounds: [(since: Bool, day: Date)]
        /// The UTC day-start of an `INTERNALDATE` value (`dd-MMM-yyyy HH:mm:ss Z`).
        let internalDateParser: DateFormatter
        let utc: Calendar

        /// Nil when the search has no `SINCE` / `BEFORE` key with a date that
        /// parses: every message then matches, so the date check is skipped.
        init?(args: String) {
            let tokens = args.split(whereSeparator: { $0 == " " || $0 == "(" || $0 == ")" }).map(String.init)
            // A key's date argument: `d-MMM-yyyy` accepts both the unpadded form
            // NIO IMAP writes and the zero-padded form other clients write;
            // surrounding quotes are optional per the grammar.
            let criterionParser = DateFormatter()
            criterionParser.locale = Locale(identifier: "en_US_POSIX")
            criterionParser.timeZone = TimeZone(identifier: "UTC")
            criterionParser.dateFormat = "d-MMM-yyyy"
            var bounds: [(since: Bool, day: Date)] = []
            for (index, token) in tokens.enumerated() {
                let key = token.uppercased()
                guard key == "SINCE" || key == "BEFORE", index + 1 < tokens.count,
                      let bound = criterionParser.date(from: tokens[index + 1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
                else { continue }
                bounds.append((since: key == "SINCE", day: bound))
            }
            guard !bounds.isEmpty else { return nil }
            self.bounds = bounds
            let internalDateParser = DateFormatter()
            internalDateParser.locale = Locale(identifier: "en_US_POSIX")
            internalDateParser.dateFormat = "dd-MMM-yyyy HH:mm:ss Z"
            self.internalDateParser = internalDateParser
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(identifier: "UTC")!
            self.utc = utc
        }

        /// A message whose INTERNALDATE does not parse matches.
        func matches(_ message: Message) -> Bool {
            guard let parsed = internalDateParser.date(from: message.internalDate) else { return true }
            let messageDay = utc.startOfDay(for: parsed)
            var allMatch = true
            for bound in bounds {
                if bound.since {
                    allMatch = allMatch && messageDay >= bound.day
                } else {
                    allMatch = allMatch && messageDay < bound.day
                }
            }
            return allMatch
        }
    }

    /// Test seam (G1): the copies still land exactly where this fake put them,
    /// but the `COPYUID` response code LISTS the destination UIDs in DESCENDING
    /// order — so reading the two lists positionally pairs every member with
    /// somebody else's destination.
    ///
    /// ⚠ **THIS MODELS A NONCONFORMING SERVER, and that is the point.** RFC 3501
    /// §2.3.1.1 assigns UIDs *"in a strictly ascending fashion"*, so a
    /// conforming `UID COPY` cannot produce this. It exists because
    /// `CopyUID.init(nio:)` builds its mapping with `zip(...)` over the two
    /// expanded lists and validates only their CARDINALITY: from the parsed
    /// mapping alone, a mispairing is indistinguishable from a correct one. The
    /// only place the difference is still visible is the ORDER the server wrote,
    /// which is why the app's guard is an ordering check and why this seam has
    /// to reach the wire rather than the parsed value.
    func reportCopyUIDDestinationsDescending() {
        withState { $0.copyUidDestinationsDescending = true }
    }

    /// Test seam (round-4 H3): the copies land exactly as they normally would and
    /// the tagged response is still `OK`, but the `COPYUID` response code names
    /// one MORE destination UID than source UID, so it cannot be parsed.
    ///
    /// ⚠ **THIS MODELS A NONCONFORMING SERVER, and — as with the G1 seam above —
    /// that is the point.** The two `uid-set`s of RFC 4315 §3's `COPYUID` are
    /// required to correspond one-to-one, so a conforming server cannot emit
    /// this. It exists because `CopyUID.init(nio:)` throws
    /// `IMAPError.commandFailed` on a cardinality mismatch, and the app must
    /// treat that as NO EVIDENCE about a copy that DID happen rather than as a
    /// failed copy: the tagged OK is a positive statement under RFC 3501 §6.4.7
    /// (an unsuccessful COPY MUST leave the destination as it was), so retrying
    /// seats another duplicate at the destination every drain, forever. This is
    /// the only wire shape that reaches that throw with a single message; the
    /// other two throw sites need an inverted range or an expansion over
    /// 1,000,000 UIDs, neither of which a mailbox fixture can produce naturally.
    func reportCopyUIDWithCardinalityMismatch() {
        withState { $0.copyUidCardinalityMismatch = true }
    }

    /// UID MOVE still commits these source UIDs, but its optional COPYUID
    /// response omits them. Withholding all moved members removes the response
    /// code entirely.
    func withholdMoveCOPYUID(forSourceUIDs uids: Set<Int>) {
        withState { $0.moveUidWithheldSourceUIDs = uids }
    }

    /// UID MOVE commits and returns tagged OK with an unparseable COPYUID whose
    /// destination side has one extra UID.
    func reportMoveCOPYUIDWithCardinalityMismatch() {
        withState { $0.moveUidCardinalityMismatch = true }
    }

    /// Commit the next UID MOVE, then close its transport before the tagged
    /// response is written. Unlike `killConnectionOnNextCommand`, this fires
    /// after mutation and therefore models an ambiguous success.
    /// Answer the next command containing `fragment` in full, then close its
    /// connection: the session ends after that command and before the next one.
    func closeConnectionAfterAnsweringNextCommand(containing fragment: String) {
        withState { $0.closeAfterAnsweringFragments.append(fragment.uppercased()) }
    }

    func disconnectAfterNextUIDMoveCommit() {
        withState { $0.disconnectAfterUIDMoveCommitCount += 1 }
    }

    /// Commit the next UID MOVE, then answer tagged NO without any COPYUID
    /// evidence. One-shot. SwiftMail raises the identical error for a NO that
    /// mutated NOTHING (a refusal on a raw re-established channel), so a caller
    /// cannot read it as a disposition — it must stay retryable (#115). The
    /// retry then finds the source empty and lands nothing new (RFC 3501
    /// §6.4.8), which is the convergence a test asserts.
    ///
    /// - Parameter committingOnlyFirst: commit only the first N requested
    ///   members before answering NO, leaving the rest in the source mailbox.
    ///   `nil` (the default) commits every requested member, so every caller
    ///   that omits the argument is unaffected. A value models RFC 6851 §3.3's
    ///   genuinely partial move: the client cannot tell WHICH members landed,
    ///   because the server published no COPYUID.
    func failUIDMoveAfterPossiblePartialCompletion(committingOnlyFirst limit: Int? = nil) {
        withState {
            $0.moveFailureAfterCommit = .possiblePartialCompletion(committedMemberLimit: limit)
        }
    }

    /// Commit the next UID MOVE, publish its COPYUID in an untagged OK, then
    /// answer tagged NO. One-shot. A caller may retain that mapping — it is the
    /// server's own statement of which members moved.
    func failUIDMoveAfterVerifiedPartialCompletion() {
        withState { $0.moveFailureAfterCommit = .verifiedPartialCompletion }
    }

    /// Test seam (B1, ADR-IOS-068/D4): APPEND into `mailbox` still stores the
    /// message and still assigns it the next UID, but the tagged OK omits the
    /// `APPENDUID` response code — even though this server advertises UIDPLUS.
    ///
    /// The direct twin of `withholdCopyUID(forSourceUIDs:)`, and conformant for
    /// the same reason: RFC 4315 §3 makes both response codes a SHOULD "with
    /// limited exceptions", and it names those exceptions as properties of the
    /// MAILBOX — a mailbox the client may APPEND to but not SELECT/EXAMINE
    /// ("SHOULD NOT send ... as it would disclose information about the
    /// mailbox"), and a `UIDNOTSTICKY` mail store ("MAY omit ... as it is not
    /// meaningful"). For such a mailbox "the next attempt" never brings the code.
    ///
    /// It exists because dropping UIDPLUS from `capabilities` conflates two
    /// independent things: whether the server can NAME the appended copy
    /// (`APPENDUID`) and whether it can DELETE one precisely (`UID EXPUNGE`).
    /// Only the combination "cannot name, can irreversibly delete" shows what a
    /// wrongly-adopted address costs.
    func withholdAppendUID(in mailbox: String) {
        withState { state in _ = state.appendUidWithheldMailboxes.insert(mailbox) }
    }

    /// Test seam (B1, ADR-IOS-068/D4): APPEND into `mailbox` is accepted,
    /// assigned the next UID and acknowledged exactly as a conformant server
    /// would — and the appended copy is then GONE before this client's next
    /// command, modelling a concurrent IMAP actor (a second TabMail instance, the
    /// Thunderbird addon, any other client) that moves or expunges it in that
    /// window.
    ///
    /// ⚠ Unlike `suppressSelectUidValidity(for:)` / `suppressFetchUid(in:uids:)`,
    /// this does NOT model a nonconforming server. RFC 3501 gives a client no
    /// exclusivity over a mailbox between two commands; another client's
    /// COPY/MOVE/EXPUNGE there is entirely legal. What the seam makes
    /// deterministic is the RACE, not an illegal response.
    ///
    /// This is the ONLY wire shape that produces "the appended copy is absent
    /// while exactly one same-Message-ID sibling remains" — the state in which
    /// every cardinality and exact-verify guard passes on a message the client
    /// never appended. The consumed UID is never reused
    /// (`vanishedAppendUidHighWater`, RFC 3501 §2.3.1.1).
    func vanishAppendedMessages(in mailbox: String) {
        withState { state in _ = state.vanishAppendedMailboxes.insert(mailbox) }
    }

    /// Test seam (audit round 5): these messages' FETCH records OMIT the `UID`
    /// data item, in `mailbox`, even when the FETCH was a `UID FETCH`.
    ///
    /// ⚠ **THIS MODELS A NONCONFORMING SERVER, and that is the point** — the
    /// same posture as `suppressSelectUidValidity(for:)`. RFC 3501 §6.4.8 is
    /// unambiguous: *"a unique identifier data item MUST be included in any
    /// FETCH response caused by a UID command"*. So no conformant server can
    /// produce this shape, and it is the only deterministic way to hand the app
    /// a `MessageInfo` whose `uid` is nil (SwiftMail's
    /// `FetchMessageInfoHandler` creates one `MessageInfo` per `.start`
    /// sequence number and only fills `uid` from a `.uid` attribute, so an
    /// omitted item leaves the record present and its `uid` nil rather than
    /// dropping the record).
    ///
    /// It exists because "we could not parse the answer" and "the server said
    /// the message is gone" are the same ABSENCE downstream of a probe that
    /// reads a live set, and only the first must never retire an operation.
    /// Empty for every pre-existing test — while it stays empty the FETCH
    /// handler's extra condition is one `isEmpty` branch.
    func suppressFetchUid(in mailbox: String, uids: Set<Int>) {
        withState { $0.fetchUidSuppressedByMailbox[mailbox] = uids }
    }

    /// Test seam: make this mailbox's FETCH records omit the `INTERNALDATE` data
    /// item for these UIDs even though the client asked for it.
    ///
    /// Pair it with a fixture whose `Date:` header is not an RFC 5322 date
    /// (`SwiftMail`'s `parseEnvelopeDate` returns nil and leaves `MessageInfo.date`
    /// nil, silently and by design) and the client receives a FETCH record for a
    /// message it CANNOT materialise: `IMAPProvider.mapMessageInfo` returns nil
    /// when both date sources fail, and its own comment names the production
    /// trigger — a message the server has not finished indexing, "happens right
    /// after APPEND".
    ///
    /// That asymmetry is the whole point and cannot be produced any other way: the
    /// SERVER covered the message, the CLIENT dropped it, and every count taken
    /// after the provider's `compactMap` is therefore a SURVIVOR count. See
    /// `FetchCoverage`.
    func suppressFetchInternalDate(in mailbox: String, uids: Set<Int>) {
        withState { $0.fetchInternalDateSuppressedByMailbox[mailbox] = uids }
    }

    /// Test seam: emit NO FETCH record at all for these UIDs, while `SELECT` keeps
    /// counting them in `EXISTS` and every other command still sees them.
    ///
    /// This is the SHORT FETCH the app already observes in production — the
    /// `[IMAP-FETCH-GAP]` diagnostic exists precisely because a real server
    /// sometimes returns fewer records than the requested range holds. It is the
    /// second, independent way to make a full window LOOK short, and unlike a parse
    /// failure it leaves the client with no id for the missing message at all.
    /// `flagsInstead`: each FETCH reports the UID's flags in place of the record.
    func suppressFetchRecord(in mailbox: String, uids: Set<Int>, flagsInstead: Bool = false) {
        withState {
            $0.fetchRecordSuppressedByMailbox[mailbox] = uids
            if flagsInstead { $0.flagsForSuppressedRecords.insert(mailbox) } else { $0.flagsForSuppressedRecords.remove(mailbox) }
        }
    }

    /// Test seam: with the next FETCH in this mailbox, whatever UIDs it asks for,
    /// also send `* n FETCH (UID uid FLAGS (flags))` for `uid` (a message the
    /// mailbox holds): the unsolicited flag update another client's change causes,
    /// which RFC 9051 §7 lets a server send at any time. Consumed by one FETCH.
    /// `afterAnswers`: behind the answers to that FETCH, not in front of them.
    func injectUnsolicitedFetch(in mailbox: String, uid: Int, flags: [String], afterAnswers: Bool = false) {
        withState {
            if afterAnswers { $0.unsolicitedFetchAfterByMailbox[mailbox, default: [:]][uid] = flags } else {
                $0.unsolicitedFetchByMailbox[mailbox, default: [:]][uid] = flags
            }
        }
    }

    /// Test seam: a link too slow for large listings. Every flags-only FETCH (no
    /// ENVELOPE) in this mailbox that matches more than `overRecords` messages
    /// is held after it has read the mailbox, before it answers, until
    /// `releaseListingFetches(in:)`: the client's request timeout gives it up,
    /// whatever the timeout's length, and nothing is timed. Stays armed until
    /// `stopHoldingListingFetches(in:)`.
    func holdListingFetches(in mailbox: String, overRecords: Int) {
        withState { $0.listingHoldByMailbox[mailbox] = overRecords }
    }

    /// Let every listing FETCH held now in this mailbox answer; later ones are
    /// held again while the hold stays armed.
    func releaseListingFetches(in mailbox: String) {
        withState { $0.listingReleasesByMailbox[mailbox, default: 0] += 1 }
    }

    /// Disarm the hold of this mailbox's listing FETCHes and let the held ones answer.
    func stopHoldingListingFetches(in mailbox: String) {
        withState { state in
            state.listingHoldByMailbox[mailbox] = nil
            state.listingReleasesByMailbox[mailbox, default: 0] += 1
        }
    }

    /// How many records each flags-only FETCH answered in this mailbox matched, in order.
    func listingFetchSizes(in mailbox: String) -> [Int] {
        withState { $0.listingFetchSizesByMailbox[mailbox] ?? [] }
    }

    /// Test seam: answer the next UID SEARCH in this mailbox, whatever it asks,
    /// with a compact RFC 4731 `* ESEARCH (TAG ...) UID ALL <set>`, for example
    /// `1:50000000`: a sequence set a real server may send, which the client
    /// must not expand. Consumed by one SEARCH.
    func answerNextUIDSearch(in mailbox: String, all set: String) {
        withState { $0.compactUIDSearchAnswersByMailbox[mailbox, default: []].append("ALL \(set)") }
    }

    /// Test seam: answer the next UID SEARCH in this mailbox with
    /// `* ESEARCH (TAG …) UID <data>`, whatever it asks: `""` is RFC 4731's
    /// bare answer, `"COUNT 0"` its no-match answer to a COUNT request, and
    /// `"COUNT 3"` or `"MIN 2 MAX 9"` without ALL a non-compliant one. Consumed
    /// by one SEARCH; counted with the compact answers.
    func answerNextUIDSearch(in mailbox: String, esearchData data: String) {
        withState { $0.compactUIDSearchAnswersByMailbox[mailbox, default: []].append(data) }
    }

    /// Test seam: answer the next UID SEARCH in this mailbox with the tagged OK
    /// alone, no untagged SEARCH or ESEARCH response: an answer that lists
    /// nothing, not even an empty set. Consumed by one SEARCH; counted with the
    /// compact answers.
    func answerNextUIDSearchWithNoResult(in mailbox: String) {
        withState { $0.compactUIDSearchAnswersByMailbox[mailbox, default: []].append(nil) }
    }

    /// How many `answerNextUIDSearch(in:all:)` answers have been sent.
    func compactUIDSearchAnswersServed() -> Int {
        withState { $0.compactUIDSearchAnswersServed }
    }

    /// Test seam (T1.2b): make this mailbox's SELECT/EXAMINE omit the
    /// `* OK [UIDVALIDITY n]` untagged response entirely.
    ///
    /// ⚠ **RETRACTED (round 12) — this doc used to say "RFC 3501 §6.3.1 lists
    /// it as SHOULD, not MUST". That is FALSE.** §6.3.1 (SELECT) lists
    /// UIDVALIDITY among the *REQUIRED OK untagged responses* — UNSEEN,
    /// PERMANENTFLAGS, UIDNEXT, UIDVALIDITY — and adds that if it is missing,
    /// the server does not support unique identifiers. RFC 9051 §6.3.2 carries
    /// the same requirement. **This seam therefore models a NONCONFORMING
    /// server**, and that is exactly what makes it useful: it is the only
    /// deterministic way to produce the `walkEpoch == nil` wire shape the
    /// crawl's `SyncEngine.crawlEpochGate` has to decide about. Do not use it as
    /// evidence that omitting UIDVALIDITY is a legal server behaviour the app
    /// must accommodate.
    ///
    /// What IS true, and is the reason the app cannot just trust the parse:
    /// SwiftMail's `Mailbox.Selection.uidValidity` is non-optional with a
    /// `UIDValidity(0)` default, so a client that trusts it persists `0` as
    /// though it were an epoch and every later comparison becomes `0 == 0`.
    /// This is the only seam that produces the OMITTED-line wire shape;
    /// `setUidValidity(0, for:)` would instead send a literal `UIDVALIDITY 0`,
    /// which is not a shape any RFC-conformant server can produce (§2.3.1.1
    /// types UIDVALIDITY as `nz-number`).
    func suppressSelectUidValidity(for mailbox: String) {
        withState { state in _ = state.selectUidValiditySuppressed.insert(mailbox) }
    }

    /// Undo `suppressSelectUidValidity(for:)` — this mailbox's SELECT/EXAMINE
    /// reports `* OK [UIDVALIDITY n]` again from the next SELECT on.
    ///
    /// Added for round 12's NB4(b): a refusal that keys off "this pass observed
    /// no epoch" has to be shown BOTH ways — that it recurs for as long as the
    /// server keeps omitting the line (the permanent bound `crawlEpochGate` now
    /// discloses), and that one conformant SELECT clears it. Without an un-
    /// suppress, only the first half is testable and the disclosure stays
    /// one-sided.
    func restoreSelectUidValidity(for mailbox: String) {
        withState { state in _ = state.selectUidValiditySuppressed.remove(mailbox) }
    }

    /// Test seam: make this mailbox's SELECT/EXAMINE omit the
    /// `* OK [UIDNEXT n]` untagged response entirely.
    ///
    /// ⚠ **This models a NONCONFORMING server**, exactly like
    /// `suppressSelectUidValidity`. RFC 3501 §6.3.1 lists UIDNEXT among
    /// SELECT's REQUIRED OK untagged responses; §2.3.1.1 types it `nz-number`.
    /// It is nonetheless the only deterministic way to produce the wire shape
    /// the backfill crawl's `.fresh` branch has to decide about, because
    /// SwiftMail parses a missing line into `Mailbox.Selection.uidNext ==
    /// UID(0)` — indistinguishable from a report unless the client normalises
    /// it. `setMessages(…, [])` would instead make the fake send a real
    /// `UIDNEXT 1`, which is the OPPOSITE case (positive evidence of an empty
    /// mailbox), so the two are not interchangeable.
    func suppressSelectUidNext(for mailbox: String) {
        withState { state in _ = state.selectUidNextSuppressed.insert(mailbox) }
    }

    /// Undo `suppressSelectUidNext(for:)` — this mailbox's SELECT/EXAMINE
    /// reports `* OK [UIDNEXT n]` again from the next SELECT on. Needed for
    /// the same two-sided reason as `restoreSelectUidValidity`: a refusal that
    /// keys off "this SELECT reported no UIDNEXT" must be shown both to recur
    /// while the omission persists AND to clear on one conformant SELECT.
    func restoreSelectUidNext(for mailbox: String) {
        withState { state in _ = state.selectUidNextSuppressed.remove(mailbox) }
    }

    /// Test seams for an incomplete or edge SELECT (#755). `suppressSelectExists`
    /// drops `* n EXISTS` (nonconforming; SwiftMail reads it as 0);
    /// `setSelectHighestModSeq` reports a chosen HIGHESTMODSEQ (nil: the model's);
    /// `suppressSelectHighestModSeq` drops the HIGHESTMODSEQ line without NOMODSEQ.
    func suppressSelectExists(_ on: Bool, for mailbox: String) {
        withState { if on { $0.selectExistsSuppressed.insert(mailbox) } else { $0.selectExistsSuppressed.remove(mailbox) } }
    }
    /// Report `count` as the SELECT/EXAMINE EXISTS of `mailbox` (nil: the real count).
    func setSelectExists(_ count: Int?, for mailbox: String) {
        withState { $0.selectExistsOverride[mailbox] = count; $0.selectExistsOverrideUses[mailbox] = nil }
    }
    /// Report `count` as the EXISTS of the next `selects` SELECT/EXAMINEs of `mailbox` only; later ones report the real count.
    func setSelectExists(_ count: Int, forNext selects: Int, of mailbox: String) {
        withState { $0.selectExistsOverride[mailbox] = count; $0.selectExistsOverrideUses[mailbox] = selects }
    }
    func setSelectHighestModSeq(_ value: UInt64?, for mailbox: String) {
        withState { $0.selectHighestModSeqOverride[mailbox] = value }
    }
    func suppressSelectHighestModSeq(_ on: Bool, for mailbox: String) {
        withState { if on { $0.selectHighestModSeqSuppressed.insert(mailbox) } else { $0.selectHighestModSeqSuppressed.remove(mailbox) } }
    }

    /// Test seam: replace a mailbox's entire message list. Used to simulate
    /// the renumbering half of a UIDVALIDITY reset — a previously-meaningful
    /// UID now names a completely different ("decoy") message. Flags are
    /// NOT touched here; call `setFlags` separately to give a decoy message a
    /// known baseline distinct from whatever UID it now occupies.
    func setMessages(_ messages: [Message], in mailbox: String) {
        withState { state in
            state.messagesByMailbox[mailbox] = messages
            for message in messages { Self.noteAssignedUID(message.uid, in: mailbox, state: &state) }
        }
    }

    /// Test seam: from now on no mailbox hands out a UID twice, as RFC 3501
    /// requires within one UIDVALIDITY (see `State.uidHighWater`). A fuzzer
    /// that moves messages back and forth needs it: without it a UID freed by
    /// a move out is handed to the next message moved in.
    func enforceUidNonReuse() {
        withState { state in
            var highWater: [String: Int] = [:]
            for (mailbox, messages) in state.messagesByMailbox { highWater[mailbox] = messages.map(\.uid).max() ?? 0 }
            state.uidHighWater = highWater
        }
    }

    /// Test seam: the UID `mailbox` hands out next (`firstFreeUID`), for a
    /// test that places a message itself, as another client's MOVE or a new
    /// arrival would. Under `enforceUidNonReuse()` it is above every UID the
    /// mailbox ever held.
    func nextUID(in mailbox: String) -> Int {
        withState { Self.firstFreeUID(mailbox, existing: $0.messagesByMailbox[mailbox] ?? [], state: $0) }
    }

    /// The next UID `mailbox` hands out: one above its highest present UID,
    /// and, under `enforceUidNonReuse()`, above every UID it ever held.
    private static func firstFreeUID(_ mailbox: String, existing: [Message], state: State) -> Int {
        max(existing.map(\.uid).max() ?? 0, state.uidHighWater?[mailbox] ?? 0) + 1
    }

    private static func noteAssignedUID(_ uid: Int, in mailbox: String, state: inout State) {
        guard var highWater = state.uidHighWater else { return }
        highWater[mailbox] = max(highWater[mailbox] ?? 0, uid)
        state.uidHighWater = highWater
    }

    /// Test seam: the messages currently in `mailbox`, in mailbox order.
    func messages(in mailbox: String) -> [Message] {
        withState { $0.messagesByMailbox[mailbox] ?? [] }
    }

    /// Two-tier fuzzer (Testing Rule 11), tier-2 seam: every message
    /// CURRENTLY in `mailbox` paired with its current flags, in mailbox
    /// order. Lets a caller simulate a UIDVALIDITY reset FAITHFULLY —
    /// renumbering every message actually present (not just a hardcoded
    /// subset the caller already knows about) while carrying each one's
    /// flags forward to its new UID via `setFlags` — rather than a naive
    /// `setMessages([...fixed list...])` that silently drops (a) any
    /// message a concurrent gesture already placed in the mailbox the
    /// caller didn't account for (e.g. an undo's move-back landing just
    /// before the simulated reset) and (b) every flag already applied
    /// against the pre-reset UID (a real IMAP client addressing a message
    /// under its NEW post-reset UID would still see flags a persisting
    /// message accumulated — the fake losing them was a decoy-construction
    /// bug, not real UIDVALIDITY-reset semantics).
    func snapshotMessagesWithFlags(in mailbox: String) -> [(message: Message, flags: Set<String>)] {
        withState { state in
            (state.messagesByMailbox[mailbox] ?? []).map { msg in
                (msg, state.flagsByMailbox[mailbox]?[msg.uid] ?? [])
            }
        }
    }

    // MARK: - Invariant test layer, deliverable 1: wrong-message wire oracle

    /// Register the rfc822 Message-ID a test's current user intention
    /// targets, BEFORE performing the gesture that admits it. Accepts either
    /// a bracketed (`<id@host>`) or bare (`id@host`) form. OPT-IN — while no
    /// registration has ever been made on this server instance, every
    /// mutating command's check below is a no-op (see `State
    /// .expectedMutationRfcs`'s doc comment).
    ///
    /// Careful with legitimate multi-target ops: sibling expansion by rfc
    /// (the same message's Sent+INBOX copies) shares one rfc — register it
    /// once. A move's destination-append is the SAME message continuing
    /// under a new UID, not a second identity. A dedup delete ahead of an
    /// APPEND (draft re-save) targets the draft's OWN rfc — register that.
    func expectMutation(rfc822MessageId: String) {
        withState { state in _ = state.expectedMutationRfcs.insert(Self.normalizeOracleRfc(rfc822MessageId)) }
    }

    /// Batch convenience for `expectMutation(rfc822MessageId:)`.
    func expectMutations(_ rfc822MessageIds: some Sequence<String>) {
        withState { state in
            for id in rfc822MessageIds { state.expectedMutationRfcs.insert(Self.normalizeOracleRfc(id)) }
        }
    }

    /// Clears every registration — an empty set returns the oracle to
    /// silent. Call between phases/cells that want independently-scoped
    /// registrations (a stale registration from an earlier phase would mask
    /// a later phase's genuine violation by accident).
    func resetMutationExpectations() {
        withState { $0.expectedMutationRfcs = [] }
    }

    /// Every violation recorded since server start (or the last
    /// `clearWrongMessageViolations()`) — the "violations property" tests
    /// assert empty in teardown.
    func wrongMessageViolations() -> [WrongMessageViolation] {
        withState { $0.wrongMessageViolations }
    }

    /// Clears the violations log (distinct from `resetMutationExpectations()`,
    /// which only clears registrations). Rarely needed — most callers just
    /// assert `wrongMessageViolations().isEmpty` once, at the end.
    func clearWrongMessageViolations() {
        withState { $0.wrongMessageViolations = [] }
    }

    private static func normalizeOracleRfc(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
    }

    /// T4.S6b / INV-2 — the epoch-stamp half of the wire oracle. **A property of
    /// the WIRE, not of a column:** given every local header of a folder as
    /// `uid -> rfc822MessageId`, report each UID whose CURRENT occupant in
    /// `mailbox` is a different message.
    ///
    /// A caller asserts `isEmpty` on any end state where the folder carries an
    /// epoch. That is the executable form of "no folder row ever simultaneously
    /// holds a `lastKnownUidValidity` and a header whose UID the server says
    /// belongs to somebody else" — the state from which a bare-UID durable op
    /// mutates the wrong message (C3), one step before the
    /// `WrongMessageViolation` oracle would see the mutation itself.
    ///
    /// ⚠ **A UID the server does NOT currently serve is NOT a violation, and that
    /// is deliberate.** Another client deleting a message is routine on a perfectly
    /// intact mailbox, and it is indistinguishable on the wire from a renumber that
    /// happened to leave the UID vacant. Counting absence here would make the
    /// oracle fire on healthy fixtures — the same misreading
    /// `SyncEngine.classifyEpochVerificationSample` documents at length and refuses
    /// to make. This oracle reports only POSITIVE evidence: a UID that exists and
    /// holds someone else's message.
    ///
    /// Unlike `expectMutation`, this is not opt-in state on the server; it is a
    /// pure query over the current mailbox, so it can be called at any point
    /// without arming anything.
    func epochStampViolations(
        mailbox: String, localRfc822ByUID: [Int: String]
    ) -> [EpochStampViolation] {
        withState { state in
            let messages = state.messagesByMailbox[mailbox] ?? []
            let byUid = Dictionary(uniqueKeysWithValues: messages.map { ($0.uid, $0) })
            return localRfc822ByUID.compactMap { uid, localRfc in
                guard let msg = byUid[uid] else { return nil }
                let serverRfc = Self.normalizeOracleRfc(msg.messageID)
                guard serverRfc != Self.normalizeOracleRfc(localRfc) else { return nil }
                return EpochStampViolation(
                    mailbox: mailbox, uid: uid, localRfc: localRfc, serverRfc: serverRfc)
            }.sorted { $0.uid < $1.uid }
        }
    }

    /// Core check, called from INSIDE an already-held `withState` closure at
    /// every mutating command (STORE/MOVE/COPY/EXPUNGE, plain or
    /// UID-addressed), BEFORE the mutation is applied to `state`. Resolves
    /// each targeted UID to `mailbox`'s CURRENT occupant — the message about
    /// to be mutated — and records a violation when that occupant's
    /// Message-ID isn't in the registered set. A UID with no current
    /// occupant (e.g. a STORE racing an already-EXPUNGEd UID) has nothing to
    /// check and is silently skipped.
    ///
    /// ADR-IOS-061 item E (R4 hygiene): the checked-site set above
    /// (STORE/MOVE/COPY/EXPUNGE) is exhaustive only as long as every
    /// sequence-number/UID-mutating command routes through here — any
    /// FUTURE command handler this fake gains that reassigns/removes a
    /// message at a UID (e.g. a new STORE variant, RENAME with implicit UID
    /// reassignment) MUST call `recordOracleCheck` too, or the oracle goes
    /// silently blind to that command's wrong-message hazard.
    private func recordOracleCheck(command: String, mailbox: String, uids: some Sequence<Int>, state: inout State) {
        guard !state.expectedMutationRfcs.isEmpty else { return }
        let messages = state.messagesByMailbox[mailbox] ?? []
        let byUid = Dictionary(uniqueKeysWithValues: messages.map { ($0.uid, $0) })
        for uid in uids {
            guard let msg = byUid[uid] else { continue }
            let actualRfc = Self.normalizeOracleRfc(msg.messageID)
            guard !state.expectedMutationRfcs.contains(actualRfc) else { continue }
            state.wrongMessageViolations.append(WrongMessageViolation(
                command: command, mailbox: mailbox, uid: uid,
                expectedRfcs: state.expectedMutationRfcs, actualRfc: actualRfc
            ))
        }
    }

    enum ServerError: Error {
        case setup(String)
    }

    func start() throws {
        #if os(Linux)
        listenFd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        listenFd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard listenFd >= 0 else { throw ServerError.setup("socket() failed: \(errno)") }

        var yes: Int32 = 1
        setsockopt(listenFd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        #if !os(Linux)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        // The address itself, not any address: see `NWListener.onLoopbackAddress`.
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            close(listenFd)
            throw ServerError.setup("bind() failed: \(errno)")
        }

        guard listen(listenFd, 5) == 0 else {
            close(listenFd)
            throw ServerError.setup("listen() failed: \(errno)")
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listenFd, $0, &addrLen)
            }
        }
        self.port = Int(UInt16(bigEndian: boundAddr.sin_port))

        let fd = listenFd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptClient() }
        // Runs after `stop()`, when the server may be gone already: it closes the descriptor without the server.
        source.setCancelHandler { close(fd) }
        self.acceptSource = source
        source.resume()
    }

    /// `keepingHolds`: a held command stays held until the test releases it, for
    /// a test of the answer that comes after the stop.
    func stop(keepingHolds: Bool = false) {
        releaseGreetings()
        if !keepingHolds { withState { $0.heldGatesAbandoned = true } }
        acceptSource?.cancel()
        acceptSource = nil
        shutdownAllClientFds()
    }

    // MARK: - Message Builder

    /// Build a `Message` from an RFC 2822 text document with CRLF line endings.
    /// Parses a minimum set of headers and splits header/body on the first
    /// `CRLF CRLF`. `contentType` defaults to text/plain when the Content-Type
    /// header is missing.
    static func makeMessage(uid: Int, rfc822Text: String) -> Message {
        let raw = Data(rfc822Text.utf8)
        let headerEnd = raw.range(of: Data("\r\n\r\n".utf8))
            ?? raw.range(of: Data("\n\n".utf8))
        let headerData: Data
        let body: Data
        if let r = headerEnd {
            headerData = Data(raw[..<r.upperBound])
            body = Data(raw[r.upperBound...])
        } else {
            headerData = raw
            body = Data()
        }
        let headers = String(data: headerData, encoding: .utf8) ?? ""

        func header(_ name: String) -> String {
            let pattern = "(?m)^\(name):[ \t]*(.+?)[ \t]*$"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let match = regex.firstMatch(in: headers, range: NSRange(headers.startIndex..., in: headers)),
                  let range = Range(match.range(at: 1), in: headers) else { return "" }
            return String(headers[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let ctRaw = header("Content-Type")
        let ct: String
        let charset: String
        if ctRaw.contains(";") {
            let parts = ctRaw.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            ct = parts[0]
            charset = parts.first(where: { $0.lowercased().hasPrefix("charset=") })
                .map { String($0.dropFirst("charset=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) } ?? "utf-8"
        } else {
            ct = ctRaw.isEmpty ? "text/plain" : ctRaw
            charset = "utf-8"
        }

        let dateStr = header("Date")
        let internalDate: String
        // Use the shared RFC 2822 parser — accepts both "1 Oct" and "01 Oct"
        // (single-digit and zero-padded days), per RFC 5322 §3.3.
        if let date = EmailDateParsing.rfc2822.date(from: dateStr) {
            let imap = DateFormatter()
            imap.locale = Locale(identifier: "en_US_POSIX")
            imap.dateFormat = "dd-MMM-yyyy HH:mm:ss Z"
            internalDate = imap.string(from: date)
        } else {
            internalDate = "01-Jan-2026 00:00:00 +0000"
        }

        return Message(
            uid: uid,
            raw: raw,
            subject: header("Subject"),
            from: header("From"),
            to: header("To"),
            date: dateStr,
            internalDate: internalDate,
            messageID: header("Message-ID"),
            contentType: ct,
            charset: charset,
            body: body,
            headerData: headerData,
            customBodystructure: nil,
            partBodies: nil
        )
    }

    /// Build a `Message` with a custom multipart/rfc822 BODYSTRUCTURE and
    /// per-section body bodies. Use when the auto-parsed flat shape from
    /// `makeMessage(uid:rfc822Text:)` is insufficient — e.g., multipart
    /// bodies or nested `message/rfc822` parts.
    ///
    /// `headerData` is the top-level RFC 2822 headers (the part the client
    /// gets when it asks for `BODY[HEADER]`). `raw` is the full message bytes.
    static func makeMultipartMessage(
        uid: Int,
        subject: String,
        from: String,
        to: String,
        date: String,
        internalDate: String,
        messageID: String,
        rawHeader: String,
        fullMessage: Data,
        bodystructure: String,
        partBodies: [String: Data]
    ) -> Message {
        let header = Data(rawHeader.utf8)
        return Message(
            uid: uid,
            raw: fullMessage,
            subject: subject,
            from: from,
            to: to,
            date: date,
            internalDate: internalDate,
            messageID: messageID,
            contentType: "multipart/mixed",
            charset: "utf-8",
            body: Data(),
            headerData: header,
            customBodystructure: bodystructure,
            partBodies: partBodies
        )
    }

    // MARK: - Connection Handling

    private func acceptClient() {
        var clientAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let clientFd = withUnsafeMutablePointer(to: &clientAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                accept(listenFd, $0, &addrLen)
            }
        }
        guard clientFd >= 0 else { return }
        withState { $0.acceptedConnectionCount += 1 }
        // A late answer written after `stop()` shut the socket down fails with
        // EPIPE instead of raising SIGPIPE in the test host.
        var noSigPipe: Int32 = 1
        setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        trackClientFd(clientFd)

        // Strong: only `handleClient` closes a connection's fd (`stop()` shuts it
        // down), so the worker must run even if the server is released first.
        DispatchQueue.global().async { self.handleClient(fd: clientFd) }
    }

    /// Waits `seconds` before an answer while watching the connection. False
    /// when the client closed it meanwhile (the caller ends the session).
    private static func holdAnswer(fd: Int32, seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            var watched = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(max(1, min(50, deadline.timeIntervalSinceNow * 1_000)))
            guard poll(&watched, 1, waitMs) > 0 else { continue }
            var byte: UInt8 = 0
            if recv(fd, &byte, 1, MSG_PEEK) <= 0 { return false }
            // Bytes are waiting: they are read after the answer.
            usleep(10_000)
        }
        return true
    }

    private func handleClient(fd: Int32) {
        let held = withState { state -> Bool in
            guard state.greetingsHeld else { return false }
            state.heldGreetingCount += 1
            return true
        }
        if held { greetingGate.wait() }
        sendLine(fd: fd, "* OK [CAPABILITY \(capabilities.joined(separator: " "))] FakeIMAP ready\r\n")

        var buffer = Data()
        var authenticated = false
        var selectedMailbox: String?
        // Per connection (RFC 5161: ENABLE lasts for the session only).
        var qresyncEnabled = false
        // CONDSTORE switched on (RFC 7162 §3.1: ENABLE CONDSTORE or QRESYNC,
        // or SELECT/EXAMINE (CONDSTORE)).
        var condStoreEnabled = false
        let readBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 65536)
        defer { readBuf.deallocate() }

        var idleTag: String? = nil

        /// Blocking read of more bytes into `buffer`. Returns false when the
        /// connection closed (caller must stop processing this client).
        func readMore() -> Bool {
            let n = read(fd, readBuf, 65536)
            guard n > 0 else { return false }
            buffer.append(readBuf, count: n)
            return true
        }

        clientLoop: while true {
            if !readMore() { break }

            while let crlfRange = buffer.range(of: Data("\r\n".utf8)) {
                var lineData = buffer[buffer.startIndex..<crlfRange.lowerBound]
                var consumedThrough = crlfRange.upperBound

                // IMAP literal handling (RFC 3501 §4.3, RFC 7888 non-
                // synchronizing literals). NIOIMAP switches a long/otherwise
                // "unsafe" quoted-string argument (e.g. a HEADER search
                // criterion value) to a trailing `{N}` / `{N+}` literal
                // marker followed by exactly N raw bytes, then the command's
                // own terminating CRLF. This fake only ever needs to splice
                // ONE trailing literal per logical command line back in as a
                // quoted string — the CAPABILITY response above already
                // advertises LITERAL+, so a client is entitled to send one.
                while let spec = Self.trailingLiteralSpec(lineData) {
                    if spec.needsContinuationResponse {
                        sendLine(fd: fd, "+ OK\r\n")
                    }
                    while buffer.count < consumedThrough + spec.length {
                        if !readMore() { break clientLoop }
                    }
                    let literalBytes = buffer[consumedThrough..<(consumedThrough + spec.length)]
                    let literalString = String(data: literalBytes, encoding: .utf8) ?? ""
                    var afterLiteral = consumedThrough + spec.length
                    while buffer.count < afterLiteral + 2 {
                        if !readMore() { break clientLoop }
                    }
                    // The literal's raw bytes are followed by the command's
                    // own terminating CRLF (RFC 3501 literal syntax — no
                    // other separator is valid here).
                    guard buffer[afterLiteral] == 0x0D, buffer[afterLiteral + 1] == 0x0A else { break clientLoop }
                    afterLiteral += 2
                    lineData = Self.splicingLiteral(into: lineData, literal: literalString)
                    consumedThrough = afterLiteral
                }

                buffer = Data(buffer[consumedThrough...])
                guard let line = String(data: lineData, encoding: .utf8) else { continue }

                if let tag = idleTag, line.uppercased() == "DONE" {
                    // Recorded like any command (DONE is an IDLE
                    // continuation line, RFC 2177 — it never reaches the
                    // tagged-command parser below, so it must be logged
                    // here). Lets a test assert the "teardown sends DONE
                    // for an active IDLE session" invariant (the
                    // markDirty-IDLE fix's pin).
                    let mailboxAtDone = selectedMailbox
                    let doneDelay = withState { state -> Double? in
                        state.commandLog.append("DONE")
                        state.commandMailboxLog.append(mailboxAtDone)
                        _ = state.idlingFds.remove(fd)
                        return state.idleDoneReplyDelays.isEmpty ? nil : state.idleDoneReplyDelays.removeFirst()
                    }
                    // Held like a slow server holds it: a client that closes the
                    // connection meanwhile ends the session at once.
                    if let doneDelay, !Self.holdAnswer(fd: fd, seconds: doneDelay) { break clientLoop }
                    sendLine(fd: fd, "\(tag) OK IDLE terminated\r\n")
                    idleTag = nil
                    continue
                }

                let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
                guard parts.count >= 2 else {
                    sendLine(fd: fd, "* BAD Invalid command\r\n")
                    continue
                }

                let tag = parts[0]
                let command = parts[1].uppercased()
                let args = parts.count > 2 ? parts[2] : ""
                let recordedCommand = ([command] + (args.isEmpty ? [] : [args])).joined(separator: " ")
                let mailboxAtCommand = selectedMailbox
                let matchedFailure: InjectedFailure? = withState { state -> InjectedFailure? in
                    state.commandLog.append(recordedCommand)
                    state.commandMailboxLog.append(mailboxAtCommand)
                    state.commandLogByConnection[fd, default: []].append(recordedCommand)
                    let upper = recordedCommand.uppercased()
                    guard let key = state.injectedFailureCountdowns.keys.sorted().first(where: {
                        upper.contains($0) && !(state.injectedFailureCountdowns[$0] ?? []).isEmpty
                            && (state.injectedFailureCountdowns[$0]?.first?.mailbox).map { $0 == mailboxAtCommand } ?? true
                    }), var countdowns = state.injectedFailureCountdowns[key]
                    else { return nil }
                    if countdowns[0].skip == 0 {
                        let failure = countdowns[0]
                        if failure.persistent {
                            state.consumedInjectedFailureCount += 1
                            return failure
                        }
                        countdowns.removeFirst()
                        state.injectedFailureCountdowns[key] = countdowns
                        state.consumedInjectedFailureCount += 1
                        return failure
                    }
                    countdowns[0].skip -= 1
                    state.injectedFailureCountdowns[key] = countdowns
                    return nil
                }
                if let matchedFailure {
                    if matchedFailure.killConnection {
                        // Real dead TCP connection, not a protocol-level NO
                        // — no response at all. `loggedInFds` drops here too
                        // (not just in `closeClientFd`'s defensive cleanup)
                        // so `liveSessionCount()` reflects the death
                        // immediately, matching the wire reality this
                        // simulates.
                        // R12-F1 exclusion (i): this is the fuzzer's own
                        // deliberate fault injection simulating a genuinely
                        // dead transport, not an abandoned-but-still-alive
                        // `IMAPServer` a leak forgot to log out — excluded
                        // from `sessionsEndedWithoutLogout` via
                        // `testInitiatedCloseFds` (checked in
                        // `closeClientFd`, which the client-loop-exit path
                        // below still reaches after `break clientLoop`).
                        withState { state in
                            _ = state.loggedInFds.remove(fd)
                            _ = state.testInitiatedCloseFds.insert(fd)
                        }
                        // The end is sent before the close: after a bare close with the client's
                        // next requests still unread, macOS often never tells the client that the
                        // connection is gone, and its read then waits for its own time limit.
                        shutdown(fd, SHUT_RDWR)
                        break clientLoop
                    }
                    if let malformed = matchedFailure.malformedAnswer {
                        // No tagged answer: the client fails on these bytes, and
                        // may close the connection before the rest is written.
                        withState { $0.malformedAnswersSent += 1 }
                        sendLine(fd: fd, malformed)
                        continue
                    }
                    sendLine(fd: fd, "\(tag) \(matchedFailure.status) \(matchedFailure.message)\r\n")
                    continue
                }

                if command == "IDLE" {
                    // Idling only once the continuation is on the wire: a test
                    // that waits for `idlingSessionCount()` and then ends or
                    // notifies the session always reaches a session in IDLE, and
                    // the client reads `+ idling` before any BYE or untagged line.
                    // (Marked before the send, a test that waited for the logged
                    // IDLE command could end nothing: ios#1368.)
                    sendLine(fd: fd, "+ idling\r\n")
                    withState { _ = $0.idlingFds.insert(fd) }
                    idleTag = tag
                    continue
                }

                // Owner-directed adversarial fuzzer addendum: seeded
                // per-command latency (see `State.latencyInjection`) —
                // BLOCKING is fine here (this client's own dedicated
                // `DispatchQueue.global()` task, already blocking in
                // `readMore()` between commands; delaying its response
                // doesn't stall any OTHER connection).
                if let delayMs = withState({ drawLatencyDelayMs(command: command, state: &$0) }) {
                    usleep(UInt32(delayMs * 1000))
                }
                let stallSeconds: Double? = withState { state in
                    let upper = recordedCommand.uppercased()
                    guard let key = state.stalls.keys.sorted().first(where: {
                        upper.contains($0) && !(state.stalls[$0] ?? []).isEmpty
                    }) else { return nil }
                    return state.stalls[key]?.removeFirst()
                }
                if let stallSeconds { usleep(UInt32(stallSeconds * 1_000_000)) }
                if let roundTrip = withState({ $0.line?.roundTrip }) { usleep(UInt32(roundTrip * 1_000_000)) }
                let upperCommand = recordedCommand.uppercased()
                if let heldGate = claimHeldGate(where: { upperCommand.contains($0) }) {
                    waitAtHeldGate(heldGate)
                    if let refusal = withState({ $0.heldGateRefusals.removeValue(forKey: heldGate) }) {
                        sendLine(fd: fd, "\(tag) NO \(refusal)\r\n")
                        continue
                    }
                }
                let watchedSeconds: Double? = withState { state in
                    let upper = recordedCommand.uppercased()
                    guard let key = state.watchedStalls.keys.sorted().first(where: {
                        upper.contains($0) && !(state.watchedStalls[$0] ?? []).isEmpty
                    }) else { return nil }
                    return state.watchedStalls[key]?.removeFirst()
                }
                if let watchedSeconds, !Self.holdAnswer(fd: fd, seconds: watchedSeconds) { break clientLoop }
                let response = handleCommand(
                    tag: tag, command: command, args: args, fd: fd,
                    authenticated: &authenticated, selectedMailbox: &selectedMailbox,
                    qresyncEnabled: &qresyncEnabled, condStoreEnabled: &condStoreEnabled
                )
                let disconnectAfterCommit = withState { state -> Bool in
                    guard recordedCommand.uppercased().hasPrefix("UID MOVE "),
                          state.disconnectAfterUIDMoveCommitCount > 0 else { return false }
                    state.disconnectAfterUIDMoveCommitCount -= 1
                    _ = state.loggedInFds.remove(fd)
                    _ = state.testInitiatedCloseFds.insert(fd)
                    return true
                }
                if disconnectAfterCommit { break clientLoop }
                if let answerGate = claimHeldGate(where: {
                    $0.hasPrefix(Self.answerGatePrefix)
                        && upperCommand.contains(String($0.dropFirst(Self.answerGatePrefix.count)))
                }) {
                    waitAtHeldGate(answerGate)
                }
                sendLine(fd: fd, response)
                let closeAfterAnswer = withState { state -> Bool in
                    let upper = recordedCommand.uppercased()
                    guard let index = state.closeAfterAnsweringFragments.firstIndex(where: { upper.contains($0) }) else { return false }
                    state.closeAfterAnsweringFragments.remove(at: index)
                    _ = state.loggedInFds.remove(fd)
                    _ = state.testInitiatedCloseFds.insert(fd)
                    return true
                }
                if closeAfterAnswer { break clientLoop }
                if response.uppercased().contains("\(tag.uppercased()) OK") {
                    withState { state in
                        let upper = recordedCommand.uppercased()
                        guard let index = state.postResponseMailboxResets.firstIndex(where: {
                            upper.contains($0.commandFragment)
                        }) else { return }
                        let reset = state.postResponseMailboxResets.remove(at: index)
                        state.messagesByMailbox[reset.mailbox] = reset.messages
                        state.flagsByMailbox[reset.mailbox] = reset.flagsByUID
                        state.uidValidityByMailbox[reset.mailbox] = reset.uidValidity
                    }
                }

                if command == "LOGOUT" {
                    closeClientFd(fd)
                    return
                }
            }
        }

        closeClientFd(fd)
    }

    /// Bytes to be sent as they are, also where they aren't UTF-8: each stands in the text as one private-use character
    /// (U+F700 + byte), which `sendLine` turns back.
    static func rawBytes(_ bytes: [UInt8]) -> String {
        String(String.UnicodeScalarView(bytes.compactMap { Unicode.Scalar(0xF700 + UInt32($0)) }))
    }

    private func sendLine(fd: Int32, _ text: String) {
        let data = text.unicodeScalars.contains { (0xF700...0xF7FF).contains($0.value) }
            ? Data(text.unicodeScalars.flatMap { (0xF700...0xF7FF).contains($0.value) ? [UInt8($0.value - 0xF700)] : Array(String($0).utf8) })
            : Data(text.utf8)
        data.withUnsafeBytes { buf in
            guard let ptr = buf.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let piece = min(16_384, data.count - sent)
                paceLine(piece)
                let n = write(fd, ptr + sent, piece)
                if n <= 0 { return }
                sent += n
            }
        }
    }

    // MARK: - Command Handling

    private func handleCommand(tag: String, command: String, args: String, fd: Int32, authenticated: inout Bool, selectedMailbox: inout String?, qresyncEnabled: inout Bool, condStoreEnabled: inout Bool) -> String {
        switch command {
        case "CAPABILITY":
            return "* CAPABILITY \(capabilities.joined(separator: " "))\r\n\(tag) OK CAPABILITY completed\r\n"
        case "LOGIN":
            // Admission and the session's count in ONE lock: two concurrent
            // LOGINs can never both take the last slot under the limit.
            let limitRefusal = withState { state -> String? in
                if state.forcedLoginRefusals > 0, let max = state.maxLoggedInSessions {
                    state.forcedLoginRefusals -= 1
                    state.refusedLoginCount += 1
                    return "[UNAVAILABLE] Maximum number of connections from user+IP exceeded (mail_max_userip_connections=\(max))"
                }
                if let max = state.maxLoggedInSessions, state.loggedInFds.count >= max {
                    state.refusedLoginCount += 1
                    return "[UNAVAILABLE] Maximum number of connections from user+IP exceeded (mail_max_userip_connections=\(max))"
                }
                _ = state.loggedInFds.insert(fd)
                state.peakLoggedIn = max(state.peakLoggedIn, state.loggedInFds.count)
                // R12-F1: recorded separately from `loggedInFds` — see that
                // field's doc comment for why (it gets cleared early by
                // LOGOUT/kill, so it can't answer "did this fd EVER log in").
                _ = state.everLoggedInFds.insert(fd)
                state.lastLoggedInFd = fd
                return nil
            }
            if let limitRefusal { return "\(tag) NO \(limitRefusal)\r\n" }
            authenticated = true
            return "\(tag) OK LOGIN completed\r\n"
        case "ENABLE":
            guard authenticated else { return "\(tag) NO Not authenticated\r\n" }
            // RFC 5161 §3.1: ENABLE is valid only in the authenticated state.
            guard selectedMailbox == nil else {
                withState { $0.enableInSelectedStateCount += 1 }
                return "\(tag) BAD ENABLE is not allowed in the selected state\r\n"
            }
            let wanted = args.uppercased().split(separator: " ")
            let wantsQResync = wanted.contains("QRESYNC")
            if !(wantsQResync && capabilities.contains("QRESYNC")) {
                // ENABLE CONDSTORE (RFC 7162 §3.1).
                guard wanted.contains("CONDSTORE"), capabilities.contains("CONDSTORE") else {
                    return "* ENABLED\r\n\(tag) OK ENABLE completed\r\n"
                }
                let ignored = withState { state -> Bool in
                    state.enableCondStoreCountByConnection[fd, default: 0] += 1
                    return state.ignoresEnableCondStore
                }
                if ignored { return "* ENABLED\r\n\(tag) OK ENABLE completed\r\n" }
                condStoreEnabled = true
                return "* ENABLED CONDSTORE\r\n\(tag) OK ENABLE completed\r\n"
            }
            let ignored = withState { state -> Bool in
                state.enableQResyncCountByConnection[fd, default: 0] += 1
                return state.ignoresEnableQResync
            }
            if ignored { return "* ENABLED\r\n\(tag) OK ENABLE completed\r\n" }
            qresyncEnabled = true
            condStoreEnabled = true
            return "* ENABLED QRESYNC\r\n\(tag) OK ENABLE completed\r\n"
        case "SELECT", "EXAMINE":
            guard authenticated else { return "\(tag) NO Not authenticated\r\n" }
            // Spaces inside a quoted mailbox are address bytes, not delimiters.
            // A SELECT parameter list follows the name (RFC 4466).
            let mailbox = Self.firstQuoted(args)
                ?? String(args.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "")
            let resync = Self.qresyncParameter(args)
            if resync != nil, !qresyncEnabled {
                withState { $0.qresyncSelectWithoutEnableCount += 1 }
                return "\(tag) BAD QRESYNC not enabled\r\n"
            }
            if let includeNonexistentCode = withState({ $0.deletedMailboxes[mailbox] }) {
                // Deliberately two distinct real-world shapes: `[NONEXISTENT]`
                // (RFC 5530 §3) is a fast-path HINT the adapter may use, but
                // never the sole authority — a plain, code-less NO is exactly
                // as authoritative-refusable once the adapter's LIST probe
                // (not this response text) confirms absence.
                return includeNonexistentCode
                    ? "\(tag) NO [NONEXISTENT] Mailbox does not exist\r\n"
                    : "\(tag) NO Mailbox does not exist\r\n"
            }
            if withState({ $0.requireExistingMailboxes && !Self.mailboxExists(mailbox, in: $0) }) {
                return "\(tag) NO [NONEXISTENT] Mailbox does not exist\r\n"
            }
            selectedMailbox = mailbox
            if Self.parameterList(args).contains("CONDSTORE"), capabilities.contains("CONDSTORE") {
                condStoreEnabled = true
                withState { $0.condStoreSelectCount += 1 }
            }
            let reportsModSeq = condStoreEnabled
            let (messages, uidValidity, suppressUidValidity, suppressUidNext, suppressExists, existsOverride) = withState { state in
                (
                    state.messagesByMailbox[mailbox] ?? [],
                    state.uidValidityByMailbox[mailbox] ?? 1,
                    state.selectUidValiditySuppressed.contains(mailbox),
                    state.selectUidNextSuppressed.contains(mailbox),
                    state.selectExistsSuppressed.contains(mailbox),
                    Self.consumeSelectExistsOverride(mailbox, state: &state)
                )
            }
            let count = messages.count
            var uidnext = (messages.map(\.uid).max() ?? 0) + 1
            if let highWater = withState({ $0.uidHighWater?[mailbox] }) { uidnext = max(uidnext, highWater + 1) }
            var qresyncLines = ""
            if modelsModSeqs {
                qresyncLines = withState { state -> String in
                    let model = Self.observeQResync(mailbox, state: &state)
                    uidnext = max(model.maxUID, state.uidHighWater?[mailbox] ?? 0) + 1
                    guard reportsModSeq else { return "" }
                    if state.noModSeqMailboxes.contains(mailbox) { return "* OK [NOMODSEQ] No modseqs\r\n" }
                    var lines: String
                    if state.selectHighestModSeqSuppressed.contains(mailbox) {
                        lines = ""
                    } else {
                        let reported = state.selectHighestModSeqOverride[mailbox].map(String.init) ?? String(model.highestModSeq)
                        lines = "* OK [HIGHESTMODSEQ \(reported)] Highest\r\n"
                    }
                    guard let resync, resync.uidValidity == model.epoch else { return lines }
                    state.qresyncSelectCountByConnection[fd, default: 0] += 1
                    let vanished: [Int]
                    if state.lossyExpungeHistoryMailboxes.contains(mailbox) {
                        let live = Set(model.modSeqByUID.keys)
                        vanished = model.maxUID > 0 ? (1...model.maxUID).filter { !live.contains($0) } : []
                    } else {
                        vanished = model.expunged.filter { $0.modSeq > resync.modSeq }.map(\.uid)
                    }
                    if !vanished.isEmpty {
                        lines += "* VANISHED (EARLIER) \(Self.uidSetString(vanished))\r\n"
                    }
                    let sortedUIDs = messages.map(\.uid).sorted()
                    for (index, uid) in sortedUIDs.enumerated() {
                        guard let modSeq = model.modSeqByUID[uid], modSeq > resync.modSeq else { continue }
                        if state.qresyncOmitsArrivalsMailboxes.contains(mailbox),
                           (model.addedModSeq[uid] ?? 0) > resync.modSeq { continue }
                        let flagList = (model.flagsByUID[uid] ?? []).sorted().joined(separator: " ")
                        lines += "* \(index + 1) FETCH (UID \(uid) FLAGS (\(flagList)) MODSEQ (\(modSeq)))\r\n"
                    }
                    return lines
                }
            }
            // `suppressSelectUidValidity` drops the line entirely rather than
            // sending `UIDVALIDITY 0` — a real server never sends 0 (it is an
            // `nz-number`), so omission is the only faithful way to reach the
            // client-side default of `UIDValidity(0)`.
            let uidValidityLine = suppressUidValidity
                ? ""
                : "* OK [UIDVALIDITY \(uidValidity)] UIDs valid\r\n"
            // Same reasoning for UIDNEXT: `nz-number`, so omission — not
            // `UIDNEXT 0` — is the only faithful route to `UID(0)`.
            let uidNextLine = suppressUidNext
                ? ""
                : "* OK [UIDNEXT \(uidnext)] Predicted next UID\r\n"
            let existsLine = suppressExists ? "" : "* \(existsOverride ?? count) EXISTS\r\n"
            return """
            \(existsLine)* 0 RECENT\r
            \(uidValidityLine)\(uidNextLine)\(qresyncLines)* FLAGS (\\Seen \\Answered \\Flagged \\Deleted \\Draft)\r
            * OK [PERMANENTFLAGS (\\Seen \\Answered \\Flagged \\Deleted \\Draft \\*)] Flags permitted\r
            \(tag) OK [READ-WRITE] SELECT completed\r

            """
        case "STATUS":
            guard authenticated else { return "\(tag) NO Not authenticated\r\n" }
            return handleStatus(tag: tag, args: args, fd: fd)
        case "UID":
            guard let selectedMailbox else { return "\(tag) NO No mailbox selected\r\n" }
            return handleUID(tag: tag, args: args, mailbox: selectedMailbox, condStoreEnabled: &condStoreEnabled)
        case "FETCH":
            guard let selectedMailbox else { return "\(tag) NO No mailbox selected\r\n" }
            return handleFetch(tag: tag, args: args, uidMode: false, mailbox: selectedMailbox, condStoreEnabled: &condStoreEnabled)
        case "NAMESPACE":
            let (prefix, delimiter) = withState { ($0.personalNamespacePrefix, $0.hierarchyDelimiter) }
            return "* NAMESPACE ((\"\(prefix)\" \"\(delimiter)\")) NIL NIL\r\n\(tag) OK NAMESPACE completed\r\n"
        case "LIST":
            // Reflects actual mailbox presence (unlike the old static "always
            // INBOX" stub) so `mailboxConfirmedAbsent`'s LIST probe is
            // meaningfully exercised: a name is "present" only if it has a
            // `messagesByMailbox` entry and was never `markMailboxDeleted`.
            // `hideMailboxFromList` omits it HERE ONLY — the mailbox still
            // exists everywhere else, which is the whole point of that seam.
            //
            // RFC 5258 return options (`LIST "" "*" RETURN (SPECIAL-USE)`)
            // follow the pattern; they are cut off before the pattern is read.
            // A server that does not advertise LIST-EXTENDED rejects them, as
            // a real one that only parses the plain LIST does.
            let upperArgs = args.uppercased()
            let returnRange = upperArgs.range(of: " RETURN ")
            if returnRange != nil, !capabilities.contains("LIST-EXTENDED") {
                return "\(tag) BAD Could not parse command\r\n"
            }
            let patternArgs = returnRange.map { String(args[..<$0.lowerBound]) } ?? args
            let wantsSpecialUse = returnRange.map {
                upperArgs[$0.upperBound...].contains("SPECIAL-USE")
            } ?? false
            let pattern = patternArgs.replacingOccurrences(of: "\"", with: "")
                .split(separator: " ").map(String.init).last ?? "*"
            let (matches, delimiter, specialUse): ([String], String, [String: (attribute: String, onPlainList: Bool)]) = withState { state in
                (state.messagesByMailbox.keys
                    .filter { state.deletedMailboxes[$0] == nil }
                    .filter { !state.listHiddenMailboxes.contains($0) }
                    .filter { Self.imapListPatternMatches(pattern: pattern, name: $0) }
                    .sorted(),
                 state.hierarchyDelimiter,
                 state.specialUseAttributes)
            }
            var response = matches.map { name -> String in
                var attributes = "\\HasNoChildren"
                if let special = specialUse[name], special.onPlainList || wantsSpecialUse {
                    attributes += " \(special.attribute)"
                }
                return "* LIST (\(attributes)) \"\(delimiter)\" \"\(name)\"\r\n"
            }.joined()
            response += "\(tag) OK LIST completed\r\n"
            return response
        case "ID":
            return "* ID NIL\r\n\(tag) OK ID completed\r\n"
        case "EXPUNGE":
            // Plain (non-UID) EXPUNGE — RFC 3501 §6.4.3. Mailbox-WIDE: removes
            // every \Deleted-flagged message in the SELECTed mailbox, not just
            // a targeted set. This is what SwiftMail's MOVE fallback issues
            // when UIDPLUS is absent (`expungeMoveFallback`, SPEC-B4).
            guard let selectedMailbox else { return "\(tag) NO No mailbox selected\r\n" }
            withState { state in
                let sourceMessages = state.messagesByMailbox[selectedMailbox] ?? []
                let mailboxFlags = state.flagsByMailbox[selectedMailbox] ?? [:]
                let deletedUIDs = Set(sourceMessages.map(\.uid).filter { mailboxFlags[$0]?.contains("\\Deleted") ?? false })
                recordOracleCheck(command: "EXPUNGE", mailbox: selectedMailbox, uids: deletedUIDs, state: &state)
                state.messagesByMailbox[selectedMailbox] = sourceMessages.filter { !deletedUIDs.contains($0.uid) }
                for uid in deletedUIDs {
                    state.flagsByMailbox[selectedMailbox]?.removeValue(forKey: uid)
                }
            }
            return "\(tag) OK EXPUNGE completed\r\n"
        case "UNSELECT":
            // RFC 3691: leaves the selected mailbox and removes nothing.
            guard capabilities.contains("UNSELECT"), selectedMailbox != nil else { return "\(tag) BAD UNSELECT not possible\r\n" }
            selectedMailbox = nil
            return "\(tag) OK UNSELECT completed\r\n"
        case "NOOP":
            // A NOOP brings this connection's cached STATUS view up to date.
            withState { _ = $0.staleStatusByFd.removeValue(forKey: fd) }
            return "\(tag) OK NOOP completed\r\n"
        case "LOGOUT":
            withState {
                _ = $0.loggedInFds.remove(fd)
                $0.logoutFdLog.append(fd)
                // R12-F1: marks this session as "ended cleanly" for
                // `sessionsEndedWithoutLogout`'s predicate (consulted in
                // `closeClientFd`).
                _ = $0.loggedOutFds.insert(fd)
            }
            return "* BYE IMAP server shutting down\r\n\(tag) OK LOGOUT completed\r\n"
        case "APPEND":
            guard authenticated else { return "\(tag) NO Not authenticated\r\n" }
            return handleAppend(tag: tag, args: args)
        case "CREATE":
            // RFC 3501 §6.3.3: an existing name is refused (RFC 5530
            // `[ALREADYEXISTS]`); otherwise the mailbox exists, empty, from now on.
            guard authenticated else { return "\(tag) NO Not authenticated\r\n" }
            let mailbox = Self.firstQuoted(args) ?? args.trimmingCharacters(in: .whitespaces)
            let created = withState { state -> Bool in
                if Self.mailboxExists(mailbox, in: state) { return false }
                state.deletedMailboxes[mailbox] = nil
                state.messagesByMailbox[mailbox] = []
                return true
            }
            return created
                ? "\(tag) OK CREATE completed\r\n"
                : "\(tag) NO [ALREADYEXISTS] Mailbox already exists\r\n"
        default:
            return "\(tag) BAD Unknown command \(command)\r\n"
        }
    }

    /// STATUS (RFC 3501 §6.3.10) — the command IMAP delta sync uses to decide
    /// whether a folder changed WITHOUT selecting it. Answers only the
    /// attributes the client actually requested, so a capability the fake does
    /// not advertise stays genuinely absent from the reply (CONDSTORE's
    /// `HIGHESTMODSEQ` is the case that matters: SwiftMail only asks for it
    /// when the server advertises CONDSTORE, and inventing it here would let a
    /// test pass against a server shape that cannot exist). A fake constructed
    /// with `CONDSTORE` among its capabilities does answer it, from the
    /// `highestModSeqByMailbox` model. Does NOT change the connection's selected
    /// mailbox — that is the whole point of STATUS.
    /// Bring a mailbox's QRESYNC model up to date with its messages (see
    /// `State.qresyncByMailbox`). Returns the current model.
    @discardableResult
    private static func observeQResync(_ mailbox: String, state: inout State) -> QResyncMailbox {
        let messages = state.messagesByMailbox[mailbox] ?? []
        let flags = state.flagsByMailbox[mailbox] ?? [:]
        let epoch = state.uidValidityByMailbox[mailbox] ?? 1
        let currentUIDs = Set(messages.map(\.uid))
        let currentMax = messages.map(\.uid).max() ?? 0
        guard var model = state.qresyncByMailbox[mailbox], model.epoch == epoch else {
            let start = state.qresyncModSeqStartByMailbox.removeValue(forKey: mailbox)
                ?? (state.qresyncByMailbox[mailbox]?.highestModSeq ?? 0) + 1
            var modSeqs: [Int: Int] = [:]
            var flagSets: [Int: Set<String>] = [:]
            for uid in currentUIDs {
                modSeqs[uid] = start
                flagSets[uid] = flags[uid] ?? []
            }
            var model = QResyncMailbox(
                epoch: epoch, highestModSeq: start, modSeqByUID: modSeqs, flagsByUID: flagSets,
                maxUID: currentMax)
            model.addedModSeq = modSeqs
            state.qresyncByMailbox[mailbox] = model
            return model
        }
        var next: Int?
        func bump() -> Int {
            if let next { return next }
            let value = model.highestModSeq + 1
            next = value
            return value
        }
        for uid in currentUIDs.sorted() {
            let current = flags[uid] ?? []
            if model.flagsByUID[uid] != current || model.modSeqByUID[uid] == nil {
                if model.modSeqByUID[uid] == nil { model.addedModSeq[uid] = bump() }
                model.modSeqByUID[uid] = bump()
                model.flagsByUID[uid] = current
            }
        }
        let expungeKeepsModSeq = state.expungeKeepsHighestModSeqMailboxes.contains(mailbox)
        for uid in model.modSeqByUID.keys.sorted() where !currentUIDs.contains(uid) {
            model.expunged.append((uid, expungeKeepsModSeq ? model.highestModSeq : bump()))
            model.modSeqByUID.removeValue(forKey: uid)
            model.flagsByUID.removeValue(forKey: uid)
        }
        if let next { model.highestModSeq = next }
        model.maxUID = max(model.maxUID, currentMax)
        state.qresyncByMailbox[mailbox] = model
        return model
    }

    private static func uidSetString(_ uids: [Int]) -> String {
        let sorted = uids.sorted()
        var parts: [String] = []
        var index = 0
        while index < sorted.count {
            let start = sorted[index]
            var end = start
            while index + 1 < sorted.count && sorted[index + 1] == end + 1 {
                index += 1
                end = sorted[index]
            }
            parts.append(start == end ? "\(start)" : "\(start):\(end)")
            index += 1
        }
        return parts.joined(separator: ",")
    }

    /// Test seams for the QRESYNC model.
    func setNoModSeq(_ on: Bool, for mailbox: String) {
        withState { if on { $0.noModSeqMailboxes.insert(mailbox) } else { $0.noModSeqMailboxes.remove(mailbox) } }
    }
    func setLossyExpungeHistory(_ on: Bool, for mailbox: String) {
        withState { if on { $0.lossyExpungeHistoryMailboxes.insert(mailbox) } else { $0.lossyExpungeHistoryMailboxes.remove(mailbox) } }
    }
    func setStatusOmits(_ attributes: Set<String>, for mailbox: String) {
        withState { $0.statusOmittedAttributesByMailbox[mailbox] = attributes }
    }
    func setQResyncOmitsArrivals(_ on: Bool, for mailbox: String) {
        withState { if on { $0.qresyncOmitsArrivalsMailboxes.insert(mailbox) } else { $0.qresyncOmitsArrivalsMailboxes.remove(mailbox) } }
    }
    func setIgnoresEnableQResync(_ on: Bool) {
        withState { $0.ignoresEnableQResync = on }
    }

    /// Test seams for CONDSTORE without QRESYNC (#755).
    func setExpungeKeepsHighestModSeq(_ on: Bool, for mailbox: String) {
        withState { if on { $0.expungeKeepsHighestModSeqMailboxes.insert(mailbox) } else { $0.expungeKeepsHighestModSeqMailboxes.remove(mailbox) } }
    }
    func setSearchOmits(_ uids: Set<Int>, in mailbox: String) {
        withState { $0.searchOmittedUIDsByMailbox[mailbox] = uids }
    }
    /// Answer every UID SEARCH in this mailbox with `* ESEARCH (TAG …) UID ALL <set>`
    /// whatever was asked (a faulty or hostile server; RFC 4731 form). Nil stops it.
    func setSearchAnswersAll(_ set: String?, in mailbox: String) {
        withState { $0.searchAnswerAllByMailbox[mailbox] = set }
    }
    /// Every FETCH in `mailbox` that returns `templateUID` also returns a copy of
    /// its record at `sequence` with UID `uid`. Nil stops it.
    func setConflictingFetchRecord(templateUID: Int, sequence: Int, uid: Int, in mailbox: String) {
        withState { $0.conflictingFetchRecordByMailbox[mailbox] = (templateUID, sequence, uid) }
    }
    /// One line that every connection's answers share, as a phone's: its speed, and the wait before each answer. Nil ends it.
    func setLine(bytesPerSecond: Double?, roundTrip: TimeInterval = 0) {
        withState { $0.line = bytesPerSecond.map { ($0, roundTrip) } }
    }
    /// Waits until `bytes` more are through the line.
    private func paceLine(_ bytes: Int) {
        let free = withState { state -> Date? in
            guard let line = state.line else { return nil }
            state.lineFreeAt = max(Date(), state.lineFreeAt).addingTimeInterval(Double(bytes) / line.bytesPerSecond)
            return state.lineFreeAt
        }
        if let wait = free?.timeIntervalSinceNow, wait > 0 { usleep(UInt32(wait * 1_000_000)) }
    }
    /// How a request for named header lines (`HEADER.FIELDS`) is answered: with the lines asked for, with none of them,
    /// or with NIL.
    enum NamedHeaderAnswer: String, CaseIterable, Sendable { case asAsked, noLine, null }
    func setNamedHeaderAnswer(_ answer: NamedHeaderAnswer) {
        withState { $0.namedHeaderAnswer = answer }
    }
    /// The lines of `headerData` whose names are in `names` (uppercase), with their folds, and the blank line after them
    /// (RFC 3501 6.4.5).
    static func namedHeaderLines(_ names: Set<String>, in headerData: Data) -> String {
        var kept = "", keeps = false
        for line in String(decoding: headerData, as: UTF8.self).components(separatedBy: "\r\n") where !line.isEmpty {
            if !line.hasPrefix(" "), !line.hasPrefix("\t") {
                keeps = names.contains(line.prefix { $0 != ":" }.trimmingCharacters(in: .whitespaces).uppercased())
            }
            if keeps { kept += line + "\r\n" }
        }
        return kept + "\r\n"
    }
    func setIgnoresEnableCondStore(_ on: Bool) {
        withState { $0.ignoresEnableCondStore = on }
    }
    var enableCondStoreCountByConnection: [Int32: Int] { withState { $0.enableCondStoreCountByConnection } }
    var enableInSelectedStateCount: Int { withState { $0.enableInSelectedStateCount } }
    /// Every command each connection sent, in order, by connection (its fd).
    var commandLogByConnection: [Int32: [String]] { withState { $0.commandLogByConnection } }
    var condStoreSelectCount: Int { withState { $0.condStoreSelectCount } }
    var changedSinceFetchCount: Int { withState { $0.changedSinceFetchCount } }

    /// The oracle reads: ENABLE QRESYNC per connection, QRESYNC SELECTs per
    /// connection, and QRESYNC SELECTs refused for want of ENABLE.
    var enableQResyncCountByConnection: [Int32: Int] { withState { $0.enableQResyncCountByConnection } }
    var qresyncSelectCountByConnection: [Int32: Int] { withState { $0.qresyncSelectCountByConnection } }
    var qresyncSelectWithoutEnableCount: Int { withState { $0.qresyncSelectWithoutEnableCount } }
    /// The current HIGHESTMODSEQ of a mailbox in the QRESYNC model (observes it).
    func qresyncHighestModSeq(for mailbox: String) -> Int {
        withState { Self.observeQResync(mailbox, state: &$0).highestModSeq }
    }

    private func handleStatus(tag: String, args: String, fd: Int32) -> String {
        let response = currentStatusLine(tag: tag, args: args)
        // `setStatusStaleUntilNoop`: an answered STATUS line is this connection's
        // view of the mailbox until its next NOOP.
        guard response.hasPrefix("* STATUS"), let lineEnd = response.range(of: "\r\n") else { return response }
        let line = String(response[..<lineEnd.upperBound])
        let cached = withState { state -> String? in
            guard state.statusStaleUntilNoop else { return nil }
            if let earlier = state.staleStatusByFd[fd]?[args] { return earlier }
            state.staleStatusByFd[fd, default: [:]][args] = line
            return nil
        }
        guard let cached else { return response }
        return "\(cached)\(tag) OK STATUS completed\r\n"
    }

    private func currentStatusLine(tag: String, args: String) -> String {
        guard let openParen = args.firstIndex(of: "(") else {
            return "\(tag) BAD STATUS requires an attribute list\r\n"
        }
        let mailbox = args[args.startIndex..<openParen]
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: .init(charactersIn: "\""))
        if withState({ $0.deletedMailboxes[mailbox] }) != nil {
            return "\(tag) NO Mailbox does not exist\r\n"
        }
        let closeParen = args.firstIndex(of: ")") ?? args.endIndex
        let requested = args[args.index(after: openParen)..<closeParen]
            .split(separator: " ")
            .map { $0.uppercased() }

        let modSeqModel = modelsModSeqs
        let (count, unseen, uidNext, uidValidity, highestModSeq) = withState { state -> (Int, Int, Int, Int, Int) in
            let messages = state.messagesByMailbox[mailbox] ?? []
            let flags = state.flagsByMailbox[mailbox] ?? [:]
            let unseen = messages.filter { !(flags[$0.uid]?.contains("\\Seen") ?? false) }.count
            if modSeqModel {
                let model = Self.observeQResync(mailbox, state: &state)
                return (
                    messages.count, unseen, max(model.maxUID, state.uidHighWater?[mailbox] ?? 0) + 1,
                    state.uidValidityByMailbox[mailbox] ?? 1, model.highestModSeq)
            }
            return (
                messages.count,
                unseen,
                max(messages.map(\.uid).max() ?? 0, state.uidHighWater?[mailbox] ?? 0) + 1,
                state.uidValidityByMailbox[mailbox] ?? 1,
                0
            )
        }

        let omitted = withState { $0.statusOmittedAttributesByMailbox[mailbox] ?? [] }
        // RFC 7162 section 3.1.7: a mailbox without persistent mod-sequences
        // (SELECT answers NOMODSEQ) reports HIGHESTMODSEQ 0 in STATUS.
        let noModSeq = withState { $0.noModSeqMailboxes.contains(mailbox) }
        var parts: [String] = []
        for attribute in requested where !omitted.contains(attribute) {
            switch attribute {
            case "MESSAGES": parts.append("MESSAGES \(count)")
            case "RECENT": parts.append("RECENT 0")
            case "UNSEEN": parts.append("UNSEEN \(unseen)")
            case "UIDNEXT": parts.append("UIDNEXT \(uidNext)")
            case "UIDVALIDITY": parts.append("UIDVALIDITY \(uidValidity)")
            case "HIGHESTMODSEQ" where modSeqModel: parts.append("HIGHESTMODSEQ \(noModSeq ? 0 : highestModSeq)")
            default: continue // an attribute this fake does not model — never invent one
            }
        }
        return "* STATUS \"\(mailbox)\" (\(parts.joined(separator: " ")))\r\n\(tag) OK STATUS completed\r\n"
    }

    /// The top-level SELECT parameter names (RFC 4466), upper-cased: the words
    /// that open the parenthesized list after the mailbox name.
    private static func parameterList(_ args: String) -> Set<String> {
        guard let open = args.firstIndex(of: "(") else { return [] }
        return Set(args[args.index(after: open)...]
            .split(whereSeparator: { $0 == " " || $0 == "(" || $0 == ")" })
            .map { $0.uppercased() }
            .filter { $0.first?.isLetter == true })
    }

    /// The `(QRESYNC (uidvalidity modseq …))` SELECT parameter, if any.
    private static func qresyncParameter(_ args: String) -> (uidValidity: Int, modSeq: Int)? {
        guard let range = args.range(of: "QRESYNC (", options: .caseInsensitive) else { return nil }
        let numbers = args[range.upperBound...].split(whereSeparator: { $0 == " " || $0 == ")" })
        guard numbers.count >= 2, let uidValidity = Int(numbers[0]), let modSeq = Int(numbers[1]) else { return nil }
        return (uidValidity, modSeq)
    }

    /// RFC 3501 §6.3.11 APPEND — `mailbox [(flags)] ["date-time"] {N}<literal>`.
    /// By the time this runs, the outer line-reader has already spliced the
    /// trailing `{N}` literal back in as an escaped quoted string
    /// (`splicingLiteral`), so `args` is one flat string to hand-parse.
    /// Reuses `makeMessage(uid:rfc822Text:)` to build the stored `Message`
    /// from the literal's raw bytes — the SAME parser real fixture messages
    /// go through, so an appended draft round-trips with a correctly
    /// populated `messageID`/subject/etc.
    private func handleAppend(tag: String, args: String) -> String {
        var remaining = Substring(args)

        let mailbox: String
        if remaining.first == "\"" {
            remaining = remaining.dropFirst()
            guard let closeIdx = remaining.firstIndex(of: "\"") else {
                return "\(tag) BAD malformed APPEND (mailbox)\r\n"
            }
            mailbox = String(remaining[remaining.startIndex..<closeIdx])
            remaining = remaining[remaining.index(after: closeIdx)...]
        } else {
            guard let spaceIdx = remaining.firstIndex(of: " ") else {
                return "\(tag) BAD malformed APPEND (mailbox)\r\n"
            }
            mailbox = String(remaining[remaining.startIndex..<spaceIdx])
            remaining = remaining[spaceIdx...]
        }
        remaining = remaining.drop { $0 == " " }

        var flags: Set<String> = []
        if remaining.first == "(" {
            guard let closeIdx = remaining.firstIndex(of: ")") else {
                return "\(tag) BAD malformed APPEND (flags)\r\n"
            }
            let inside = remaining[remaining.index(after: remaining.startIndex)..<closeIdx]
            flags = Set(inside.split(separator: " ").map(String.init))
            remaining = remaining[remaining.index(after: closeIdx)...]
            remaining = remaining.drop { $0 == " " }
        }

        // Optional quoted date-time — present iff ANOTHER quoted token
        // (the message literal) follows it.
        if remaining.first == "\"" {
            let afterOpen = remaining.index(after: remaining.startIndex)
            if let closeIdx = remaining[afterOpen...].firstIndex(of: "\"") {
                let afterThis = remaining[remaining.index(after: closeIdx)...].drop { $0 == " " }
                if afterThis.first == "\"" {
                    remaining = afterThis
                }
            }
        }

        guard remaining.first == "\"" else {
            return "\(tag) BAD malformed APPEND (message)\r\n"
        }
        let afterOpen = remaining.index(after: remaining.startIndex)
        guard let closeIdx = remaining[afterOpen...].lastIndex(of: "\"") else {
            return "\(tag) BAD malformed APPEND (message)\r\n"
        }
        let raw = String(remaining[afterOpen..<closeIdx])
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")

        if withState({ $0.requireExistingMailboxes && !Self.mailboxExists(mailbox, in: $0) }) {
            return "\(tag) NO [TRYCREATE] Mailbox does not exist\r\n"
        }

        let (newUID, uidvalidity, appendUidWithheld) = withState { state -> (Int, Int, Bool) in
            let existing = state.messagesByMailbox[mailbox] ?? []
            if state.vanishAppendedMailboxes.contains(mailbox) {
                // The APPEND itself is fully honoured — the UID is consumed and
                // never reused (RFC 3501 §2.3.1.1) — and a concurrent actor then
                // removes the copy before this client's next command, so it is
                // simply never observable in `messagesByMailbox`.
                let nextUID = max(
                    existing.map(\.uid).max() ?? 0,
                    state.vanishedAppendUidHighWater[mailbox] ?? 0) + 1
                state.vanishedAppendUidHighWater[mailbox] = nextUID
                return (
                    nextUID,
                    state.uidValidityByMailbox[mailbox] ?? 1,
                    state.appendUidWithheldMailboxes.contains(mailbox))
            }
            let nextUID = Self.firstFreeUID(mailbox, existing: existing, state: state)
            Self.noteAssignedUID(nextUID, in: mailbox, state: &state)
            let message = Self.makeMessage(uid: nextUID, rfc822Text: raw)
            state.messagesByMailbox[mailbox, default: []].append(message)
            if !flags.isEmpty { state.flagsByMailbox[mailbox, default: [:]][nextUID] = flags }
            return (
                nextUID,
                state.uidValidityByMailbox[mailbox] ?? 1,
                state.appendUidWithheldMailboxes.contains(mailbox))
        }

        // RFC 4315 UIDPLUS — the APPENDUID response code is only advertisable
        // by a server that supports the UIDPLUS extension. Mirrors the UID
        // EXPUNGE vs. plain-EXPUNGE branch this fake and IMAPProvider already
        // apply for the destructive-delete path (`server.supportsUIDPlus`):
        // UID assignment/bookkeeping above is IDENTICAL either way — only the
        // wire advertisement changes, so a no-UIDPLUS fixture faithfully
        // forces IMAPProvider's saveDraft into its no-APPENDUID search-verify
        // fallback arm instead of silently still handing it APPENDUID.
        guard capabilities.contains("UIDPLUS") else {
            return "\(tag) OK APPEND completed\r\n"
        }
        // B1 — `withholdAppendUID(in:)`. RFC 4315 §3's mailbox-scoped exceptions
        // let a UIDPLUS server omit the code while UID EXPUNGE stays available.
        guard !appendUidWithheld else {
            return "\(tag) OK APPEND completed\r\n"
        }
        return "\(tag) OK [APPENDUID \(uidvalidity) \(newUID)] APPEND completed\r\n"
    }

    /// A UID SEARCH answer in the form a compliant server sends. Plain SEARCH
    /// (RFC 3501 §7.2.5): `* SEARCH` and the UIDs, nothing after the name when
    /// none match. ESEARCH (RFC 4731 §3.1): each asked option, but MIN, MAX and
    /// ALL are left out when nothing matches, while COUNT is always sent when
    /// asked; with no option asked, ALL is implied.
    /// The EXISTS override for one SELECT of `mailbox`, counting down a limited one.
    private static func consumeSelectExistsOverride(_ mailbox: String, state: inout State) -> Int? {
        guard let count = state.selectExistsOverride[mailbox] else { return nil }
        if let uses = state.selectExistsOverrideUses[mailbox] {
            if uses <= 1 {
                state.selectExistsOverride[mailbox] = nil
                state.selectExistsOverrideUses[mailbox] = nil
            } else {
                state.selectExistsOverrideUses[mailbox] = uses - 1
            }
        }
        return count
    }

    static func uidSearchReply(tag: String, uids: [String], esearch: Bool, request: String) -> String {
        let done = "\(tag) OK UID SEARCH completed\r\n"
        guard esearch else {
            return (uids.isEmpty ? "* SEARCH" : "* SEARCH \(uids.joined(separator: " "))") + "\r\n" + done
        }
        let upper = request.uppercased()
        let options: Set<String> = {
            guard let open = upper.range(of: "RETURN ("),
                  let close = upper[open.upperBound...].firstIndex(of: ")") else { return [] }
            return Set(upper[open.upperBound..<close].split(separator: " ").map(String.init))
        }()
        let numbers = uids.compactMap(Int.init).sorted()
        var data: [String] = []
        if options.contains("MIN"), let first = numbers.first { data.append("MIN \(first)") }
        if options.contains("MAX"), let last = numbers.last { data.append("MAX \(last)") }
        if (options.isEmpty || options.contains("ALL")), !numbers.isEmpty {
            data.append("ALL \(numbers.map(String.init).joined(separator: ","))")
        }
        if options.contains("COUNT") { data.append("COUNT \(numbers.count)") }
        let tail = data.isEmpty ? "" : " " + data.joined(separator: " ")
        return "* ESEARCH (TAG \"\(tag)\") UID\(tail)\r\n" + done
    }

    private func handleUID(tag: String, args: String, mailbox: String, condStoreEnabled: inout Bool) -> String {
        let parts = args.split(separator: " ", maxSplits: 1).map(String.init)
        guard let subcmd = parts.first?.uppercased() else {
            return "\(tag) BAD Missing UID subcommand\r\n"
        }
        let subargs = parts.count > 1 ? parts[1] : ""
        switch subcmd {
        case "FETCH":
            return handleFetch(tag: tag, args: subargs, uidMode: true, mailbox: mailbox, condStoreEnabled: &condStoreEnabled)
        case "SEARCH":
            let compact: String?? = withState { state in
                guard var queue = state.compactUIDSearchAnswersByMailbox[mailbox], !queue.isEmpty else { return nil }
                let next = queue.removeFirst()
                state.compactUIDSearchAnswersByMailbox[mailbox] = queue
                state.compactUIDSearchAnswersServed += 1
                return next
            }
            if let compact {
                guard let compact else { return "\(tag) OK UID SEARCH completed\r\n" }
                let data = compact.isEmpty ? "" : " \(compact)"
                return "* ESEARCH (TAG \"\(tag)\") UID\(data)\r\n\(tag) OK UID SEARCH completed\r\n"
            }
            // RFC 4731: a client that asked RETURN (…) of a server advertising
            // ESEARCH gets an ESEARCH answer, never an untagged SEARCH.
            let esearch = capabilities.contains("ESEARCH") && subargs.uppercased().contains("RETURN")
            // Every supported search key narrows ONE answer (RFC 3501 §6.4.4: keys
            // are ANDed): a HEADER "Message-ID" "<...>" key, the SINCE / BEFORE
            // date keys when the fixture opted in, and every `UID <set>` key,
            // each intersecting the others (#1076).
            let upper = subargs.uppercased()
            var messageIDQuery: String?
            let bracketSet = CharacterSet(charactersIn: "<>")
            if let range = upper.range(of: "HEADER \"MESSAGE-ID\"") {
                // Next quoted string after the criterion is the Message-ID pattern,
                // compared without angle brackets on either side.
                let after = subargs[range.upperBound...]
                messageIDQuery = (Self.firstQuoted(String(after)) ?? "").trimmingCharacters(in: bracketSet)
            }
            // The answer-wide seams below model a mailbox's whole-scan answer;
            // the exact-identity probe has never gone through them.
            if messageIDQuery == nil, let answer = withState({ $0.searchAnswerAllByMailbox[mailbox] }) {
                let data = answer.isEmpty ? "" : " ALL \(answer)"
                return "* ESEARCH (TAG \"\(tag)\") UID\(data)\r\n\(tag) OK UID SEARCH completed\r\n"
            }
            let all = withState { $0.messagesByMailbox[mailbox] ?? [] }
            if messageIDQuery == nil { passHeldGate(Self.searchSnapshotGateKey(mailbox)) }
            let honorsDates = withState { $0.honorsSearchDateCriteria }
            // Every `UID <set>` key, unless the fixture opted out: the token after
            // each standalone `UID` in the search arguments, resolved against the
            // SNAPSHOT `all` (not the live mailbox, which a held gate may have
            // changed since), and intersected with one another.
            let tokens = subargs.split(separator: " ").map(String.init)
            let snapshotUIDs = all.map(\.uid)
            let uidSets: [Set<Int>] = withState { $0.honorsSearchUIDSetCriterion }
                ? tokens.indices
                    .filter { tokens[$0].uppercased() == "UID" && $0 + 1 < tokens.count }
                    .map { Set(Self.resolveUIDSet(tokens[$0 + 1], againstMailboxUIDs: snapshotUIDs)) }
                : []
            let omitted: Set<Int> = messageIDQuery == nil ? withState { $0.searchOmittedUIDsByMailbox[mailbox] ?? [] } : []
            let undeletedOnly = tokens.contains { $0.uppercased() == "UNDELETED" }
            let flags = withState { $0.flagsByMailbox[mailbox] ?? [:] }
            // The date keys are read once per SEARCH and checked last among the
            // keys, on the messages the UID keys leave; none, no date check.
            let dateCriteria = honorsDates ? SearchDateCriteria(args: subargs) : nil
            let text = withState { $0.honorsSearchTextCriterion } ? Self.searchText(in: subargs) : nil
            let uids = all
                .filter { message in
                    messageIDQuery.map { message.messageID.trimmingCharacters(in: bracketSet).contains($0) } ?? true
                }
                .filter { message in uidSets.allSatisfy { $0.contains(message.uid) } }
                .filter { message in dateCriteria?.matches(message) ?? true }
                .filter { message in
                    text.map { String(decoding: message.raw, as: UTF8.self).range(of: $0, options: .caseInsensitive) != nil } ?? true
                }
                .filter { !omitted.contains($0.uid) }
                .filter { !undeletedOnly || !(flags[$0.uid] ?? []).contains("\\Deleted") }
                .map { String($0.uid) }
            return Self.uidSearchReply(tag: tag, uids: uids, esearch: esearch, request: subargs)
        case "STORE":
            let components = subargs.split(separator: " ", maxSplits: 1).map(String.init)
            guard components.count == 2 else { return "\(tag) BAD Invalid UID STORE\r\n" }
            let uids = parseUIDSet(components[0], in: mailbox)
            let operation = components[1].uppercased()
            let flags = Self.parenthesizedTokens(components[1])
            withState { state in
                recordOracleCheck(command: "UID STORE \(operation)", mailbox: mailbox, uids: uids, state: &state)
                var mailboxFlags = state.flagsByMailbox[mailbox] ?? [:]
                for uid in uids {
                    var current = mailboxFlags[uid] ?? []
                    if operation.contains("+FLAGS") {
                        current.formUnion(flags)
                    } else if operation.contains("-FLAGS") {
                        current.subtract(flags)
                    } else {
                        current = flags
                    }
                    mailboxFlags[uid] = current
                }
                state.flagsByMailbox[mailbox] = mailboxFlags
            }
            return "\(tag) OK UID STORE completed\r\n"
        case "MOVE":
            let components = subargs.split(separator: " ", maxSplits: 1).map(String.init)
            guard components.count == 2 else { return "\(tag) BAD Invalid UID MOVE\r\n" }
            let uids = Set(parseUIDSet(components[0], in: mailbox))
            let destination = components[1].trimmingCharacters(in: .init(charactersIn: "\""))
            if withState({ $0.deletedMailboxes[destination] != nil }) {
                return "\(tag) NO [TRYCREATE] UID MOVE destination does not exist\r\n"
            }
            let (moved, destinationUidValidity, withheld, mismatched, failureAfterCommit) = withState {
                state -> ([(source: Int, destination: Int)], Int, Set<Int>, Bool, MoveFailureAfterCommit) in
                recordOracleCheck(command: "UID MOVE", mailbox: mailbox, uids: uids, state: &state)
                // One-shot: the NEXT UID MOVE is the one that fails after
                // committing; a retry is served normally (#115). Read BEFORE the
                // commit, because `.possiblePartialCompletion` may cap how many
                // members are committed.
                let failureAfterCommit = state.moveFailureAfterCommit
                state.moveFailureAfterCommit = .none
                let sourceMessages = state.messagesByMailbox[mailbox] ?? []
                var moving = sourceMessages.filter { uids.contains($0.uid) }
                if case .possiblePartialCompletion(let limit) = failureAfterCommit, let limit {
                    moving = Array(moving.prefix(limit))
                }
                let committed = Set(moving.map(\.uid))
                state.messagesByMailbox[mailbox] = sourceMessages.filter { !committed.contains($0.uid) }

                var destinationMessages = state.messagesByMailbox[destination] ?? []
                var nextUID = Self.firstFreeUID(destination, existing: destinationMessages, state: state)
                var sourceFlags = state.flagsByMailbox[mailbox] ?? [:]
                var destinationFlags = state.flagsByMailbox[destination] ?? [:]
                var pairs: [(source: Int, destination: Int)] = []
                for message in moving {
                    destinationMessages.append(message.replacingUID(nextUID))
                    destinationFlags[nextUID] = sourceFlags.removeValue(forKey: message.uid) ?? []
                    pairs.append((source: message.uid, destination: nextUID))
                    nextUID += 1
                }
                state.messagesByMailbox[destination] = destinationMessages
                state.flagsByMailbox[mailbox] = sourceFlags
                state.flagsByMailbox[destination] = destinationFlags
                for pair in pairs { Self.noteAssignedUID(pair.destination, in: destination, state: &state) }
                return (
                    pairs,
                    state.uidValidityByMailbox[destination] ?? 1,
                    state.moveUidWithheldSourceUIDs,
                    state.moveUidCardinalityMismatch,
                    failureAfterCommit)
            }
            let reported = moved.filter { !withheld.contains($0.source) }
            if case .possiblePartialCompletion = failureAfterCommit {
                return "\(tag) NO UID MOVE may have partially completed\r\n"
            }
            guard capabilities.contains("UIDPLUS"), !reported.isEmpty else {
                return "\(tag) OK UID MOVE completed\r\n"
            }
            let sourceSet = reported.map { String($0.source) }.joined(separator: ",")
            let destinations = reported.map(\.destination)
            let advertisedDestinations = mismatched
                ? destinations + [(destinations.max() ?? 0) + 1]
                : destinations
            let destinationSet = advertisedDestinations.map(String.init).joined(separator: ",")
            if case .verifiedPartialCompletion = failureAfterCommit {
                return "* OK [COPYUID \(destinationUidValidity) \(sourceSet) \(destinationSet)] UID MOVE partially completed\r\n\(tag) NO UID MOVE ended after partial completion\r\n"
            }
            return "\(tag) OK [COPYUID \(destinationUidValidity) \(sourceSet) \(destinationSet)] UID MOVE completed\r\n"
        case "EXPUNGE":
            // ⚠ A PREVIOUS REVISION `trimmingCharacters(in: .whitespaces)`-ED THIS
            // ARGUMENT AND THAT WAS WRONG — it is restored to the raw value, with a
            // syntax check instead.
            //
            // RFC 4315 §2.1 gives `uid-expunge = "UID" SP "EXPUNGE" SP sequence-set`,
            // and RFC 3501 §9 defines `SP` as exactly ONE space; `sequence-set`
            // contains no whitespace at all. `handleUID` has already consumed the one
            // `SP`, so anything left in `subargs` that is not a bare sequence-set is a
            // syntax error and a conforming server answers `BAD`. `UID EXPUNGE  1:2`
            // (two spaces) is such an error, and normalising it made this fake ACCEPT
            // — and act destructively on — a command no real server would honour, i.e.
            // it certified a broken client as correct. The earlier complaint that the
            // untrimmed form "deleted NOTHING while still being answered OK" was half
            // right: the no-op was correct, the `OK` was not. This rejects the whole
            // command instead, which fixes the response without inventing the
            // deletion. No well-formed set contains whitespace, so nothing legal is
            // refused by this check.
            guard !subargs.isEmpty, !subargs.contains(where: { $0.isWhitespace }) else {
                return "\(tag) BAD Invalid UID EXPUNGE sequence-set\r\n"
            }
            let uids = Set(parseUIDSet(subargs, in: mailbox))
            withState { state in
                recordOracleCheck(command: "UID EXPUNGE", mailbox: mailbox, uids: uids, state: &state)
                // RFC 4315 §2.1: UID EXPUNGE removes "all messages that both have the
                // \Deleted flag set AND have a UID that is included in the specified
                // sequence set" — being NAMED is not sufficient. That is the whole
                // point of the command over plain EXPUNGE (whose own handler in this
                // fake has always filtered on \Deleted): it NARROWS an expunge to a
                // set, it does not authorise deleting undeleted mail. Without this,
                // the fake let a client destroy messages it had never marked, so any
                // wrong-message oracle downstream would bless that as correct.
                let mailboxFlags = state.flagsByMailbox[mailbox] ?? [:]
                let expunged = uids.filter { mailboxFlags[$0]?.contains("\\Deleted") ?? false }
                let sourceMessages = state.messagesByMailbox[mailbox] ?? []
                state.messagesByMailbox[mailbox] = sourceMessages.filter { !expunged.contains($0.uid) }
                for uid in expunged {
                    state.flagsByMailbox[mailbox]?.removeValue(forKey: uid)
                }
            }
            return "\(tag) OK UID EXPUNGE completed\r\n"
        case "COPY":
            // RFC 3501 §6.4.7 — leaves the SOURCE untouched, unlike MOVE.
            // This is the first step of SwiftMail's no-MOVE-capability
            // fallback (COPY + STORE \Deleted + EXPUNGE, SPEC-B4).
            let components = subargs.split(separator: " ", maxSplits: 1).map(String.init)
            guard components.count == 2 else { return "\(tag) BAD Invalid UID COPY\r\n" }
            let uids = Set(parseUIDSet(components[0], in: mailbox))
            let destination = components[1].trimmingCharacters(in: .init(charactersIn: "\""))
            let (copied, destinationUidValidity, withheld, descending, mismatched) = withState {
                state -> ([(source: Int, destination: Int)], Int, Set<Int>, Bool, Bool) in
                recordOracleCheck(command: "UID COPY", mailbox: mailbox, uids: uids, state: &state)
                let sourceMessages = state.messagesByMailbox[mailbox] ?? []
                let copying = sourceMessages.filter { uids.contains($0.uid) }
                var destinationMessages = state.messagesByMailbox[destination] ?? []
                var nextUID = Self.firstFreeUID(destination, existing: destinationMessages, state: state)
                let sourceFlags = state.flagsByMailbox[mailbox] ?? [:]
                var destinationFlags = state.flagsByMailbox[destination] ?? [:]
                var pairs: [(source: Int, destination: Int)] = []
                for message in copying {
                    destinationMessages.append(message.replacingUID(nextUID))
                    destinationFlags[nextUID] = sourceFlags[message.uid] ?? []
                    pairs.append((source: message.uid, destination: nextUID))
                    nextUID += 1
                }
                state.messagesByMailbox[destination] = destinationMessages
                state.flagsByMailbox[destination] = destinationFlags
                for pair in pairs { Self.noteAssignedUID(pair.destination, in: destination, state: &state) }
                return (
                    pairs,
                    state.uidValidityByMailbox[destination] ?? 1,
                    state.copyUidWithheldSourceUIDs,
                    state.copyUidDestinationsDescending,
                    state.copyUidCardinalityMismatch
                )
            }
            // RFC 4315 §3 — `COPYUID`. Mirrors the `APPENDUID` branch in
            // `handleAppend` exactly: the response code is only advertisable by
            // a server that implements UIDPLUS, the mailbox bookkeeping above
            // is IDENTICAL either way, and only the wire advertisement changes.
            // A no-UIDPLUS fixture therefore faithfully drives `IMAPProvider`'s
            // move into its "no evidence ⇒ no source cleanup" arm instead of
            // silently still being handed proof it would never get from such a
            // server. `COPYUID` is also omitted when the server copied nothing:
            // the grammar's two `uid-set`s cannot be empty, and a server with
            // nothing to report reports nothing.
            let reported = copied.filter { !withheld.contains($0.source) }
            guard capabilities.contains("UIDPLUS"), !reported.isEmpty else {
                return "\(tag) OK UID COPY completed\r\n"
            }
            let sourceSet = reported.map { String($0.source) }.joined(separator: ",")
            // G1 seam — the copies landed exactly as recorded above; only the
            // ORDER this line states them in changes.
            let destinationValues = descending
                ? reported.map(\.destination).sorted(by: >)
                : reported.map(\.destination)
            // Round-4 H3 seam — one EXTRA destination UID, so the two `uid-set`s
            // no longer correspond one-to-one. The mailbox bookkeeping above is
            // untouched: the copy really did land, exactly once, at the UID the
            // pairs record. Only the advertisement is unparseable.
            let advertisedDestinations = mismatched
                ? destinationValues + [(destinationValues.max() ?? 0) + 1]
                : destinationValues
            let destinationSet = advertisedDestinations.map(String.init).joined(separator: ",")
            return "\(tag) OK [COPYUID \(destinationUidValidity) \(sourceSet) \(destinationSet)] UID COPY completed\r\n"
        default:
            return "\(tag) BAD Unknown UID subcommand\r\n"
        }
    }

    /// Resolve an IMAP `sequence-set` into the UIDs it addresses IN `mailbox`.
    ///
    /// This parser feeds `recordOracleCheck` for every mutating command
    /// (`UID STORE`/`MOVE`/`COPY`/`EXPUNGE`), so it is the wrong-message
    /// oracle's own substrate. A set the parser resolves wrongly is a set the
    /// fake mutates wrongly, and every `wrongMessageViolations().isEmpty`
    /// downstream then certifies that wrongness as correct. THREE distinct ways
    /// to get it wrong are closed here — narrowing, widening, and exhausting
    /// memory — and the middle one is the dangerous one: a fake that mutates
    /// messages the client never addressed is strictly worse than one that
    /// mutates too few.
    ///
    /// **1. A range is inclusive of both endpoints AND order-independent.** RFC
    /// 3501 §9 annotates the `seq-range` production verbatim: *"two seq-number
    /// values and all values between these two regardless of order. Example:
    /// 2:4 and 4:2 are equivalent and indicate values 2, 3, and 4."* So `5:2`
    /// is not malformed and is not a narrower set than `2:5` — it is the SAME
    /// set, and a server that treats it otherwise is the one violating the
    /// protocol.
    ///
    /// Ordering the bounds is therefore both the RFC-correct reading and the
    /// only formulation that cannot trap. The naive `Array(bounds[0]...bounds[1])`
    /// is a `fatalError` — not a thrown error — whenever the lower bound
    /// exceeds the upper, which would kill the ENTIRE test process and take
    /// every unrelated result with it rather than failing one case.
    /// **Do NOT "fix" that trap by guarding the descending case away instead.**
    /// A `bounds[0] <= bounds[1]` guard falls through to a `bounds.first`
    /// fallback that silently NARROWS `5:2` to `[5]` — one UID where a real
    /// server touches four.
    ///
    /// **2. `*` is a BOUND to resolve, not a token to discard.** RFC 3501 §9
    /// defines it as "the largest number in use" — for a UID set, the mailbox's
    /// highest UID. A `compactMap { Int($0) }` over the bounds DROPS it, so
    /// `1:*` collapses to one surviving bound and narrows to `[1]`, `*:1`
    /// likewise to `[1]`, and a bare `*` to nothing at all. That is defect 1's
    /// silent narrowing wearing a different hat, which is why `*` is resolved
    /// against the mailbox rather than filtered out.
    ///
    /// **3. A malformed component contributes NOTHING — not a subset, and above
    /// all not a superset.** Dropping unparseable tokens and then branching on
    /// how many survived is how narrowing becomes WIDENING: `1:x:3` drops to
    /// `["1","3"]`, reads as a well-formed two-bound range, and expands to
    /// `[1, 2, 3]` — the fake mutates UID 2, which the client never addressed.
    /// Hence the `bounds.count == parts.count` check below: that comparison is
    /// load-bearing, because it is the only thing separating "every token
    /// parsed" from "some tokens vanished".
    ///
    /// **Intersection, not enumeration.** The set is resolved by FILTERING the
    /// mailbox's actual UIDs — exactly what the sibling `parseSequenceSet`
    /// already does — never by materialising the range. `Array(1...4294967295)`
    /// on a syntactically valid `1:4294967295` would attempt ~4 billion `Int`s;
    /// the filter is bounded by the mailbox's message count. It also makes the
    /// result RFC-correct for free — §6.4.8 says a UID that does not exist is
    /// simply ignored — and changes no existing UID's treatment, because
    /// `recordOracleCheck` downstream already skips absent UIDs
    /// (`guard let msg = byUid[uid] else { continue }`).
    ///
    /// **4. A BOUND MUST BE A REAL `nz-number`.** `Int(part)` is not a parser for
    /// the grammar: it accepts `0`, `-1`, `+1`, `007` and `4294967296`, none of
    /// which is an `nz-number` (RFC 3501 §9: `nz-number = digit-nz *DIGIT`, and
    /// §2.3.1.1 bounds a UID to 32 bits). Every one of those WIDENS — `0:2` and
    /// `-1:2` resolve to a range whose floor is below the mailbox's first UID and
    /// so sweep in messages the client never named, and `1:4294967296` reaches past
    /// the top of the UID space. Widening is the dangerous direction (see 3), and
    /// it is worse here than in a real server: a correct parser contributes
    /// NOTHING on these inputs, so every UID such a component resolves is a
    /// mutation with no legitimate counterpart at all. `parseNZNumber` below is
    /// therefore the only numeric conversion in this path — do not reintroduce a
    /// bare `Int(...)`.
    ///
    /// `*` resolves via `max()` rather than `parseSequenceSet`'s
    /// `messages.last?.uid`, and `max()` is what the RFC actually specifies.
    /// ⚠ An earlier revision of this sentence justified the two being
    /// interchangeable by claiming the fake maintains the mailbox in ascending-UID
    /// order because appends allocate `max + 1`. That is FALSE and was removed:
    /// `setMessages` installs a caller-supplied array VERBATIM, so a test may hold
    /// any order it likes and `messages.last?.uid` is then not the maximum. The
    /// sibling narrows on such a roster; this function does not, which is a reason
    /// to prefer `max()` rather than a reason the two agree.
    ///
    /// This hardening is deliberately REACHABILITY-INDEPENDENT. SwiftMail
    /// cannot emit `*` on the `UID STORE`/`MOVE`/`COPY`/`EXPUNGE` paths that
    /// reach here (`MessageIdentifierSet`'s `PartialRangeFrom` initialisers are
    /// wired only to its FETCH APIs, and `UID FETCH` routes to
    /// `parseSequenceSet`, which resolves `*` correctly), and it cannot emit a
    /// descending or malformed set at all. The fake's stated job is surviving
    /// OTHER clients and fuzzed command streams, and the fuzzers are the point
    /// — so this is held to the protocol, not to what the single client in this
    /// tree happens to send today.
    ///
    /// ⚑ NO REFERENCE — INVENTED. `v2final:TabMailTests/Infrastructure/FakeIMAPServer.swift:1389`
    /// declares `private func parseUIDSet(_ value: String) -> [Int]` with none
    /// of this: no mailbox parameter, no `*` handling, no malformed handling,
    /// and a bare `Array(bounds[0]...bounds[1])` — so the reference traps on a
    /// descending set and widens on `1:x:3`. It simply never exercised any of
    /// these inputs. There is nothing here to port.
    ///
    /// 🚨 **THIS METHOD TAKES `stateLock`, AND `stateLock` IS A NON-RECURSIVE
    /// `NSLock`.** It must only ever be called from OUTSIDE a `withState` closure.
    /// All four current callers (`UID STORE`/`MOVE`/`COPY`/`EXPUNGE`) resolve their
    /// set first and enter `withState` afterwards, sequentially — never nested. The
    /// natural-looking alternative deadlocks the whole fake: `recordOracleCheck`'s
    /// doc invites future mutating handlers to hook in, and such a handler would be
    /// written inside `withState` (that is where the mutation lives), where calling
    /// this self-relocks. Use the pure `resolveUIDSet(_:againstMailboxUIDs:)` from
    /// inside a held lock instead — it takes no lock and is what this wraps.
    func parseUIDSet(_ value: String, in mailbox: String) -> [Int] {
        withState { state in
            Self.resolveUIDSet(
                value, againstMailboxUIDs: (state.messagesByMailbox[mailbox] ?? []).map(\.uid))
        }
    }

    /// An IMAP `nz-number` bound, or nil for anything that is not one.
    ///
    /// RFC 3501 §9 defines `nz-number = digit-nz *DIGIT` — ASCII digits, no sign,
    /// no leading zero, non-zero — and §2.3.1.1 makes a UID a 32-bit value, so the
    /// accepted range is exactly `1 ... 4294967295`. This exists because `Int(_:)`
    /// accepts a strictly larger language than the grammar does, and every extra
    /// form it admits widens the resolved set. See `parseUIDSet`'s point 4.
    static func parseNZNumber(_ token: Substring) -> Int? {
        // 4294967295 is ten digits; anything longer cannot be in range, and the
        // length cap keeps a pathological token from reaching the conversion.
        guard !token.isEmpty, token.count <= 10 else { return nil }
        // Rejects `+`/`-` signs, underscores and whitespace — every one of which
        // `Int(_:)` either accepts (`+1`, `-1`) or would otherwise have to be caught
        // downstream.
        //
        // ⚠ The `isASCII` conjunct is BELT-AND-BRACES, and an earlier version of this
        // comment justified it backwards: it claimed `Character.isNumber` is true for
        // e.g. Arabic-Indic digits "which `Int(_:)` does accept". `Int(_:)` does NOT —
        // it accepts only ASCII digits with an optional leading sign, so `Int("١٢٣")`,
        // `Int("１２３")` and `Int("²")` are all nil (verified by execution). The
        // conjunct is therefore redundant against today's `Int(_:)` rather than
        // load-bearing. It is kept because it makes the accepted alphabet explicit at
        // the guard instead of implicit in a stdlib conversion — but do not delete the
        // `Int(_:)` range checks below in the belief that this line is what enforces
        // the grammar.
        guard token.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        // `digit-nz` — a leading zero is not an nz-number, so `007` is malformed
        // rather than 7, and `0` is rejected outright.
        guard token.first != "0" else { return nil }
        guard let value = Int(token), value >= 1, value <= Int(UInt32.max) else { return nil }
        return value
    }

    /// The pure core of `parseUIDSet` — split out so the parser's contract can
    /// be exercised directly against a known UID roster. See that method's doc
    /// comment for the defects this shape closes.
    static func resolveUIDSet(_ value: String, againstMailboxUIDs mailboxUIDs: [Int]) -> [Int] {
        // An empty mailbox addresses nothing, and `*` has no value to resolve
        // against — both answers are the same empty set.
        guard let maxUID = mailboxUIDs.max() else { return [] }
        let ascending = mailboxUIDs.sorted()
        var resolved: [Int] = []
        // `omittingEmptySubsequences: false` so `""` and `":"` survive as empty
        // tokens and get REJECTED below, instead of collapsing into a
        // zero-token component that a `.first` fallback would treat as valid.
        for component in value.split(separator: ",", omittingEmptySubsequences: false) {
            let parts = component.split(separator: ":", omittingEmptySubsequences: false)
            // A `seq-range` has exactly two bounds, a `seq-number` exactly one.
            // Anything else (`1:2:3`, `1:x:3`) is malformed.
            guard parts.count == 1 || parts.count == 2 else { continue }
            let bounds = parts.compactMap { part -> Int? in
                part == "*" ? maxUID : Self.parseNZNumber(part)
            }
            // THE load-bearing line: if any token failed to parse, the whole
            // component is malformed and contributes nothing. Without it the
            // surviving tokens get re-read as a shorter — or differently
            // shaped, hence WIDER — set than the client wrote.
            guard bounds.count == parts.count else { continue }
            let lo = min(bounds[0], bounds[bounds.count - 1])
            let hi = max(bounds[0], bounds[bounds.count - 1])
            resolved.append(contentsOf: ascending.filter { $0 >= lo && $0 <= hi })
        }
        return resolved
    }

    private static func parenthesizedTokens(_ value: String) -> Set<String> {
        guard let open = value.firstIndex(of: "("),
              let close = value[open...].firstIndex(of: ")") else { return [] }
        return Set(value[value.index(after: open)..<close].split(separator: " ").map(String.init))
    }

    /// Extract the first quoted token from a fragment. Used to parse
    /// `HEADER "Message-ID" "<id>"` arguments without a full tokenizer.
    private static func firstQuoted(_ s: String) -> String? {
        guard let open = s.firstIndex(of: "\"") else { return nil }
        let afterOpen = s.index(after: open)
        guard let close = s[afterOpen...].firstIndex(of: "\"") else { return nil }
        return String(s[afterOpen..<close])
    }

    /// Detects a trailing IMAP literal marker (`{N}` or `{N+}`, RFC 3501
    /// §4.3 / RFC 7888) at the end of a not-yet-terminated command line.
    /// `needsContinuationResponse` is true for the synchronizing `{N}` form
    /// (server must send `+ OK` before the client sends the N bytes) and
    /// false for the non-synchronizing `{N+}` form (client sends immediately
    /// — this fake's CAPABILITY advertises LITERAL+, so real clients use
    /// this form here).
    private static func trailingLiteralSpec(_ lineData: Data) -> (length: Int, needsContinuationResponse: Bool)? {
        guard let line = String(data: lineData, encoding: .utf8), line.hasSuffix("}"),
              let open = line.lastIndex(of: "{") else { return nil }
        var digits = line[line.index(after: open)..<line.index(before: line.endIndex)]
        let needsContinuationResponse: Bool
        if digits.hasSuffix("+") {
            needsContinuationResponse = false
            digits = digits.dropLast()
        } else {
            needsContinuationResponse = true
        }
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let length = Int(digits) else { return nil }
        return (length, needsContinuationResponse)
    }

    /// Replace a trailing `{N[+]}` literal marker with a quoted, escaped
    /// form of its now-known bytes, so the existing quoted-string-based
    /// command handlers (SELECT/SEARCH/etc.) parse the reconstructed line
    /// exactly as they would a client that chose quoted-string encoding.
    private static func splicingLiteral(into lineData: Data, literal: String) -> Data {
        guard let line = String(data: lineData, encoding: .utf8),
              let open = line.lastIndex(of: "{") else { return lineData }
        let prefix = line[line.startIndex..<open]
        let escaped = literal
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return Data("\(prefix)\"\(escaped)\"".utf8)
    }

    /// Minimal IMAP LIST pattern match (RFC 3501 §6.3.8): `*` matches any run
    /// of characters (including none), `%` likewise (this fake has no
    /// mailbox hierarchy to distinguish them from `*`). Every mailbox name
    /// this test infra uses is a flat identifier with no wildcard
    /// metacharacters of its own, so an exact match is used whenever the
    /// pattern itself has none.
    private static func imapListPatternMatches(pattern: String, name: String) -> Bool {
        guard !pattern.isEmpty, pattern != "*" else { return true }
        guard pattern.contains("*") || pattern.contains("%") else { return pattern == name }
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\%", with: ".*")
        guard let regex = try? NSRegularExpression(pattern: "^" + escaped + "$") else { return false }
        return regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }

    private func handleFetch(tag: String, args rawArgs: String, uidMode: Bool, mailbox: String, condStoreEnabled: inout Bool) -> String {
        let seqStr: String
        let itemsStr: String
        // A trailing `(CHANGEDSINCE n)` modifier (RFC 7162 §3.1.4.1): only
        // messages whose modseq is above n, and it switches CONDSTORE on.
        var args = rawArgs
        var changedSince: Int?
        if let range = rawArgs.range(of: #"\s*\(CHANGEDSINCE (\d+)\)\s*$"#, options: [.regularExpression, .caseInsensitive]) {
            let digits = rawArgs[range].filter(\.isNumber)
            guard capabilities.contains("CONDSTORE"), let value = Int(digits) else {
                return "\(tag) BAD CHANGEDSINCE not supported\r\n"
            }
            changedSince = value
            args = String(rawArgs[..<range.lowerBound])
            condStoreEnabled = true
        }
        let reportsModSeq = condStoreEnabled && modelsModSeqs

        if let parenOpen = args.firstIndex(of: "("),
           let parenClose = args.lastIndex(of: ")") {
            seqStr = String(args[args.startIndex..<parenOpen]).trimmingCharacters(in: .whitespaces)
            itemsStr = String(args[args.index(after: parenOpen)..<parenClose]).uppercased()
        } else {
            let fetchParts = args.split(separator: " ", maxSplits: 1).map(String.init)
            guard fetchParts.count == 2 else { return "\(tag) BAD Invalid FETCH arguments\r\n" }
            seqStr = fetchParts[0]
            itemsStr = fetchParts[1].uppercased()
        }

        let modSeqs: [Int: Int] = reportsModSeq
            ? withState { state -> [Int: Int] in
                if changedSince != nil { state.changedSinceFetchCount += 1 }
                return Self.observeQResync(mailbox, state: &state).modSeqByUID
            }
            : [:]
        let snapshot = withState { state in
            (
                messages: state.messagesByMailbox[mailbox] ?? [],
                flags: state.flagsByMailbox[mailbox] ?? [:],
                uidSuppressed: state.fetchUidSuppressedByMailbox[mailbox] ?? [],
                internalDateSuppressed: state.fetchInternalDateSuppressedByMailbox[mailbox] ?? [],
                recordSuppressed: state.fetchRecordSuppressedByMailbox[mailbox] ?? [],
                flagsForSuppressed: state.flagsForSuppressedRecords.contains(mailbox),
                conflicting: state.conflictingFetchRecordByMailbox[mailbox],
                unsolicited: state.unsolicitedFetchByMailbox.removeValue(forKey: mailbox) ?? [:],
                unsolicitedAfter: state.unsolicitedFetchAfterByMailbox.removeValue(forKey: mailbox) ?? [:],
                envelopeInReplyTo: state.envelopeCarriesInReplyTo
            )
        }
        passHeldGate(Self.snapshotGateKey(mailbox))
        let matched = parseSequenceSet(seqStr, uidMode: uidMode, messages: snapshot.messages)
        if itemsStr.contains("FLAGS"), !itemsStr.contains("ENVELOPE") {
            // The release count this FETCH waits past, when it is held.
            let heldUntil = withState { state -> Int? in
                state.listingFetchSizesByMailbox[mailbox, default: []].append(matched.count)
                guard let over = state.listingHoldByMailbox[mailbox], matched.count > over else { return nil }
                state.holdsStarted += 1
                return (state.listingReleasesByMailbox[mailbox] ?? 0) + 1
            }
            // This connection's own thread: holding it delays no other connection.
            if let heldUntil {
                while !withState({ ($0.listingReleasesByMailbox[mailbox] ?? 0) >= heldUntil || $0.heldGatesAbandoned }) {
                    usleep(2_000)
                }
                withState { $0.holdsFinished += 1 }
            }
        }
        var response = ""
        func addUnsolicited(_ updates: [Int: [String]]) {
            for (uid, flags) in updates.sorted(by: { $0.key < $1.key }) {
                guard let index = snapshot.messages.firstIndex(where: { $0.uid == uid }) else { continue }
                response += "* \(index + 1) FETCH (UID \(uid) FLAGS (\(flags.joined(separator: " "))))\r\n"
            }
        }
        addUnsolicited(snapshot.unsolicited)

        for msg in matched {
            // `suppressFetchRecord(in:uids:)` — the SHORT FETCH. The message stays
            // in the mailbox (so SELECT still counts it in EXISTS) but no record
            // for it reaches the client.
            if snapshot.recordSuppressed.contains(msg.uid) {
                if snapshot.flagsForSuppressed { addUnsolicited([msg.uid: ["\\Seen"]]) }
                continue
            }
            if let changedSince, (modSeqs[msg.uid] ?? 0) <= changedSince { continue }
            let seqnum = (snapshot.messages.firstIndex(where: { $0.uid == msg.uid }) ?? 0) + 1
            var fetchItems: [String] = []

            // `suppressFetchUid(in:uids:)` — the nonconforming shape RFC 3501
            // §6.4.8 forbids. Everything else about the record is unchanged, so
            // the client still receives a FETCH record for this message; only
            // the item that identifies WHICH message is missing.
            if (itemsStr.contains("UID") || uidMode), !snapshot.uidSuppressed.contains(msg.uid) {
                fetchItems.append("UID \(msg.uid)")
            }
            if itemsStr.contains("FLAGS") {
                let flags = (snapshot.flags[msg.uid] ?? []).sorted().joined(separator: " ")
                fetchItems.append("FLAGS (\(flags))")
            }
            // RFC 7162 §3.1.4.1: once CONDSTORE is enabled on the connection,
            // EVERY untagged FETCH response carries MODSEQ, whatever items were
            // asked for (a body fetch on a connection a listing enabled it on).
            if reportsModSeq, let modSeq = modSeqs[msg.uid] {
                fetchItems.append("MODSEQ (\(modSeq))")
            }
            if itemsStr.contains("ENVELOPE") {
                fetchItems.append("ENVELOPE \(buildEnvelope(msg, inReplyTo: snapshot.envelopeInReplyTo))")
            }
            // `suppressFetchInternalDate(in:uids:)` — the record still arrives, and
            // every other item is unchanged; only the server's delivery timestamp
            // is missing, so a fixture whose `Date:` header does not parse leaves
            // `mapMessageInfo` with no usable date at all.
            if itemsStr.contains("INTERNALDATE"), !snapshot.internalDateSuppressed.contains(msg.uid) {
                fetchItems.append("INTERNALDATE \"\(msg.internalDate)\"")
            }
            if itemsStr.contains("RFC822.SIZE") {
                fetchItems.append("RFC822.SIZE \(msg.raw.count)")
            }
            if itemsStr.contains("BODYSTRUCTURE") {
                let bs = msg.customBodystructure ?? buildBodystructure(msg)
                fetchItems.append("BODYSTRUCTURE \(bs)")
            }
            if itemsStr.contains("BODY[]") || itemsStr.contains("BODY.PEEK[]") {
                let rawStr = String(data: msg.raw, encoding: .utf8) ?? ""
                fetchItems.append("BODY[] {\(msg.raw.count)}\r\n\(rawStr)")
            }
            if itemsStr.contains("BODY[HEADER]") || itemsStr.contains("BODY.PEEK[HEADER]") {
                let headerStr = String(data: msg.headerData, encoding: .utf8) ?? ""
                fetchItems.append("BODY[HEADER] {\(msg.headerData.count)}\r\n\(headerStr)")
            }
            if let open = itemsStr.range(of: "BODY.PEEK[HEADER.FIELDS ("), let close = itemsStr[open.upperBound...].firstIndex(of: ")") {
                let asked = String(itemsStr[open.upperBound..<close])
                let names = Set(asked.replacingOccurrences(of: "\"", with: "").split(separator: " ").map(String.init))
                let answer = withState { $0.namedHeaderAnswer }
                let lines = Self.namedHeaderLines(answer == .asAsked ? names : [], in: msg.headerData)
                fetchItems.append("BODY[HEADER.FIELDS (\(asked))] " + (answer == .null ? "NIL" : "{\(lines.utf8.count)}\r\n\(lines)"))
            }
            if itemsStr.contains("BODY[TEXT]") || itemsStr.contains("BODY.PEEK[TEXT]") {
                let bodyStr = String(data: msg.body, encoding: .utf8) ?? ""
                fetchItems.append("BODY[TEXT] {\(msg.body.count)}\r\n\(bodyStr)")
            }
            // BODY[N] / BODY.PEEK[N] / BODY[N.M] — numeric section specifier.
            // Match sections registered in partBodies; emit literal-length bytes.
            if let sections = msg.partBodies {
                for (section, bytes) in sections {
                    // RFC 3501 §7.4.2: BODY[section] response echoes the section.
                    // Both peek and non-peek forms get the same BODY[<s>] key on
                    // the response side.
                    let patterns = [
                        "BODY[\(section)]",
                        "BODY.PEEK[\(section)]"
                    ]
                    if patterns.contains(where: { itemsStr.contains($0) }) {
                        let str = String(data: bytes, encoding: .utf8) ?? ""
                        fetchItems.append("BODY[\(section)] {\(bytes.count)}\r\n\(str)")
                    }
                }
            } else if msg.customBodystructure == nil,
                      ["BODY[1]", "BODY.PEEK[1]"].contains(where: { itemsStr.contains($0) }) {
                // RFC 3501 §6.4.5: part 1 of a non-multipart message is its body,
                // the flat single-part structure `buildBodystructure` describes.
                let str = String(data: msg.body, encoding: .utf8) ?? ""
                fetchItems.append("BODY[1] {\(msg.body.count)}\r\n\(str)")
            }

            response += "* \(seqnum) FETCH (\(fetchItems.joined(separator: " ")))\r\n"
            if let conflict = snapshot.conflicting, conflict.templateUID == msg.uid {
                let copied = fetchItems.map { $0 == "UID \(msg.uid)" ? "UID \(conflict.uid)" : $0 }
                response += "* \(conflict.sequence) FETCH (\(copied.joined(separator: " ")))\r\n"
            }
        }
        addUnsolicited(snapshot.unsolicitedAfter)

        response += "\(tag) OK \(uidMode ? "UID " : "")FETCH completed\r\n"
        return response
    }

    private func parseSequenceSet(_ seqStr: String, uidMode: Bool, messages: [Message]) -> [Message] {
        var results: [Message] = []
        for part in seqStr.split(separator: ",").map(String.init) {
            if part.contains(":") {
                let range = part.split(separator: ":").map(String.init)
                let start = Int(range[0]) ?? 1
                let end: Int
                if range.count > 1, range[1] != "*" {
                    end = Int(range[1]) ?? messages.count
                } else {
                    end = uidMode ? (messages.last?.uid ?? 0) : messages.count
                }
                for (index, msg) in messages.enumerated() {
                    let val = uidMode ? msg.uid : (index + 1)
                    if val >= start && val <= end { results.append(msg) }
                }
            } else if part == "*" {
                if let last = messages.last { results.append(last) }
            } else if let num = Int(part) {
                for (index, msg) in messages.enumerated() {
                    let val = uidMode ? msg.uid : (index + 1)
                    if val == num { results.append(msg) }
                }
            }
        }
        return results
    }

    // MARK: - Response Builders

    private func buildEnvelope(_ msg: Message, inReplyTo: Bool) -> String {
        if let envelope = msg.customEnvelope { return envelope }
        let date = quote(msg.date)
        let subject = quote(msg.subject)
        let fromAddr = buildAddrList(msg.from)
        let toAddr = buildAddrList(msg.to)
        let msgID = quote(msg.messageID)
        let inReplyToField = inReplyTo
            ? (Self.unfoldedHeaderValue("In-Reply-To", in: msg.headerData).map(quote) ?? "NIL")
            : "NIL"
        return "(\(date) \(subject) \(fromAddr) \(fromAddr) \(fromAddr) \(toAddr) NIL NIL \(inReplyToField) \(msgID))"
    }

    /// The unfolded value (RFC 5322 §2.2.3) of the first `name` field in a CRLF
    /// header block, or nil when it is absent or empty.
    static func unfoldedHeaderValue(_ name: String, in headerData: Data) -> String? {
        let unfolded = String(decoding: headerData, as: UTF8.self)
            .replacingOccurrences(of: "\r\n ", with: " ")
            .replacingOccurrences(of: "\r\n\t", with: " ")
        for line in unfolded.components(separatedBy: "\r\n") {
            guard let colon = line.firstIndex(of: ":"),
                  line[..<colon].caseInsensitiveCompare(name) == .orderedSame else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        return nil
    }

    private func buildAddrList(_ header: String) -> String {
        guard !header.isEmpty else { return "NIL" }
        let name: String
        let email: String
        if let angleOpen = header.firstIndex(of: "<"),
           let angleClose = header.firstIndex(of: ">") {
            name = String(header[header.startIndex..<angleOpen]).trimmingCharacters(in: .whitespaces)
            email = String(header[header.index(after: angleOpen)..<angleClose])
        } else {
            name = ""
            email = header.trimmingCharacters(in: .whitespaces)
        }
        guard email.contains("@") else { return "NIL" }
        let parts = email.split(separator: "@")
        let local = String(parts[0])
        let domain = String(parts[1])
        let nameQ = name.isEmpty ? "NIL" : quote(name)
        return "((\(nameQ) NIL \(quote(local)) \(quote(domain))))"
    }

    private func buildBodystructure(_ msg: Message) -> String {
        let ct = msg.contentType
        let parts = ct.split(separator: "/")
        let maintype = parts.first.map(String.init)?.uppercased() ?? "TEXT"
        let subtype = parts.count > 1 ? String(parts[1]).uppercased() : "PLAIN"
        let charset = msg.charset.uppercased()
        let size = msg.body.count
        let lines = msg.body.filter { $0 == UInt8(ascii: "\n") }.count
        return "(\"\(maintype)\" \"\(subtype)\" (\"CHARSET\" \"\(charset)\") NIL NIL \"7BIT\" \(size) \(lines))"
    }

    private func quote(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
