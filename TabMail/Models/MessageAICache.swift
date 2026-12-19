/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// Persistent AI cache keyed by TB-compatible unique message key.
/// Survives MessageHeader deletion (stale detection, UIDVALIDITY changes).
/// Key format matches TB's getUniqueMessageKey(): "{accountId}:{folderPath}:{rfc822MessageId}"
struct MessageAICache: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    static let databaseTableName = "messageAICache"

    /// Unique key: "{accountId}:{folderPath}:{rfc822MessageId}"
    var key: String

    /// RFC 2822 Message-ID (for direct Device Sync probe lookup without parsing the composite key)
    var rfc822MessageId: String?

    // Summary fields (matches TB's summary cache)
    var summaryBlurb: String?
    var summaryTodos: String?
    var reminderDate: String?
    var reminderTime: String?
    var reminderContent: String?
    /// The summary's text message (`MessageHeader.summaryTextMessage`).
    var summaryTextMessage: String?
    /// The words the user wrote for an email sent from the chat (`MessageHeader.userTextMessage`):
    /// not an AI result, kept here so the email's Sent copy takes them as it takes its summary.
    var userTextMessage: String?

    // Action field (matches TB's action cache — plain ActionTag enum)
    var actionTag: ActionTag?

    // Reply cache (matches TB's reply: IDB prefix in replyGenerator.js)
    var cachedReply: String?
    var replyGeneratedAt: Date?
    /// The reply's text message (`MessageHeader.replyTextMessage`).
    var replyTextMessage: String?
    /// The reply's change command (`MessageHeader.replyChangeCommand`).
    var replyChangeCommand: String?
    /// The entry's hidden-value entries (`MessageHeader.privacyValues`).
    var privacyValues: String?

    /// The entries for the tokens the AI texts above hold (`StoredPrivacyValues`), JSON, NULL when there are none.
    var privacyValues: String?

    var updatedAt: Date

    // GRDB Identifiable: use `key` as the primary key
    var id: String { key }

    // Tell GRDB the primary key column name
    nonisolated(unsafe) static let databaseSelection: [any SQLSelectable] = [AllColumns()]

    init(key: String, rfc822MessageId: String? = nil) {
        self.key = key
        self.rfc822MessageId = rfc822MessageId
        self.updatedAt = Date()
    }

    /// Build the cache key matching TB's getUniqueMessageKey() format.
    /// Returns nil if rfc822MessageId is nil or empty (skip cache for those messages).
    /// Delegates to the shared `MessageIdentity` helper so NSE + main app
    /// emit byte-identical keys — do NOT inline the interpolation.
    static func cacheKey(accountId: String, folderPath: String, rfc822MessageId: String?) -> String? {
        MessageIdentity.aiCacheKey(accountId: accountId, folderPath: folderPath, rfc822MessageId: rfc822MessageId)
    }

    /// Every entry of one account for one Message-ID, whatever folder its key names: the email's
    /// results made while it was in another folder (#1832). It seeks `messageAICache_rfc822MessageId`
    /// (named with `INDEXED BY`, so statistics cannot turn it into a scan, ADR-IOS-029); the
    /// account is the key's first part, as `SyncEngine.aiCacheHasEmailSQL` reads it. It reads one
    /// email's copies: one entry per folder the email had results in.
    nonisolated static let accountEntriesSQL = """
        SELECT * FROM messageAICache INDEXED BY messageAICache_rfc822MessageId
        WHERE rfc822MessageId = ? AND substr(key, 1, length(?) + 1) = ? || ':'
        """

    /// The newest entry of `accountId` for `rfc822MessageId` under any folder's key, or nil. Only
    /// the email's own account: a summary and an action are made with the account's own inputs
    /// (the user's name, knowledge base and action prompt), so another account's result can be
    /// wrong for this one.
    static func newestAccountEntry(accountId: String, rfc822MessageId: String, db: Database) throws -> MessageAICache? {
        try MessageAICache
            .fetchAll(db, sql: accountEntriesSQL, arguments: [rfc822MessageId, accountId, accountId])
            .max { $0.updatedAt < $1.updatedAt }
    }

    /// Restore cached AI state into a newly created or re-addressed MessageHeader.
    /// Preserves first-compute-wins: doesn't overwrite actionTag if already set from server.
    ///
    /// The entry under the header's own key is used; when there is none, the newest entry of the
    /// header's account with the same Message-ID under another folder's key (`newestAccountEntry`,
    /// #1832): the email's results made before it moved, whoever moved it (another client's
    /// archive reaches the app as a removal and a new row in the archive folder). That entry is
    /// copied under the header's key; the one it came from is left to the orphaned-entry purge,
    /// which keeps it while the email is on the device. The action is inbox-scoped (a row leaving
    /// the Inbox loses it, `AccountManager.optimisticMoveToFolder`), so a header outside the Inbox
    /// takes none from another folder's entry, and its copy keeps none.
    ///
    /// `sourceMessageId`: the Message-ID the entry was written under, when it is not the header's
    /// own: a send's Sent copy that its provider gave a Message-ID of its own (Gmail), whose summary
    /// was made at Send under the one the send wrote. The entry is then kept under the header's
    /// Message-ID too, so it lives with the email; the one under `sourceMessageId` is left to the
    /// orphaned-entry purge.
    static func restoreIfCached(
        into header: inout MessageHeader,
        from sourceMessageId: String? = nil,
        accountId: String,
        folderPath: String,
        db: Database
    ) throws {
        let entryMessageId = sourceMessageId ?? header.rfc822MessageId
        guard let key = cacheKey(
            accountId: accountId,
            folderPath: folderPath,
            rfc822MessageId: entryMessageId
        ), let entryMessageId else { return }

        var fromAnotherFolder = false
        var found = try MessageAICache
            .filter(Column("key") == key)
            .fetchOne(db)
        if found == nil {
            found = try newestAccountEntry(accountId: accountId, rfc822MessageId: entryMessageId, db: db)
            fromAnotherFolder = found != nil
        }
        guard var cached = found else { return }
        // Action tags are Inbox-only (ADR-IOS-078): another folder's action never reaches a row
        // outside the Inbox, nor the copy saved under its key.
        if fromAnotherFolder && !header.isInInbox {
            cached.actionTag = nil
        }

        // Restore summary fields only if header doesn't have them
        if header.summaryBlurb == nil, let blurb = cached.summaryBlurb, !blurb.isEmpty {
            header.summaryBlurb = blurb
            header.summaryTodos = cached.summaryTodos
            header.reminderDate = cached.reminderDate
            header.reminderTime = cached.reminderTime
            header.reminderContent = cached.reminderContent
            header.summaryTextMessage = cached.summaryTextMessage
        }

        // The user's own words for a sent email, on their own: they are written at the queue
        // write, before any summary, and a Sent copy that arrives before its summary takes them
        // now and the summary later (`SentEmailSummary`).
        if header.userTextMessage == nil, let words = cached.userTextMessage, !words.isEmpty {
            header.userTextMessage = words
        }

        // Restore action ONLY if header doesn't already have one from server
        // (IMAP keywords/Gmail labels take precedence — first-compute-wins)
        if header.actionTag == nil, let cachedTag = cached.actionTag {
            // ReplyDetect: if message already replied, override "reply" → "none" on header
            // (matches TB's messageProcessor.js ReplyDetect logic)
            // AI cache keeps the original LLM value (like TB's action:orig: key)
            let effectiveTag = (cachedTag == .reply && header.isReplied) ? ActionTag.none : cachedTag
            header.setActionTag(effectiveTag)
            if effectiveTag != cachedTag {
                if DebugModeManager.isLoggingEnabled() { print("[ReplyDetect] Cache restore: reply→none for \(header.messageId) (already replied)") }
            }
        }

        // Restore cached reply if header doesn't have one
        if let reply = cached.suggestion, !reply.body.isEmpty {
            _ = header.replaceSuggestion(with: reply, ifStill: nil)
        }
        // The texts copied above keep their tokens; the header takes the entry's values for them.
        header.keepValues(adding: cached.storedPrivacyValues, patterns: try storedPatterns())

        cached.updatedAt = Date()
        // The entry is saved under the header's own key (the lookup key when the header has no
        // Message-ID); one found under any other key is copied there, never changed in place.
        let headerKey = cacheKey(accountId: accountId, folderPath: folderPath, rfc822MessageId: header.rfc822MessageId)
        let saveKey = headerKey ?? key
        if saveKey != cached.key {
            cached.key = saveKey
            cached.rfc822MessageId = headerKey == nil ? entryMessageId : header.rfc822MessageId
        }
        try cached.save(db)

        if DebugModeManager.isLoggingEnabled() {
            print("[AICache] Restored for \(header.messageId)\(fromAnotherFolder ? " from another folder's entry" : "")")
        }
    }

    /// Write AI state to the persistent cache (upsert).
    /// Only overwrites non-nil parameters — preserves existing cached fields — except the two
    /// text messages, which belong to their result: a new summary (`summaryBlurb` given) sets
    /// `summaryTextMessage` to the one passed, nil included, and a new reply (`reply` given)
    /// sets the whole suggestion (`reply`, one value), so a result without one never keeps an older result's.
    /// `userTextMessage`, the user's own words for a sent email, is written only when given and
    /// belongs to no result: no summary or reply write changes it.
    /// No-op if rfc822MessageId is nil (skip cache for messages without Message-ID). An existing
    /// entry without a Message-ID takes this one; a stored one is never replaced.
    static func writeThrough(
        accountId: String,
        folderPath: String,
        rfc822MessageId: String?,
        summaryBlurb: String? = nil,
        summaryTodos: String? = nil,
        reminderDate: String? = nil,
        reminderTime: String? = nil,
        reminderContent: String? = nil,
        summaryTextMessage: String? = nil,
        userTextMessage: String? = nil,
        actionTag: ActionTag? = nil,
        reply: ReplyResult? = nil,
        replyGeneratedAt: Date? = nil,
        // Every production writer passes its request's entries; the writers fence holds them to it.
        values: PrivacyValues = .empty,
        db: Database
    ) throws {
        guard let key = cacheKey(
            accountId: accountId,
            folderPath: folderPath,
            rfc822MessageId: rfc822MessageId
        ) else { return }

        var cache = try MessageAICache
            .filter(Column("key") == key)
            .fetchOne(db) ?? MessageAICache(key: key, rfc822MessageId: rfc822MessageId)
        // The orphan purge keeps an entry only by this Message-ID. An existing entry without one
        // (NULL or empty: an older build's, or one the extension's merge wrote before it stored
        // the Message-ID) takes it from this write; a stored one is kept.
        if cache.rfc822MessageId?.isEmpty ?? true { cache.rfc822MessageId = rfc822MessageId }

        // Only overwrite non-nil values (preserves existing fields on partial updates)
        if let summaryBlurb {
            cache.summaryBlurb = summaryBlurb
            cache.summaryTextMessage = summaryTextMessage
        }
        if let summaryTodos { cache.summaryTodos = summaryTodos }
        if let reminderDate { cache.reminderDate = reminderDate }
        if let reminderTime { cache.reminderTime = reminderTime }
        if let reminderContent { cache.reminderContent = reminderContent }
        if let userTextMessage { cache.userTextMessage = userTextMessage }
        if let actionTag { cache.actionTag = actionTag }
        if let reply { cache.storeSuggestion(reply) }
        if let replyGeneratedAt { cache.replyGeneratedAt = replyGeneratedAt }
        cache.keepValues(adding: values, patterns: try MessageAICache.storedPatterns())
        cache.updatedAt = Date()
        try cache.save(db)
    }
}

/// The AI Suggestion as the cache keeps it: the same one value as the header's
/// (`MessageHeader.suggestion`), read and written whole.
extension MessageAICache {
    var suggestion: ReplyResult? {
        cachedReply.map { ReplyResult(body: $0, textMessage: replyTextMessage, changeCommand: replyChangeCommand) }
    }

    mutating func storeSuggestion(_ value: ReplyResult) {
        cachedReply = value.body
        replyTextMessage = value.textMessage
        replyChangeCommand = value.changeCommand
    }
}
