/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// PORT — reduced from v2final `DraftSaveOutcome` / `CreatedId` (82c9ce5c9).
/// A created address is provider-native; no display/header identifier may be
/// reinterpreted as mutation authority.
enum DraftCreatedAddress: Sendable, Equatable {
    case gmail(resourceId: String, containedMessageId: String?)
    case outlook(graphId: String)
    case imap(folder: String, uidValidity: Int, uid: Int)
    case demo(localId: String)
}

enum DraftSaveOutcome: Sendable, Equatable {
    case created(DraftCreatedAddress)
    /// The provider stored the copy but named no destructive-capable address for it (IMAP without
    /// APPENDUID). Only for a copy that landed: `DraftStore` does not upload those words again. An
    /// upload that failed, or may have, throws.
    case unaddressable
}

/// PORT — reduced typed delete seam from v2final commit 83205c5a7.
enum DraftDeleteIdentity: Sendable, Equatable {
    case gmail(resourceId: String)
    case gmailContainedMessage(messageId: String)
    case outlook(graphId: String)
    case imap(folder: String, uidValidity: Int, uid: Int)
    case demo(localId: String)
}

/// What the server says about a draft whose entry left the Drafts list (`EmailProvider.draftOnServer`).
enum DraftOnServer: Sendable, Equatable {
    /// Sent or deleted: the address names no draft any more.
    case gone
    /// Still there. `containedMessageId`: the message that holds it now, on a provider that gives a draft a new
    /// message at every save (Gmail).
    case held(containedMessageId: String?)
}

enum DraftDeleteAddressKind: String, Codable, Sendable {
    case providerResource
    case gmailContainedMessage
}

/// PORT adaptation of v2final's concrete registered-provider switch. This is
/// deliberately runtime truth, never the persisted Account.provider column.
enum DraftRuntimeIdentityKind: Sendable, Equatable {
    case gmail
    case outlook
    case imap
    case demo
    case unknown
}

struct FolderInfo: Sendable {
    let name: String
    let path: String // Server-side identifier (Gmail: label ID, IMAP: mailbox name)
    var role: FolderRole // var so the IMAP dedup pass can demote duplicate-role folders to .custom
    let unreadCount: Int
    let totalCount: Int
    let uidNext: Int? // IMAP only — for delta sync change detection
    let highestModSeq: Int? // IMAP CONDSTORE only — full-sync fetch-skip (Fix B task 4). nil = no CONDSTORE
    /// IMAP UIDVALIDITY — the folder's UID-numbering epoch (RFC 3501 §2.3.1.1).
    /// Carried on the folder-list path so the full sync can make the epoch
    /// DURABLE (`Folder.lastKnownUidValidity`); the delta path already gets it
    /// from `IMAPFolderStatus`. nil when the server didn't report it
    /// and for every non-IMAP provider — nil means UNKNOWN, never
    /// "unchanged", so callers must not synthesise a value from it.
    let uidValidity: Int?
    /// The server reported the folder's message count (IMAP: STATUS MESSAGES).
    /// False = `totalCount` is unknown (0 stands in), never a count of 0 (#755).
    let messageCountReported: Bool

    init(
        name: String, path: String, role: FolderRole, unreadCount: Int, totalCount: Int,
        uidNext: Int? = nil, highestModSeq: Int? = nil, uidValidity: Int? = nil, messageCountReported: Bool = true
    ) {
        self.messageCountReported = messageCountReported
        self.name = name
        self.path = path
        self.role = role
        self.unreadCount = unreadCount
        self.totalCount = totalCount
        self.uidNext = uidNext
        self.highestModSeq = highestModSeq
        self.uidValidity = uidValidity
    }
}

struct MessageHeaderInfo: Sendable {
    let messageId: String
    let rfc822MessageId: String? // RFC 2822 Message-ID header (device-independent, for cross-device AI cache probe)
    // `var`: the Outlook change reader fills both from a later by-id read (#1559).
    var inReplyTo: String? // RFC 2822 In-Reply-To header (parent message ID for thread detection)
    var references: [String] // RFC 2822 References header (ancestor chain for thread detection fallback)
    let threadId: String?
    let subject: String
    let from: String
    let fromAddress: String
    let to: String
    let cc: String
    let bcc: String
    let replyTo: String?
    /// DISPLAY and sort date — when the receiving server accepted the message
    /// (IMAP `INTERNALDATE`, Graph `receivedDateTime`, Gmail top `Received:`).
    let date: Date
    let snippet: String
    let isRead: Bool
    let isFlagged: Bool
    let hasAttachments: Bool
    let isReplied: Bool
    let isForwarded: Bool
    let actionTag: ActionTag?
    /// The provider's OWN order key when it differs from `date` — Gmail's
    /// `internalDate`, which `messages.list`, `after:`/`before:` and the `.date`
    /// stale window all reason in and which is NOT arrival time for
    /// Google-generated or Google-relayed mail (`MessageMetadata.providerDate`).
    /// Nil means "same as `date`": IMAP and Graph order by their receipt field.
    /// Sync arithmetic reads `providerOrderDate`, never this raw optional.
    var providerDate: Date? = nil
    /// The key sync windows and backfill cutoffs must use — see `providerDate`.
    var providerOrderDate: Date { providerDate ?? date }
    /// User label IDs extracted during message parse (Gmail: label IDs, IMAP: custom keywords).
    /// Excludes tm_* labels (handled by ActionTag) and system labels.
    /// Empty for providers that don't support labels.
    var userLabelIds: [String] = []
    /// Whether `userLabelIds` is a complete provider-authoritative set. Gmail
    /// cannot classify opaque `Label_N` IDs until its label catalog has loaded;
    /// fail closed so an early delta cannot erase valid local membership.
    ///
    /// PORT — `v2final:TabMail/Providers/EmailProvider.swift`
    /// `MessageHeaderInfo.userLabelIdsAreAuthoritative` (commit `a75196398`).
    /// The `false` default IS the fail-closed direction: a provider that has
    /// not proven its remote set is exact must never be read as one that has.
    ///
    /// ⚑ CONSUMED since #882 by `ChangeRecord.init(header:)`: a change record
    /// carries the header's labels as the message's whole set (which REPLACES a
    /// stored row's set in the change apply) only when this is true. The
    /// producers: Gmail from its catalog (the change reader loads it before
    /// reading a message), Graph from "selected `categories` and saw the field".
    /// IMAP has no change reader, so its headers never reach that consumer; the
    /// paragraph below about IMAP holds the day one does.
    ///
    /// Earlier text: ⚑ CURRENTLY UNCONSUMED ON v3. The reference reads it in
    /// `SyncEngineFullSync` as `remoteSetIsAuthoritative:`, which gates a
    /// reconcile that REPLACES local membership with the remote set. The flag
    /// lands with the catalog it describes so the guard exists BEFORE a
    /// reconcile does — a reconcile added later against a defaulted-true or
    /// absent flag is the half-port shape. `IMAPProvider` must set it `true`
    /// (its keyword FETCH is authoritative, as in the reference) at the same
    /// time any consumer lands, or IMAP labels fail closed forever.
    ///
    /// ⚠️ THIS BLOCK ALSO ASSERTED, UNTIL ROUND 18, THAT *"v3's label writers
    /// are insert-only … and never delete a junction row, so there is nothing
    /// here yet that could erase membership."* **The first clause is true and
    /// the conclusion drawn from it was FALSE.** The eraser is not a label
    /// writer at all, so a census of label writers structurally could not see
    /// it (`MIS-008` — a grep result is a claim about the DATA MODEL it
    /// assumes): `messageUserLabel.messageId` declares
    /// `.references("messageHeader", onDelete: .cascade)`, so **deleting a
    /// `messageHeader` row erases that message's junction rows**, and the two
    /// optimistic-Sent dedup blocks in `SyncEngineDeltaSync` (the Gmail one and
    /// the Exchange one) do exactly that before re-inserting the incoming
    /// header. Both now carry the replaced header's `MessageUserLabel` rows
    /// across the replacement, alongside the body they already carried, so the
    /// erasure is mitigated at those two sites — but the general fact stands
    /// and any NEW header deleter inherits it. Pinned by
    /// `SentDedupUserLabelCarryTests`.
    var userLabelIdsAreAuthoritative = false
    /// The server reports this message with the `\Deleted` system flag — RFC 3501
    /// §2.3.2, *"the message is 'deleted' for removal by later EXPUNGE"*. The
    /// message is still ON the server and still owns its UID; it is **pending
    /// removal**, and the sync merge therefore treats it as not present for
    /// display (`IOS-IMAP-001`, decision D3).
    ///
    /// `false` for every provider with no such notion — Gmail and Exchange remove
    /// a message from a folder outright rather than flagging it — and the default
    /// IS that direction: a provider that cannot observe the flag must never be
    /// read as one that observed its absence.
    ///
    /// ⚠ **This is a display-PRESENCE signal, never a windowing one.** A fetch's
    /// cardinality and its UID floor must keep counting `\Deleted` records,
    /// because they describe what the FETCH COVERED; narrowing either by this flag
    /// would widen stale-deletion past the covered slice, which is the
    /// ADR-IOS-042 / MIS-IOS-002 data-loss shape. See
    /// `SyncEngine.selectStaleHeaders`, which separates the two deliberately.
    var isDeletedOnServer = false
}

struct AttachmentInfo: Sendable, Codable {
    let filename: String
    let contentType: String
    let section: String  // MIME section for IMAP fetch, or attachment ID for Gmail
    let size: Int
    let encoding: String?  // Content-Transfer-Encoding (e.g. "base64", "quoted-printable") for IMAP decoding
    /// Section of the enclosing `message/rfc822` part when this attachment lives
    /// inside an attached `.eml`. `nil` for top-level attachments. Enables
    /// `AttachmentListView` to show only top-level chips while
    /// `EmlAttachmentPreview` surfaces the nested ones, and prevents Forward
    /// carry-over from duplicating attachments already inside a carried `.eml`.
    ///
    /// Added after initial ship — optional so Codable decoding of pre-existing
    /// `attachmentsJSON` rows (without this key) defaults to nil (= top-level).
    /// Older records show all attachments flat until next body re-fetch.
    let parentEmlSection: String?
    /// `true` on an attached email whose own files are not in the message's
    /// attachment list: the provider lists them only when the user opens that
    /// email, through `EmailProvider.fetchAttachedEmailAttachments`, because
    /// listing them costs the files' bytes. Otherwise `nil`: the files of an
    /// attached email, if any, are in the list with `parentEmlSection`.
    ///
    /// Optional for the same reason as `parentEmlSection`: a row stored before
    /// this key decodes it as `nil`, and `nil` is not encoded.
    let filesListedOnOpen: Bool?

    init(
        filename: String, contentType: String, section: String, size: Int, encoding: String?,
        parentEmlSection: String? = nil, filesListedOnOpen: Bool = false
    ) {
        self.filename = filename
        self.contentType = contentType
        self.section = section
        self.size = size
        self.encoding = encoding
        self.parentEmlSection = parentEmlSection
        self.filesListedOnOpen = filesListedOnOpen ? true : nil
    }

    init(_ ref: AttachmentRef) {
        self.init(
            filename: ref.filename, contentType: ref.contentType, section: ref.section, size: ref.size,
            encoding: ref.encoding, parentEmlSection: ref.parentEmlSection)
    }

    /// `AttachmentRef.files(of:section:encoding:)`, as the app keeps them.
    static func files(of email: EmlParsing.Parsed, section: String, encoding: String?) -> [AttachmentInfo] {
        AttachmentRef.files(of: email, section: section, encoding: encoding).map(AttachmentInfo.init)
    }
}

/// What a provider gives for an attached email opened from its row (`EmailProvider.fetchAttachedEmail`).
enum AttachedEmail: Sendable {
    /// The email itself, or a file named like one.
    case bytes(Data)
    /// Its `tm-eml-section` marker, and whether its files are still to be listed (`AttachmentInfo.filesListedOnOpen`).
    case marker(html: String, filesListedOnOpen: Bool)
}

/// A downloaded inline image, shown where the body references its Content-ID.
/// A provider passes every inline image it downloaded here and lists every one it
/// did not (past the cap, a failed download, no Content-ID); the render lists a
/// downloaded one the body does not show (`BodyRenderer.render`, `file`).
struct InlineImage: Sendable {
    let contentId: String   // e.g. "image001.png@01D12345" (without angle brackets)
    let contentType: String // e.g. "image/png"
    let data: Data
    /// The image as a file, listed when the body does not show it. nil for a
    /// draft read (the draft copy carries the image itself) and for a part that
    /// is not an image.
    let file: AttachmentInfo?

    init(contentId: String, contentType: String, data: Data, file: AttachmentInfo? = nil) {
        self.contentId = contentId
        self.contentType = contentType
        self.data = data
        self.file = file
    }
}

struct FullMessageInfo: Sendable {
    let header: MessageHeaderInfo
    let htmlBody: String?
    let textBody: String?
    let attachments: [AttachmentInfo]
    let inlineImages: [InlineImage]
    /// Pre-fetched ICS calendar data (from pipelined batch fetch).
    /// When present, renderBody skips the separate fetchAttachment call.
    let icsData: Data?
    /// #217: the decoded bytes of `attachments`, keyed by `AttachmentInfo.section`,
    /// when the read already downloaded them (an IMAP draft copy, read in full under
    /// its proven UIDVALIDITY). nil = fetch each attachment on its own.
    let attachmentData: [String: Data]?
    /// When a draft copy (`fetchDraftCopy`) was last saved on the server, for a provider whose
    /// header date is not that time (Outlook edits a draft in place). nil: the header's date.
    var draftSavedAt: Date? = nil
    /// A plain text of the email's own did not arrive with this read (`IMAPFetchMapping.isMissingOwnPlainText`).
    var textMissing = false
    /// The email's parts couldn't be read (`IMAPProvider.bodyInfos`): it is not one without a text. Only a read of several
    /// emails says so here, so that the others go on; the read of one email throws `ProviderStructureUnreadable`.
    var partsUnread = false

    init(header: MessageHeaderInfo, htmlBody: String?, textBody: String?, attachments: [AttachmentInfo] = [], inlineImages: [InlineImage] = [], icsData: Data? = nil, attachmentData: [String: Data]? = nil) {
        self.header = header
        self.htmlBody = htmlBody
        self.textBody = textBody
        self.attachments = attachments
        self.inlineImages = inlineImages
        self.icsData = icsData
        self.attachmentData = attachmentData
    }
}

/// Narrow capability: probe whether a message with the given RFC 2822 Message-ID
/// currently exists in a folder on the server. Used by the backfill body queue
/// to disambiguate an IMAP UID miss (potentially a UIDVALIDITY remap) from a
/// genuinely deleted message BEFORE removing the local header row.
///
/// Only providers that need such disambiguation conform. IMAPProvider conforms
/// in production. REST providers (Gmail/Exchange) already get a clean 404
/// signal from `fetchMessagesBatch` and don't need this probe.
protocol MessageExistenceProbe: Sendable {
    /// Resolve the CURRENT server UID(s) for an RFC 2822 Message-ID in a folder.
    /// Empty array = confirmed not present. Used by the backfill body queue to re-key a UID-remapped
    /// header in place (old UID dead, message alive under a new UID) instead of
    /// retrying the dead UID forever — deep-history remaps are never realigned by
    /// full-sync, whose stale/remap window only covers recent messages.
    func currentUIDs(rfc822MessageId: String, folderPath: String) async throws -> [String]
}

/// How a provider's windowed `fetchMessages(limit:)` orders its results, which
/// determines the safe dimension for stale-detection's "overlap window".
/// - `.uid`: IMAP returns the highest UIDs (archive-time order, DECORRELATED from
///   message date). The stale window MUST be UID-based — a date-based window
///   over-deletes when an old-dated message is archived into a fresh high UID.
/// - `.date`: Gmail/Exchange return the most recent by date → date-based window.
enum StaleWindowMode: Sendable { case uid, date }

/// What the SERVER reported about the window a windowed fetch asked for, stated
/// BEFORE any client-side narrowing.
///
/// 🚨 **EXHAUSTION, COMPLETENESS AND "THE SERVER HAS NO MORE" ARE STATEMENTS
/// ABOUT SERVER COVERAGE — NEVER ABOUT HOW MANY ROWS WE CHOSE TO MATERIALISE.**
/// Every `fetchMessages` implementation ends in a client-side narrowing:
/// `IMAPProvider.mapMessageInfo` returns nil when BOTH `internalDate` and the
/// envelope `Date:` fail to parse, `ExchangeProvider.parseGraphMessage` returns
/// nil without `receivedDateTime`, and `GmailProvider` drops the same nils inside
/// its task group (`ProviderBrokenDateTests` proves those paths are intentional
/// and reachable). So `.count` on the returned array means "returned AND
/// parseable", and a survivor count can never prove coverage: one malformed
/// sibling shrinks it, and a consumer reading it as "the whole folder came back"
/// then deletes every local row the fetch never went near — the
/// ADR-IOS-042 / MIS-IOS-002 mass-deletion shape reached through a different door.
///
/// The evidence carried here already existed at the fetch site and was discarded:
/// IMAP reads `Mailbox.Selection.messageCount` two lines above its own FETCH, and
/// the raw `infos.count` is already used by the `[IMAP-FETCH-GAP]` diagnostic;
/// Gmail and Graph both know how many refs their list call returned.
/// A folder's counters as one listing's own selection reported them.
struct ListingCounters: Sendable, Equatable {
    let messageCount: Int
    /// Nil when the selection did not report one.
    let uidNext: Int?
    /// Nil when the selection did not report one (no CONDSTORE on it).
    let highestModSeq: Int?
}

/// The HIGHESTMODSEQ a STATUS reported for a folder before its listing started,
/// with the UIDVALIDITY that STATUS reported (#1893). A listing whose own session
/// proved no MODSEQ stores this one instead (`SyncEngine.countersToStore`).
struct StatusModSeq: Sendable, Equatable {
    let highestModSeq: Int
    let uidValidity: Int

    /// Nil unless both values are known (`knownModSeq`, `knownUidValidity`).
    init?(highestModSeq: Int?, uidValidity: Int?) {
        guard let modSeq = SyncEngine.knownModSeq(highestModSeq),
              let epoch = SyncEngine.knownUidValidity(uidValidity) else { return nil }
        self.highestModSeq = modSeq
        self.uidValidity = epoch
    }
}

struct FetchCoverage: Sendable, Equatable {
    /// How many records the SERVER named for the window this fetch asked about,
    /// counted before any `compactMap`. `0` on `.unproven` means "no evidence",
    /// and every consumer must read it that way — never as "the server is empty".
    var serverRecordCount: Int

    /// True ONLY when the server itself proved this window spans the ENTIRE
    /// folder. For IMAP that is `SELECT`'s `EXISTS` being at most the requested
    /// limit AND a FETCH record coming back for every one of them, so a SHORT
    /// FETCH (the `[IMAP-FETCH-GAP]` diagnostic's subject) reads as a window
    /// rather than as complete knowledge.
    var spansEntireFolder: Bool

    /// Ids the server NAMED in this window that the client could not
    /// materialise. They are treated as PRESENT — a consumer asking "does the
    /// server still have this?" must answer yes, or it deletes a message over a
    /// transient parse or fetch failure. That includes an id whose own fetch
    /// answered that it is gone: its row stays until a later full sync no
    /// longer lists it.
    var unmaterialisedIds: Set<String>

    /// The folder's counters as the selection that served this listing
    /// reported them, nil when the listing proved nothing about the folder.
    /// The one source the engine writes a folder's counters from and runs the
    /// count-driven deletion check on (ADR-IOS-051 amendment). A provider whose
    /// listing has no such selection leaves it nil.
    var counters: ListingCounters? = nil

    /// The folder's selection gave no usable count (IMAP: SELECT sent no
    /// EXISTS, or one no mailbox can hold), so this pass could not list it at
    /// all. Proves nothing, like `.unproven`, but it is the server's answer,
    /// not a listing that started and fell short: it does not hold back the
    /// account's full-sync stamp (#755).
    var notListable = false

    /// Fail-closed: a provider that cannot report coverage proves nothing.
    /// Never re-derive this from the returned array's count.
    static let unproven = FetchCoverage(
        serverRecordCount: 0, spansEntireFolder: false, unmaterialisedIds: [])

    /// The selection gave no usable count: see `notListable`.
    static let selectionNotListable = FetchCoverage(
        serverRecordCount: 0, spansEntireFolder: false, unmaterialisedIds: [], notListable: true)
}

/// Where the backfill progress bar's denominator comes from, held by the
/// provider (in memory, from requests it makes anyway).
enum ProgressTotal: Sendable, Equatable {
    /// No server total: the denominator is the stored row count (Gmail when its
    /// profile read fails; providers without one).
    case none
    /// The provider has a total, but not before this launch's first folder list:
    /// until it has, progress is the database's own (stored and settled
    /// messages, the walk's completed state), with no UID scope and no server
    /// total (#1273).
    case notKnownYet
    /// The account's message total (Gmail: the profile's; Exchange: the sum of
    /// `totalItemCount` over its last complete folder list).
    case messages(Int)
    /// IMAP: each folder path's STATUS UIDNEXT from the last folder list. The
    /// numerator is the crawl's UID walk, so the denominator is in UID space.
    case uidNext([String: Int])
}

protocol EmailProvider: Sendable {
    func connect() async throws
    /// The mailbox's own addresses as the last `connect()` read them from the provider's profile. Empty
    /// for a provider that has no profile, and when the profile named none.
    func ownAddresses() async -> [String]
    func disconnect() async throws
    /// Terminal teardown for account removal: after this returns (and from its
    /// first actor turn) the provider opens no new server session for any
    /// caller. A provider holding no credentials of its own (OAuth providers,
    /// refused by the removal fence on their token accessors) needs nothing
    /// beyond `disconnect()`.
    func disconnectForAccountRemoval() async

    /// Fetch-ordering dimension for stale-detection windowing. Defaults to `.date`
    /// (HTTP providers); IMAP overrides to `.uid`. See `StaleWindowMode`.
    var staleWindowMode: StaleWindowMode { get }

    /// Whether the window listing `messages` may leave messages between itself and
    /// what the folder was last known to hold, which no window reaches: the engine
    /// then starts the folder's older-mail check at once. `folder` is the row
    /// before this listing stored anything, `newestHeldId` the highest number
    /// among the ids it held then, read only when asked. Pure: no request, no log.
    /// Default no: a provider whose older-mail check does not depend on it.
    func listingMayLeaveGap(
        _ messages: [MessageHeaderInfo], before folder: Folder, newestHeldId: () throws -> Int?
    ) rethrows -> Bool

    /// Whether `saveDraft` may go on after the action queue stopped waiting for it (`DraftUploadBesideQueue`). Gmail
    /// and Outlook: web requests of their own. Not IMAP, whose upload holds the one connection of the account's actions.
    var draftUploadOutlivesQueueWait: Bool { get }

    /// The backfill progress denominator's source. Progress is display, not a
    /// sync counter: it never reads the stored folder counters (which only a
    /// folder's listing writes). See `ProgressTotal`. `crawling` false: the
    /// header crawl is done and an account total is not needed (a provider
    /// that must make a request for it answers `.none`).
    func progressTotal(crawling: Bool) async -> ProgressTotal

    /// The full sync's folder discovery: the complete folder list. A provider
    /// whose progress total comes from that list takes it here, inside its own
    /// operation, so a change read's discovery never sets it (#755).
    func fetchFullSyncFolders() async throws -> [FolderInfo]

    /// Which of these ids (numeric, in a provider whose ids are `.uid`-windowed)
    /// the folder still holds, with the generation of the id space the answer
    /// was given under (`0` = not reported: nothing may be decided). The
    /// count-mismatch deletion walk's presence proof (ADR-IOS-051 phase 2). A
    /// provider without numeric ids does not answer (nil).
    func presentIds(folder: String, uids: [UInt32]) async throws -> UIDExistenceResult?

    /// Whether this provider can act on a local placeholder id (`sent-…`,
    /// `draft-…`, see `isSyntheticPlaceholderId`). A server has no record of
    /// one, so every provider that talks to a server says `false` and
    /// `AccountManager.admittedOrdinaryActionTargets` refuses the row until its
    /// real id arrives. Only a provider whose mailbox IS the local database
    /// (`DemoProvider`) says `true`: there the placeholder is the message, and
    /// no sync will ever replace it.
    static var placeholderIdsAreAddressable: Bool { get }

    /// Whether the folder change bookmark `cursor` (`Folder.changeCursor`)
    /// claims the folder already holds every live message with `messageId`, so
    /// a row inserted outside a change read under that id contradicts it
    /// (#755): the notification merge then ends the folder's tracking.
    static func changeBookmark(_ cursor: String, claimsHeld messageId: String) -> Bool

    /// T1.2b: the UIDVALIDITY the MOST RECENT SELECT of `folderPath` reported, or
    /// `nil` when that SELECT reported none, when this provider has never SELECTed
    /// the folder, or when the folder concept doesn't apply (every non-IMAP
    /// provider).
    ///
    /// Two things it is NOT, both load-bearing for the caller that persists it:
    /// it never returns `0` (that is "the server did not report a value", never an
    /// epoch), and it never falls back to an epoch an EARLIER SELECT reported once
    /// the current one has stopped reporting one — "unknown now" must read as
    /// unknown, not as "known before" (project rule 4, no fallbacks).
    ///
    /// Deliberately synchronous/non-`async` (`nonisolated` on the IMAP
    /// override) so a sync pass can read "the epoch my fetch was served under"
    /// from inside a GRDB write closure, which cannot `await`.
    ///
    /// REFERENCE (`v2final`, tag `e28dd4edb`): the same member and the same
    /// `nil` default — `v2final:TabMail/Providers/EmailProvider.swift:210` /
    /// `:352`, backed by `IMAPProvider.lastObservedUidValidityBox` (symbol-cited
    /// on purpose: line citations into `IMAPProvider.swift` are abolished in
    /// SWIFT SOURCES, because any edit to that file silently falsifies a number
    /// cited here — ~180 stale ones do still survive in `PLAN_*.md` and
    /// `analysis/v3-recon/*.md`, which this convention does not reach). The
    /// no-stale-fallback rule above is an ADDITION to the reference, required
    /// because v3's consumer writes the value instead of comparing it — see
    /// `IMAPProvider.selectMailboxTracked`.
    func lastObservedUidValidity(folderPath: String) -> UInt32?

    /// Mark the provider's connections as potentially stale. Called on session start
    /// (foreground return, BGAppRefresh, push wakeup). IMAP providers drain and reseed
    /// their connection pool on the next checkout. HTTP providers are a no-op (ephemeral sessions).
    func markDirty() async

    func fetchFolders() async throws -> [FolderInfo]
    func fetchMessages(folder: String, limit: Int, offset: Int) async throws -> [MessageHeaderInfo]

    /// `fetchMessages`, plus the UIDVALIDITY the SELECT that served it reported —
    /// BOUND together, so a consumer that WRITES the epoch can never pick up one
    /// some other SELECT of the same path recorded in between.
    ///
    /// `SyncEngine.runSyncMessages` is the caller, and its consumer direction is a
    /// bootstrap WRITE of `Folder.lastKnownUidValidity`. Reading the shared
    /// `lastObservedUidValidity(folderPath:)` mirror there was fail-DANGEROUS: the
    /// backfill walk and self-heal both record into that mirror
    /// (see `IMAPProvider.selectMailboxTracked`), so one of them landing between
    /// the fetch and the read makes the pass stamp the live server's epoch over a
    /// batch that belongs to the previous one. See
    /// `IMAPProvider.fetchMessagesWithObservedEpoch` for the full rationale.
    ///
    /// `coverage` is bound the same way and for the same reason: the only place
    /// that KNOWS what the server covered is the fetch site, and every consumer
    /// downstream sees a post-`compactMap` array it cannot tell a short window
    /// from. See `FetchCoverage`.
    func fetchMessagesWithObservedEpoch(
        folder: String, limit: Int, offset: Int
    ) async throws -> (messages: [MessageHeaderInfo], observedEpoch: UInt32?, coverage: FetchCoverage)

    /// T4.S6b: envelope-level sample of SPECIFIC UIDs, plus the UIDVALIDITY the
    /// SELECT that served it reported — BOUND together, same discipline as
    /// `fetchMessagesWithObservedEpoch`.
    ///
    /// The sole consumer is `SyncEngine.verifyAndBootstrapPrePopulatedFolderEpoch`,
    /// which asks one question: *do this folder's OWN stored UIDs still name this
    /// folder's OWN stored messages on the server right now?* It answers by
    /// comparing normalized RFC-822 Message-IDs at specific UIDs, so what it needs
    /// back is `messageId` (the UID, as a string) paired with `rfc822MessageId`.
    ///
    /// A `nil` `observedEpoch` means "the SELECT that served this sample reported no
    /// UIDVALIDITY" — never "an earlier SELECT's value", and never `0` (RFC 3501
    /// §2.3.1.1 types UIDVALIDITY as `nz-number`; SwiftMail's `UIDValidity(0)` is
    /// its own "not reported" default). The consumer treats that as DO NOTHING, so
    /// the binding matters: an unbound epoch could drive a purge of a folder whose
    /// own SELECT never reported one.
    ///
    /// A requested UID that does NOT come back is **no evidence**, never a
    /// disagreement — see the consumer's classification table.
    func sampleHeadersForEpochVerification(
        folder: String, uids: [UInt32]
    ) async throws -> (messages: [MessageHeaderInfo], observedEpoch: UInt32?)

    func fetchMessage(id: String, folder: String) async throws -> FullMessageInfo
    func search(query: String, folder: String, after: Date?, before: Date?, from: String?, to: String?) async throws -> [MessageHeaderInfo]

    /// Execute ordinary message intent at its admitted native address.
    func performMessageAction(_ action: ProviderMessageAction, at source: ProviderMessageSource) async throws -> ProviderActionOutcome

    func markRead(ids: [String], folder: String) async throws
    func markUnread(ids: [String], folder: String) async throws
    func markFlagged(ids: [String], flagged: Bool, folder: String) async throws
    func move(ids: [String], from: String, to: String) async throws

    /// Send the message. Returns the identity the server gave the copy it keeps
    /// in Sent when its answer to the send names one, `nil` when it does not.
    /// Once the send is stamped, the Outbox reads that copy's header
    /// (`fetchMessageHeaders`) and writes the optimistic Sent row as the sync
    /// lists the copy (`AccountManager.readSentCopy`).
    @discardableResult
    func send(draft: DraftMessage) async throws -> SentCopyIdentity?

    /// The user edited the account's address in Settings: from here on it is the sender of what this
    /// provider builds. Work that already started keeps the address it started with.
    func setSenderAddress(_ address: String)

    /// Append a copy of the sent message to the server's Sent folder.
    /// For IMAP: explicit APPEND. For Gmail/Exchange: no-op (API auto-saves).
    /// - Parameters:
    ///   - draft: The sent message content.
    ///   - sentFolderPath: Server-side Sent folder path, or `nil` when the
    ///     account has no local Sent row. IMAP then asks the server for its Sent
    ///     folder and creates one named "Sent" only when the server has none
    ///     (tabmail-ios #533); the API providers save the copy anyway.
    ///   - messageId: The RFC822 Message-ID used during SMTP send (for dedup).
    /// - Returns: `true` if the message was appended (or confirmed already present).
    func appendToSentFolder(draft: DraftMessage, sentFolderPath: String?, messageId: String) async throws -> Bool

    /// Looks for the message a send gave exactly this Message-ID: a send whose answer was lost went out if its
    /// server filed a copy. `queuedAt` is when it entered the Outbox.
    func lookInSent(messageId: String, sentFolderPath: String, queuedAt: Date) async throws -> SentCopyLook

    /// Save a draft using only typed provider-native prior authority.
    func saveDraft(
        _ draft: DraftMessage,
        existingIdentity: DraftDeleteIdentity?,
        draftsFolderPath: String
    ) async throws -> DraftSaveOutcome

    /// PORT — narrowed from v2final `resolveDraftResource`. A Gmail Drafts
    /// header carries the contained MESSAGE id, while mutations require the
    /// wrapping RESOURCE id. Exactly one byte-exact wrapper returns its typed
    /// address; zero or multiple wrappers fail closed as `nil`.
    func resolveDraftResource(
        containedMessageId: String,
        draftsFolderPath: String
    ) async throws -> DraftCreatedAddress?

    /// Delete exactly one typed provider-native draft identity.
    func deleteDraft(identity: DraftDeleteIdentity) async throws

    /// #217: the server's current copy of the draft at `identity`, or nil when that
    /// address no longer names a draft (deleted, or replaced under a new IMAP UID).
    /// Read-only. The copy is the DRAFT, not a render of it, because the caller
    /// replaces a local draft with it:
    /// - `textBody` / `htmlBody` are the draft's own body parts only; an attached
    ///   message stays an attachment and its text never joins the body;
    /// - COMPLETE: every inline image (referenced by the body or not) and every
    ///   file; a part that could not be read THROWS rather than being left out.
    /// THROWS too when the answer could not be determined (offline, an unknown IMAP
    /// epoch); a throw is never "gone".
    func fetchDraftCopy(identity: DraftDeleteIdentity) async throws -> FullMessageInfo?

    /// Asked once a draft's entry has left the Drafts list: whether the server still has the draft itself. A list
    /// read before an upload finished lacks a draft that is there. THROWS when that could not be determined
    /// (offline, a renumbered or missing IMAP folder); a throw is never "gone".
    func draftOnServer(identity: DraftDeleteIdentity) async throws -> DraftOnServer

    /// The files inside the attached email at `section` of message `messageId`,
    /// for an attachment whose `AttachmentInfo.filesListedOnOpen` is set; each
    /// carries `parentEmlSection == section`. Called when the user opens that
    /// attached email. THROWS when the list could not be read in full; an empty
    /// result means the attached email has no files.
    func fetchAttachedEmailAttachments(messageId: String, section: String) async throws -> [AttachmentInfo]

    /// The attached email at `section` of message `messageId`, for one whose text isn't in the stored email; called
    /// when the user opens it. `nil` = its bytes download like any attachment's. THROWS when it could not be read.
    func fetchAttachedEmail(messageId: String, section: String) async throws -> AttachedEmail?

    /// Reads what changed since `cursor` (ADR-IOS-111). Never touches the local
    /// database. `nil` = this provider has no change reader yet (the default in
    /// `EmailProviderChanges.swift`); the engine then keeps its remaining change path.
    func fetchChanges(since cursor: ChangeCursor, request: ChangeRequest) async throws -> ChangeSet?

    /// Most noted messages one pass may read again (scope `.rereads`, #917) per second
    /// of read budget it has left, for a server that limits a mailbox's requests over a
    /// longer window. Nil (the default): the pass's time is the only bound.
    static var changeRereadsPerSecond: Double? { get }

    func fetchMessageHeaders(ids: [String]) async throws -> [MessageHeaderInfo]

    /// Batch fetch text bodies (HTML + text/plain) for FTS indexing.
    /// Returns results keyed by message ID with htmlBody/textBody.
    /// Each provider uses its own optimal concurrency and batching strategy internally.
    /// IMAP: parallel pool connections with per-batch chunking.
    /// Gmail/Exchange: concurrent HTTP streams.
    /// - Parameters:
    ///   - ids: Message IDs to fetch bodies for. IMAP: numeric UID strings. Gmail/Exchange: provider message IDs.
    ///   - folder: Folder path (required for IMAP SELECT, ignored by Gmail/Exchange).
    func fetchTextBodies(ids: [String], folder: String) async throws -> [TextBodyFetchResult]

    /// Batch fetch full messages for body processing (MessageBody + FTS + rendering).
    /// IMAP: single connection, one SELECT, bulk BODYSTRUCTURE, per-message body parts.
    /// Gmail/Exchange: concurrent HTTP fetches (default sequential fallback).
    /// Returns successfully fetched messages keyed by message ID.
    /// Throws on connection-level errors. Individual message failures are omitted from result.
    func fetchMessagesBatch(ids: [String], folder: String) async throws -> [String: FullMessageInfo]

    /// Catch up server-side changes to older mail (ADR-IOS-107; types and the
    /// do-nothing default in `EmailProviderCatchUp.swift`). Called once per slice of
    /// the backfill worker's catch-up (#766; before it, once per full-sync pass) with
    /// all of the account's syncable folders, whose `catchUpState` is this
    /// provider's own opaque state. The provider decides per folder between nothing,
    /// a cheap check and a listing, charges `context.hasBudget(cost:)` before every
    /// request (a batch of concurrent requests its whole width), and returns what it
    /// proved. Never throws: a failure ends that folder's work for the slice.
    func catchUp(
        folders: [Folder], localRows: any CatchUpLocalRowReader, context: CatchUpContext
    ) async -> [CatchUpFolderResult]

    // MARK: User labels (#500; the type and its notes in `EmailProviderUserLabels.swift`)
    //
    // STATIC on purpose: reached through `AccountProvider.emailProviderType`, so a
    // provider whose labels need no server (IMAP keywords, Outlook categories)
    // answers with NO connected instance: signed out, still starting, or between
    // a sign-out and a sign-in.

    /// The label a "create label" gesture applies for the typed `name`.
    /// `connected` is the account's registered provider, nil when none is; a
    /// provider that creates labels on its server throws when it is nil.
    static func userLabel(named name: String, connected: (any EmailProvider)?) async throws -> ProviderUserLabel

    /// The account's user labels as the folder list carries them, or nil when the
    /// provider keeps no label catalog there. nil leaves the stored labels as they
    /// are; an empty list means the provider has NO labels, and the sync removes
    /// every stored one.
    static func userLabelCatalog(from folders: [FolderInfo]) -> [ProviderUserLabel]?

    /// Which of a pushed message's raw provider labels (as the notification
    /// extension staged them) are the user's own labels: bare provider label ids
    /// in, bare provider label ids out. Runs inside the merge's write transaction.
    static func storedUserLabelIds(fromPushed rawLabels: [String], accountId: String, db: Database) throws -> [String]
}

/// #217: draft copies (`fetchDraftCopy`).
enum DraftReadConfig {
    /// The name a draft-copy file gets when its part names none, so it is carried
    /// rather than dropped.
    static let unnamedAttachmentFilename = "attachment"

    /// What the user reads when a draft holds an attachment TabMail cannot carry.
    static let unsupportedAttachmentMessage =
        "This draft has an attachment TabMail can't open. Edit it in another mail app."
}

/// A draft copy holds an attachment TabMail cannot carry: an Outlook item or
/// reference attachment (an attached email, contact, event or cloud link), or a file
/// whose name `AttachmentFilename.isSafeFileComponent` refuses. A permanent refusal,
/// never retryable; the draft is edited in another app (owner 2026-10-21, #241).
struct DraftCopyUnsupportedAttachment: Error {}

extension EmailProvider {
    func ownAddresses() async -> [String] { [] }

    /// Default for providers whose server names the sender itself.
    func setSenderAddress(_ address: String) {}

    /// Default for providers that hold no credentials of their own: the
    /// removal fence already refuses their token accessors.
    func disconnectForAccountRemoval() async {
        try? await disconnect()
    }

    /// Default `false`: a provider that talks to a server cannot address a
    /// local placeholder id. `DemoProvider` overrides it.
    static var placeholderIdsAreAddressable: Bool { false }

    /// Default `false`: a provider whose bookmark makes no such claim.
    static func changeBookmark(_ cursor: String, claimsHeld messageId: String) -> Bool { false }

    /// Default for test doubles and the demo provider, whose drafts are never
    /// read back (only Gmail and Outlook drafts reload on open, and only drafts in a
    /// Drafts folder are adopted); every other production provider overrides it.
    func fetchDraftCopy(identity: DraftDeleteIdentity) async throws -> FullMessageInfo? {
        throw ProviderError.actionIdentityResolutionFailed(
            "fetchDraftCopy: provider has no draft read adapter")
    }

    /// Default for test doubles and the demo provider: not known, so the draft stays.
    func draftOnServer(identity: DraftDeleteIdentity) async throws -> DraftOnServer {
        throw ProviderError.actionIdentityResolutionFailed(
            "draftOnServer: provider has no draft read adapter")
    }

    func resolveDraftResource(
        containedMessageId: String,
        draftsFolderPath: String
    ) async throws -> DraftCreatedAddress? {
        throw ProviderError.actionIdentityResolutionFailed(
            "resolveDraftResource: provider has no contained-message adapter")
    }

    /// Default for providers that list an attached email's files with the
    /// message (they never set `AttachmentInfo.filesListedOnOpen`, so this is
    /// never called for them) and for test doubles. Outlook overrides it.
    func fetchAttachedEmailAttachments(messageId: String, section: String) async throws -> [AttachmentInfo] {
        throw ProviderError.actionIdentityResolutionFailed(
            "fetchAttachedEmailAttachments: provider lists attached emails' files with the message")
    }

    /// Default for providers whose attached emails download as bytes. Outlook overrides it.
    func fetchAttachedEmail(messageId: String, section: String) async throws -> AttachedEmail? { nil }

    /// Default `nil` — UIDVALIDITY is an IMAP concept, so every other provider
    /// (and every generic test double) reports "unknown". `nil` is the FAIL-SAFE
    /// answer here: the only consumer is a bootstrap-only persist that writes
    /// nothing when the observation is unknown, so a provider that loses this
    /// override can never erase or invent an epoch (it just stops contributing
    /// one). REFERENCE (`v2final`): identical default at `EmailProvider.swift:352`.
    func lastObservedUidValidity(folderPath: String) -> UInt32? { nil }

    /// Default: the plain fetch, paired with an EXPLICIT `nil` — never a read of
    /// the `lastObservedUidValidity` mirror.
    ///
    /// 🚨 **The direction of this default is the whole point.** Delegating to the
    /// mirror was the first shape written here, and it reproduces exactly the
    /// unbound read this method exists to remove: any conformer that does not
    /// override would silently get the defective path, and silently is the worst
    /// way for a safety seam to fail (the same shape as the nil-defaulted test
    /// seam whose dropped injection put the unit suite on the live internet). A
    /// literal `nil` is BOUND BY CONSTRUCTION — it cannot drift, cannot be
    /// replaced between the fetch and the return, and cannot stamp anything: the
    /// sole consumer, `SyncEngine.runSyncMessages`, persists through
    /// `bootstrapCrawledFolderUidValidity`/`bootstrapFolderUidValidity`, which
    /// write nothing for a nil observation. Losing this override therefore stops
    /// a provider contributing an epoch; it can never make one up.
    ///
    /// UPDATE (T4.S6): `runSyncMessages` now has a SECOND consumer of this value —
    /// the in-transaction epoch comparison that abandons the merge pass and fires
    /// the purge-and-resync reaction. Its direction agrees: the guard requires BOTH
    /// sides known, so a nil observation fails OPEN (ordinary pass, no reaction).
    /// Losing the override therefore still only stops a provider contributing —
    /// it cannot manufacture a turnover, and it cannot manufacture agreement either,
    /// because agreement needs a non-nil value on both sides.
    ///
    /// ⚠ **RETRACTION (round 12, NB1) — the census this comment used to give was
    /// already false when it was written, and the SAME COMMIT falsified it.** It
    /// listed eleven conformers, asserted "exactly two overrides" of
    /// `lastObservedUidValidity`, and concluded that *every* conformer inheriting
    /// this default also answers `nil` from the mirror. `9e0c4797e` added
    /// `MirrorOnlyProvider` (in `SelectSourcedFolderEpochTests.swift`) — a
    /// twelfth conformer, a THIRD override, and the explicit counterexample to
    /// the "every inheritor has a nil mirror" clause, since it inherits this
    /// default while answering a populated mirror. That clause was the
    /// justification for calling the delegating form "invisible"; it is now
    /// simply wrong, and the searches are given below in place of the absolute.
    ///
    /// THE SEARCHES, run 2026-07-31 (re-run them; do not restate their output as
    /// a law):
    /// - `rg -n "(final class|class|struct|actor|extension) +\w+ *:.*EmailProvider"`
    ///   over `TabMail/`, `TabMailTests/`, `TabMailNotificationService/` returned
    ///   TWELVE — production: `IMAPProvider`, `GmailProvider`, `ExchangeProvider`,
    ///   `DemoProvider`; test doubles: `MockEmailProvider`, `PerIDFetchMock`,
    ///   `WorkQueueMockProvider`, `MirrorOnlyProvider`, and the
    ///   `NonProbeProvider` / `ProbingProvider` pairs in `HandleMissedItemsTests`
    ///   and `ConfirmGoneAtThresholdTests`. The search matches the DECLARATION
    ///   line only, so a conformance added in a separate `extension` would not
    ///   appear — it bounds from below, not exactly.
    /// - `rg -n "func lastObservedUidValidity"` over the same roots returned
    ///   THREE overrides: `IMAPProvider`'s, `MockEmailProvider`'s and
    ///   `MirrorOnlyProvider`'s (plus the protocol requirement and the default in
    ///   this file).
    ///
    /// What is true, and all that is needed: this default is BOUND BY
    /// CONSTRUCTION regardless of the census. A conformer that populates a
    /// mirror and does not override gets `nil` here rather than an unbound value
    /// — `MirrorOnlyProvider` is that case made real, and
    /// `SelectSourcedFolderEpochTests.aConformerThatDoesNotOverrideReportsNoEpoch`
    /// asserts it. A future conformer wanting to contribute an epoch must
    /// override this method with a genuinely bound one.
    ///
    /// `IMAPProvider` overrides with the BOUND form — the epoch taken from the
    /// very `Mailbox.Selection` that served the fetch. `MockEmailProvider`
    /// overrides too, because it is the double that MODELS an IMAP-like bound
    /// provider for the epoch suites; `DemoProvider` deliberately does not, and
    /// `SelectSourcedFolderEpochTests.aConformerThatDoesNotOverrideReportsNoEpoch`
    /// pins what that inheritance actually produces so this default can never be
    /// re-pointed at the mirror unnoticed.
    ///
    /// **Coverage is `.unproven` here, and that is fail-CLOSED.** A conformer that
    /// does not override cannot say what the server covered, so the merge treats
    /// its fetch as a WINDOW and never takes the complete-knowledge branch. The
    /// tempting default — `spansEntireFolder: messages.count < limit` — is exactly
    /// the survivor-count claim `FetchCoverage` exists to abolish; do not restore
    /// it here. Every conformer whose sweep must keep working overrides
    /// (`IMAPProvider`, `GmailProvider`, `ExchangeProvider`, `MockEmailProvider`).
    func fetchMessagesWithObservedEpoch(
        folder: String, limit: Int, offset: Int
    ) async throws -> (messages: [MessageHeaderInfo], observedEpoch: UInt32?, coverage: FetchCoverage) {
        let messages = try await fetchMessages(folder: folder, limit: limit, offset: offset)
        return (messages, nil, .unproven)
    }

    /// Default: no sample, no epoch. **This default is fail-CLOSED here, and only
    /// here** — state the direction rather than the census, because the census moves
    /// (see the retraction above).
    ///
    /// The sole consumer's rule is: a nil `observedEpoch` ⇒ DO NOTHING — no stamp,
    /// no quarantine, no reaction. So a conformer that does not override stops
    /// CONTRIBUTING verification; it can never MANUFACTURE one, in either direction.
    /// It cannot stamp a folder by assertion (the stamp needs a non-nil epoch AND at
    /// least one RFC-822 agreement, and `([], nil)` has neither) and it cannot purge
    /// one (the react leg needs a non-nil epoch too — that asymmetry is the anti-brick
    /// rule, see the consumer).
    ///
    /// For a non-IMAP provider that is also the CORRECT answer, not merely a safe
    /// one: `Folder.lastKnownUidValidity` is nil forever on Gmail/Graph (neither ever
    /// populates `FolderInfo.uidValidity`), `fetchMessagesWithObservedEpoch` is nil
    /// for them by the same default above, and
    /// `AccountManager.newGestureRefusedForUnknownEpoch` excludes them BY PROVIDER
    /// rather than by the column — so there is nothing for a verified bootstrap to
    /// verify and nothing it would unblock.
    ///
    /// `IMAPProvider` overrides in `IMAPProviderEpochSample.swift` (a separate file
    /// on purpose). `MockEmailProvider` overrides too, because it is the double that
    /// MODELS an IMAP-like bound provider for the epoch suites — without that
    /// override every mock-driven test of the verified door would take this
    /// do-nothing leg and pass vacuously.
    func sampleHeadersForEpochVerification(
        folder: String, uids: [UInt32]
    ) async throws -> (messages: [MessageHeaderInfo], observedEpoch: UInt32?) {
        ([], nil)
    }

    /// Default no-op for HTTP-based providers (Gmail, Exchange) — ephemeral sessions have no stale connections.
    func markDirty() async {}

    /// HTTP providers (Gmail, Exchange) return most-recent-by-date → date window.
    /// IMAP overrides to `.uid`.
    var staleWindowMode: StaleWindowMode { .date }

    func listingMayLeaveGap(
        _ messages: [MessageHeaderInfo], before folder: Folder, newestHeldId: () throws -> Int?
    ) rethrows -> Bool { false }

    var draftUploadOutlivesQueueWait: Bool { false }

    /// No server total by default: progress counts stored rows.
    func progressTotal(crawling: Bool) async -> ProgressTotal { .none }

    /// No look by default: the message counts as missing.
    func lookInSent(messageId: String, sentFolderPath: String, queuedAt: Date) async throws -> SentCopyLook { .missing }

    /// The folder list, with no progress total of its own by default.
    func fetchFullSyncFolders() async throws -> [FolderInfo] { try await fetchFolders() }

    /// No numeric ids: no presence answer.
    func presentIds(folder: String, uids: [UInt32]) async throws -> UIDExistenceResult? { nil }

    /// Default sequential implementation. IMAP overrides with batched single-connection fetch.
    ///
    /// Semantics contract: **an ID missing from the returned dictionary means the
    /// server has confirmed that message is permanently gone — HTTP 404/410
    /// for the message itself (not for one of its texts, #2323) ONLY.** It does NOT mean "we had some trouble fetching it." Any other
    /// failure — transient auth refresh (401), rate limit (429), server error
    /// (5xx), network timeout, parse failure — re-throws so the caller fails
    /// the entire batch and retries later.
    ///
    /// Note the deliberate narrowness: we do NOT swallow `ProviderError.messageNotFound`
    /// here. In this codebase Gmail/Exchange providers throw `.messageNotFound`
    /// for PARSE failures (malformed JSON, unreadable base64), NOT for 404s —
    /// which take the `.networkError(HTTPError(404))` path through `request()`.
    /// Treating parse failures as "confirmed gone" would delete local headers
    /// after 5 unparseable responses, which is a data-loss bug. Parse failures
    /// re-throw and retry, letting a transient server glitch resolve itself.
    ///
    /// `isConfirmedGoneError` (which DOES match `.messageNotFound`) remains
    /// correct for the PendingOperation drain path because action methods
    /// (move, markRead, setTag) never exercise the parse-failure code paths.
    func fetchMessagesBatch(ids: [String], folder: String) async throws -> [String: FullMessageInfo] {
        // Defensive guard: synthetic placeholder ids ("sent-<UUID>" / "draft-<UUID>")
        // must never be forwarded to a remote provider. If we see any, throw — do
        // NOT silently drop them, because that would feed the caller's "missing
        // from result" path and after threshold the local row + cached body get
        // CASCADE-deleted. Throwing keeps the items queued (and they fall out
        // naturally after maxQueueRetries). Hitting this guard means an upstream
        // queue regressed — see `isSyntheticPlaceholderId` doc.
        let synthetic = ids.filter(isSyntheticPlaceholderId)
        if !synthetic.isEmpty {
            if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Provider] ERROR: synthetic placeholder ids leaked into fetchMessagesBatch — upstream queue regression. folder=\(folder) ids=\(synthetic.prefix(5))") }
            throw ProviderError.syntheticPlaceholderId(synthetic)
        }
        var results: [String: FullMessageInfo] = [:]
        for id in ids {
            do {
                let msg = try await fetchMessage(id: id, folder: folder)
                results[id] = msg
            } catch {
                if isHttpGoneStatus(error) {
                    if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Provider] fetchMessagesBatch: \(id) confirmed gone (HTTP 404/410) — omitting from result") }
                    continue
                }
                if DebugModeManager.isLoggingEnabled() { BackgroundSyncLogger.logDebug("[Provider] fetchMessagesBatch: transient/parse error for \(id): \(error) — failing batch") }
                throw error
            }
        }
        return results
    }
}

/// Structural HTTP 404/410 check. Intentionally stricter than
/// `AccountManager.isConfirmedGoneError` — does NOT match
/// `ProviderError.messageNotFound` because Gmail/Exchange overload it for
/// parse failures (see `fetchMessagesBatch` doc above).
func isHttpGoneStatus(_ error: Error) -> Bool {
    guard let status = httpStatus(of: error) else { return false }
    return status == 404 || status == 410
}

/// The HTTP status a provider request failed with: the status inside
/// `ProviderError.networkError`, from `HTTPError.networkError(statusCode:)`, or
/// otherwise the underlying error's bridged `NSError` code. That code is the
/// status only for an `NSError` the provider built with the status as its code
/// (the draft-delete and trash paths). For any other underlying error it is not
/// a status: `HTTPError.networkErrorWithBody` bridges to its case index (2),
/// `HTTPError.invalidURL` to 0, a `URLError` to its negative code. Compare the
/// result only against the 4xx/5xx statuses you mean. Nil when the error is not
/// a provider network error.
///
/// Prefer this to reading `(error as NSError).code` on the thrown error, which
/// is never an HTTP status: a Swift error enum bridges to an `NSError` whose
/// code is its case index, so a check such as `code == 409` never matches.
func httpStatus(of error: Error) -> Int? {
    guard case ProviderError.networkError(let underlying) = error else { return nil }
    if case HTTPError.networkError(let statusCode) = underlying { return statusCode }
    return (underlying as NSError).code
}

/// Lightweight body-only fetch result for FTS indexing.
/// Skips header parsing, attachment metadata, and inline image resolution.
struct TextBodyFetchResult: Sendable {
    let id: String
    let htmlBody: String?
    let textBody: String?
    let error: Error?
}

/// Combined header + body fetch result for unified backfill.
/// Gmail/Exchange fetch headers and body in a single API call (format=full / $select=...,body).
struct BackfillResult: Sendable {
    let id: String
    let header: MessageHeaderInfo?
    let htmlBody: String?
    let textBody: String?
    let error: Error?
}

/// Marker for a provider refusal that is an ABSENCE OF EVIDENCE ABOUT THE SERVER
/// rather than any verdict on the operation: the provider's own safety gate asked
/// the server for a proof (a `COPYUID` mapping, a `UIDVALIDITY`) and the server did
/// not supply one. Nothing was determined, so nothing may be retired — but equally,
/// nothing about the ACCOUNT was determined either.
///
/// That second half is the whole reason this marker exists. These refusals used to
/// land in `AccountManager.executeSingleOp`'s generic connection/transient arm,
/// which inserts the account into `DrainContext.failedAccounts`. That set exists to
/// stop hammering an account whose PROVIDER IS DOWN — a connectivity fact — and it
/// is account-wide, so one op the server would never prove stopped every later
/// gesture on that account from executing, in that drain and identically in every
/// drain after it. On a standards-valid non-UIDPLUS server (RFC 4315 §3 makes
/// `COPYUID` a MAY) that is permanent: the user's queue silently stops moving and no
/// UI lists or clears `PendingOperation` rows. Preserving one intention by denying
/// every intention behind it is not never-drop.
///
/// ⚠ DELIBERATELY EMPTY, and it must stay that way. It carries no cases, no payload
/// and no requirements, so it can classify a refusal as retryable-and-not-a-provider-
/// outage and nothing else. It is NOT a licence to retire an op: every conformer
/// stays durably queued, retrying forever if the server never conforms.
protocol ProviderEvidenceUnavailable: Error {}

/// Ordinary message intent; drafts retain their separate typed identity contract.
enum ProviderMessageAction: Sendable {
    case move(destination: String)
    case read(Bool)
    case flagged(Bool)
    /// The user's reply to this message was sent. `all` is true for a reply-all.
    /// `at` is when the send completed (`OutboxMessage.sentAt`), carried on the
    /// durable op so every retry records the same time. Providers that keep one
    /// "answered" flag (IMAP `\Answered`, Gmail none) ignore both.
    case replied(all: Bool, at: Date)
    /// The user's forward of this message was sent; `at` as for `replied`.
    case forwarded(at: Date)
    case userLabel(id: String, add: Bool)
}

/// Ephemeral native operands. Folder spelling and the admission epoch are never reconstructed.
struct ProviderMessageSource: Sendable {
    let memberIds: [String]
    let folderPath: String
    let admittedUidValidity: Int?
}

/// Settled provider work from one attempt, including explicit no-ops, not a mutation claim.
/// Members omitted from this result remain unresolved. Label commands settle only their
/// first native member on remote providers; Demo explicitly no-ops the whole command.
struct ProviderActionOutcome: Sendable {
    let dispositionedMemberIds: [String]
    let provenDestinations: [ProvenDestinationAddress]
    let addressChangesOnMove: Bool
    let requiresSourceReconciliation: Bool
    let confirmedGoneMemberIds: [String]
    /// `MoveOutcome.copiedNothing`: the move retired without moving anything.
    let copiedNothing: Bool
    /// `MoveOutcome.refusedByServer`: the user is told that the move was refused.
    let refusedByServer: Bool

    init(dispositionedMemberIds: [String],
         provenDestinations: [ProvenDestinationAddress] = [],
         addressChangesOnMove: Bool = false,
         requiresSourceReconciliation: Bool = false,
         confirmedGoneMemberIds: [String] = [],
         copiedNothing: Bool = false,
         refusedByServer: Bool = false) {
        self.dispositionedMemberIds = dispositionedMemberIds
        self.provenDestinations = provenDestinations
        self.addressChangesOnMove = addressChangesOnMove
        self.requiresSourceReconciliation = requiresSourceReconciliation
        self.confirmedGoneMemberIds = confirmedGoneMemberIds
        self.copiedNothing = copiedNothing
        self.refusedByServer = refusedByServer
    }

    init(move: MoveOutcome) {
        self.init(dispositionedMemberIds: move.provenIds,
                  provenDestinations: move.provenDestinations,
                  addressChangesOnMove: true,
                  requiresSourceReconciliation: move.requiresSourceReconciliation,
                  confirmedGoneMemberIds: move.confirmedGoneIds,
                  copiedNothing: move.copiedNothing,
                  refusedByServer: move.refusedByServer)
    }

    init(disposition: ProviderMembersDispositioned) {
        self.init(dispositionedMemberIds: disposition.dispositionedMemberIds,
                  confirmedGoneMemberIds: disposition.absentMemberIds)
    }
}

/// A provider's per-member action loop is reporting exactly which member it
/// settled, and saying NOTHING about the rest.
///
/// 🚨 THIS IS A COMPLETION REPORT WEARING THE ONLY CHANNEL AVAILABLE TO IT. The
/// `EmailProvider` action requirements return `Void`, so an attempt that settled
/// one member of a multi-member request — because that member was mutated, or
/// because the server said it is gone — had no way to say WHICH member it
/// settled. That attribution is the entire reason the drain used to split a batch
/// into replacement rows.
/// Each adapter normalizes this compatibility carrier into `ProviderActionOutcome`
/// at `performMessageAction`; it never escapes to the scheduler as a failure.
///
/// ⚠ "DISPOSITIONED" MEANS THERE IS NOTHING LEFT TO DO TO THAT MEMBER — it was
/// mutated successfully, or the server AUTHORITATIVELY answered the request
/// addressed at THAT member with a structural not-found
/// (`ProviderMemberAbsence.isAuthoritative`). A batch-level error, a rendered
/// failure string that happens to contain `NONEXISTENT`, a timeout, or any error
/// whose subject is the connection rather than the member is NOT this, must not be
/// absorbed into it, and stays an ordinary throw so the whole operation retries.
/// "We could not determine the answer" is never a disposition (`MIS-IOS-004`).
struct ProviderMembersDispositioned: Error {
    /// The member this attempt settled — the FIRST member of the request, and
    /// the only one it addressed. A PROPER PREFIX of a multi-member request; the
    /// whole request when it named a single member. Every member after it is
    /// untouched and stays owed.
    ///
    /// 🚨 ONE MEMBER PER ATTEMPT, AND THAT IS THE WHOLE SAFETY ARGUMENT.
    /// `AccountManager.executeSingleOp` bounds the operation with
    /// `withTimeout(SyncConfig.pendingOperationTimeoutSeconds)`, and `withTimeout`
    /// resumes its caller with `TimeoutError` FIRST and cancels the operation task
    /// second — so anything a loop is still holding at the deadline is discarded
    /// with the abandoned task, the row is requeued with its membership unchanged,
    /// and every retry repeats the same prefix into the same deadline. A loop that
    /// commits to a SECOND request cannot bound what it has already settled by any
    /// elapsed-time margin, because nothing bounds the duration of the next
    /// request. Settling exactly one member and reporting is what makes an
    /// attempt's exposure equal to one request's, so every attempt either makes
    /// strict progress or fails having settled nothing.
    let dispositionedMemberIds: [String]
    /// The subset of `dispositionedMemberIds` the server said is gone. Empty when
    /// the settled member was mutated rather than reported absent.
    let absentMemberIds: [String]
}

/// The predicate for "the server structurally confirmed THIS addressed message is
/// gone", used by the provider loops that absorb a per-member absence.
///
/// 🚨 IT IS THE STRUCTURAL HALF OF `AccountManager.isMessageNotFoundError`, AND
/// THAT IS THE ONLY CLASSIFICATION IT MAY COPY. That function is the gate a
/// not-found has always had to pass before the drain could retire an operation at
/// all, and it accepts `ProviderError.messageNotFound` and HTTP **404** — never
/// `410`. Matching it exactly is what keeps this change non-destructive: a member
/// absorbed here is retired and its local header deleted, so admitting a status
/// the old path did not admit would retire operations that used to retry.
///
/// ⚠️ DO NOT REACH FOR `AccountManager.isConfirmedGoneError` INSTEAD, EVEN THOUGH
/// IT LOOKS LIKE THE RIGHT NAME. That one is wider — it also accepts `410` — and
/// it is not a retirement gate: it runs only INSIDE the single-message arm that
/// `isMessageNotFoundError` already admitted, where it decides whether the local
/// header may go too. Its extra `410` is therefore unreachable in the drain, and
/// borrowing it here would make it reachable for the first time, silently turning
/// every other meaning of `410` on a message endpoint into a retirement plus a
/// header deletion. Being NARROWER than the header gate is the safe direction and
/// is deliberate; if a message-endpoint `410` should ever be conclusive, that is a
/// separate, evidence-backed, endpoint-specific change with its own tests.
///
/// STRUCTURAL ONLY. It deliberately does NOT match `isMessageNotFoundError`'s
/// substring fallback either: IMAP failure text is noisy, RFC 5530's
/// `[NONEXISTENT]` names a missing MAILBOX rather than a missing message, and a
/// false positive here retires a member's intention and deletes user-visible data.
enum ProviderMemberAbsence {
    static func isAuthoritative(_ error: Error) -> Bool {
        if case ProviderError.messageNotFound = error { return true }
        if case ProviderError.networkError(let underlying) = error {
            if case HTTPError.networkError(let statusCode) = underlying, statusCode == 404 {
                return true
            }
            if (underlying as NSError).code == 404 { return true }
        }
        return false
    }
}

enum ProviderError: LocalizedError {
    case notConnected
    case messageNotFound
    case authenticationFailed
    case networkError(underlying: Error)
    case invalidURL(String)
    /// The provider inspected the id it was handed and REFUSED to build a
    /// destructive command from it — the id is not an identity it can verify
    /// (a bare numeric UID, which is a mutable ADDRESS; or a value that does not
    /// canonicalize to an RFC 822 Message-ID). Ported from `v2final`'s case of
    /// the same name.
    ///
    /// DETERMINISTIC and PRE-WIRE: it cannot change on retry. The drain
    /// terminalizes it instead — see `AccountManager.drainPendingQueue`.
    case actionIdentityResolutionFailed(String)
    /// PORT — exact typed reset signal from v2final `ProviderError`.
    /// `stored` is the per-operation admitted epoch; `live` is from the
    /// uninterrupted SELECT that immediately precedes the IMAP mutation.
    case uidValidityChanged(folderPath: String, stored: UInt32, live: UInt32)
    /// One or more ids handed to `fetchMessagesBatch` are TabMail-internal synthetic
    /// placeholder ids (`sent-<UUID>` / `draft-<UUID>`) that should never reach a
    /// remote provider. Means an upstream queue picked up a row it shouldn't have.
    /// We throw — never silently drop — because the caller's "missing from result"
    /// path increments a miss counter and after threshold deletes the local row,
    /// which would CASCADE delete the locally-cached body and lose user data.
    case syntheticPlaceholderId([String])
    /// A TabMail-internal synthetic folder path (e.g. Gmail's `__GMAIL_ALL_MAIL__`)
    /// leaked into a provider API request. Synthetic paths exist only in TabMail's
    /// folder model and must be translated (or omitted) before reaching the wire —
    /// the server rejects them anyway (Gmail: HTTP 400 "Invalid label"). Thrown at
    /// the request boundary so the bug surfaces at its source, not as an opaque
    /// network error.
    case syntheticFolderPath(String)
    /// The row's provider address is not corroborated — a move is in flight, so
    /// `(folderPath, messageId)` may name a DIFFERENT message on the wire. Thrown by
    /// `AccountManager.fetchAttachment`; see `BodyAddressGate`. TRANSIENT in the DATABASE — it
    /// clears the moment `MessageHeaderRekey.finishMove` re-keys the row — but **NOT transient in
    /// an already-open view**, which keeps the pre-move header in memory that `publishMoveFinish` never
    /// refreshes. So the recovering gesture is going back to the message list and opening the
    /// message again, NOT tapping the attachment again; see `errorDescription` below and
    /// `IOS-BODY-005`. (This comment said "simply tapping the attachment again" until an audit
    /// round showed that does not recover.)
    case addressPendingMove(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected to mail server."
        case .messageNotFound: return "Message not found."
        case .authenticationFailed: return "Authentication failed. Please check your credentials."
        case .networkError(let error): return "Network error: \(error.localizedDescription)"
        case .invalidURL(let url): return "Invalid URL: \(url)"
        case .actionIdentityResolutionFailed(let id): return "'\(id)' is not a verifiable message identity; refusing the operation."
        case .uidValidityChanged(let folderPath, let stored, let live):
            return "UIDVALIDITY changed for \(folderPath): stored=\(stored) live=\(live)"
        case .syntheticPlaceholderId(let ids): return "Synthetic placeholder id(s) leaked into provider fetch: \(ids.prefix(3))"
        case .syntheticFolderPath(let path): return "Synthetic folder path leaked into provider request: \(path)"
        // ⚠️ Deliberately names GOING BACK TO THE LIST, not "try again" and not "close it".
        // An already-open view holds the pre-move `MessageHeader` in memory and `publishMoveFinish`
        // does not push the re-keyed row into it, so repeated taps re-submit the same stale value
        // and stay refused even after the move has settled (the same stale-open-view condition as
        // `IOS-BODY-004`) — so "try again" is wrong. And "close it" is AMBIGUOUS: one of the three
        // catches that renders this string is `EmlAttachmentPreview`, a sheet showing a nested
        // `.eml`, where the nearest referent for "it" is that sheet — but the stale header is the
        // PARENT message, so dismissing only the sheet recovers nothing. Naming the message list
        // is unambiguous from every one of the three surfaces. (Both earlier wordings were caught
        // by audit rounds; an inaccurate recovery instruction is worse than none, because the user
        // repeats a gesture that cannot work.)
        case .addressPendingMove: return "This message is still being moved. Go back to the message list and open it again in a moment."
        }
    }
}

/// What a provider learned about the account's sign-in from a login the server
/// answered. Reported through a closure the account layer injects, so the
/// "sign in again" signal is raised and cleared without anything above
/// `EmailProvider` knowing which provider answered.
enum SignInOutcome: Sendable, Equatable {
    /// The server accepted the credentials.
    case accepted
    /// The server refused the credentials themselves (not a temporary refusal).
    case credentialsRefused
}

/// The closure shape a provider uses to report a `SignInOutcome`. It is awaited
/// before the provider returns or rethrows, so the signal is in place by the time
/// the caller sees the result.
typealias SignInOutcomeReporter = @Sendable (SignInOutcome) async -> Void

/// An error a provider classifies itself, so callers above the provider
/// boundary can ask what it means without knowing the provider's types.
protocol ProviderClassifiedError: Error {
    /// The server refused the account's credentials (not a temporary refusal).
    var isSignInRefusal: Bool { get }
}

/// A server refused a request for now and said so (for example an IMAP login
/// answered `NO [UNAVAILABLE]`). The next sync cycle retries; it says nothing
/// about the user's credentials.
///
/// It keeps the original error's description and localized description, so
/// every classifier that reads an error's text (the outbox's send classifier,
/// `SyncEngine.isConnectionError`, the queue drain's retry charge) treats it
/// exactly as it treated the original error. Only `SyncEngine.isTransientError`
/// knows this type.
struct ProviderTemporaryRefusal: Error, CustomStringConvertible, LocalizedError {
    let underlying: any Error

    var description: String { String(describing: underlying) }
    var errorDescription: String? { underlying.localizedDescription }
}

/// The server refused to open the folder for listing (IMAP: SELECT answered NO
/// or BAD): this pass's answer makes the folder not listable. Content-free.
struct ProviderFolderNotListable: Error, CustomStringConvertible {
    var description: String { "Listing: the server refused to open a folder" }
}

/// The client could not take the answer to a read of message headers or
/// structures (#1008). Asking again with less in the answer can succeed; asking
/// the same again cannot. The next read uses a new connection.
/// Also an email whose text Gmail doesn't give, though it has just answered the
/// email itself (#2323), or a part missing from a mail server's answer (`missing`): that is no connection's fault, and
/// not named as one. Such a part may come when it is asked for again, on the same connection.
/// Also an email whose parts a mail server listed in words the client can't read (#2397).
struct ProviderStructureUnreadable: Error, CustomStringConvertible {
    let underlying: any Error
    /// What was missing from a mail server's answer, when that is the cause. A later read may get it, so the body queues
    /// give the email no lasting mark, which would also keep a tap from asking the server.
    enum Missing { case aPart, everyPart }
    var missing: Missing?
    /// Content-free: the refused answer can hold message text, so only the kind
    /// of the failure is named. The kind keeps the two words the connection and
    /// size checks look for.
    var description: String {
        let text = "\(underlying)"
        return "Structure unreadable: " + (["PayloadTooLargeError", "IMAPDecoderError"].first(where: text.contains) ?? "a text of the email")
    }

    /// Whether `error` is the parser refusing an answer, not a lost connection,
    /// a refusal by the server or a timeout.
    static func refusedByParser(_ error: any Error) -> Bool {
        let text = "\(error)"
        return text.contains("PayloadTooLargeError") || text.contains("IMAPDecoderError")
    }
}

/// A folder listing that proved nothing about the folder's contents (#755):
/// the server said the folder is empty and did not confirm it (on IMAP, the
/// `UID SEARCH ALL` that must confirm a SELECT's `EXISTS 0` found messages,
/// listed none, or the server refused it with a NO or BAD). The listing removes
/// nothing and records no counters. The one classifier
/// (`SyncEngine.runListing`) makes it UNPROVEN for this folder only; every
/// route goes on with the other folders and the next pass lists it again. A
/// connection lost on the way is not this error: it stays a connection error.
struct ProviderListingUnconfirmed: Error, CustomStringConvertible, CustomDebugStringConvertible {
    let folder: String
    /// The server's refusal text; nil when the server contradicted the empty count.
    let refusal: String?
    /// Content-free: no folder name and no server text, so the always-on logs
    /// never carry them (`debugDescription` has both, for debug-gated lines).
    var description: String {
        refusal != nil
            ? "Listing: a folder reported empty and the server refused to confirm it"
            : "Listing: a folder reported empty but the server holds messages"
    }
    var debugDescription: String {
        if let refusal {
            return "Listing: \(folder) was reported empty and the server refused to confirm it: \(refusal)"
        }
        return "Listing: \(folder) was reported empty but the server holds messages"
    }
}

/// The copy a provider keeps in Sent, as its answer to the send named it: the
/// message's id in the provider's own address space, and its native
/// conversation id when the provider has one. Opaque above the provider
/// boundary: the Outbox only writes them onto the optimistic Sent row, as the
/// sync writes the same fields for a listed message.
struct SentCopyIdentity: Sendable, Equatable {
    let providerMessageId: String
    let threadId: String?
}

/// What a look for a sent message found (`EmailProvider.lookInSent`); the identity as a send's answer gives it.
enum SentCopyLook: Sendable, Equatable {
    case missing
    case found(SentCopyIdentity?)
}

/// The Sent copy a send named, as the provider's own header listing reads it:
/// the Message-ID the provider gave the message it keeps (Gmail replaces the
/// one the send wrote), its date and order date (`MessageHeaderInfo.date`,
/// `.providerOrderDate`) and its conversation id (`identity.threadId`: the
/// listing's, else the send's answer's), the fields the sync stores for the copy.
struct ListedSentCopy: Sendable, Equatable {
    let identity: SentCopyIdentity
    let rfc822MessageId: String
    let date: Date
    let providerDate: Date
}

/// True when `id` matches a TabMail-internal optimistic-placeholder shape.
/// `sent-<UUID>` (`AccountManager.insertOptimisticSentHeader`, in
/// `AccountManagerOutbox.swift`, when the provider's Sent copy was not read) and `draft-<UUID>`
/// (`AccountManager.queueDraftSave`, in `AccountManagerActions.swift`) are written into
/// `messageHeader.messageId` so the row exists in the user's Sent/Drafts view
/// before the server has assigned a real id. They MUST NOT be forwarded to
/// any provider's HTTP/IMAP fetch — the server has no record of them. Used
/// as a defensive guard at the provider boundary; the upstream queues are
/// supposed to gate these out via `bodyComplete=1`, and reaching this guard
/// means a regression somewhere upstream. It is also the action-admission
/// predicate: `AccountManager.admittedOrdinaryActionTargets` refuses these ids
/// unless the account's provider says `placeholderIdsAreAddressable`.
func isSyntheticPlaceholderId(_ id: String) -> Bool {
    id.hasPrefix("sent-") || id.hasPrefix("draft-")
}

/// `EmailProvider.placeholderIdsAreAddressable` of the provider type that serves
/// `account`, read without a provider instance so admission can ask it inside a
/// database write. The account-to-type mapping lives here, beside the protocol,
/// so nothing above the provider boundary names a provider type. Demo is stored
/// as IMAP but is served by `DemoProvider`; an account kind with no mail
/// provider (CalDAV) answers `false`.
func placeholderIdsAreAddressable(for account: Account) -> Bool {
    emailProviderType(accountId: account.id, provider: account.provider)?.placeholderIdsAreAddressable ?? false
}

/// `EmailProvider.changeBookmark(_:claimsHeld:)` of the provider type that
/// serves the account, read without a provider instance inside a write.
func changeBookmark(_ cursor: String, claimsHeld messageId: String, accountId: String, provider: AccountProvider) -> Bool {
    emailProviderType(accountId: accountId, provider: provider)?.changeBookmark(cursor, claimsHeld: messageId) ?? false
}

/// The provider type that serves an account; nil for a kind with no mail provider.
private func emailProviderType(accountId: String, provider: AccountProvider) -> (any EmailProvider.Type)? {
    if accountId == DemoSeed.demoAccountId { return DemoProvider.self }
    switch provider {
    case .gmail: return GmailProvider.self
    case .outlook: return ExchangeProvider.self
    case .imap, .icloud: return IMAPProvider.self
    case .caldav: return nil
    }
}
