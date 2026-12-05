/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import GRDB

/// What a bubble shows beyond its header: attachment chips, "+N" for the rest, and an invite card.
struct ChatMemberExtras {
    /// The chips it shows and opens (`AttachmentListView.ChipStyle`).
    let attachments: [AttachmentInfo]
    /// How many attachments more, shown as "+N".
    let moreAttachments: Int
    let invite: ChatInvite?

    var attachmentNames: [String] { attachments.map(\.filename) }

    init(_ extras: ChatExtras) {
        attachments = (extras.chips ?? []).map(\.attachment)
        moreAttachments = extras.moreAttachments ?? 0
        invite = extras.invite
    }
}

/// An invite read from the email's calendar file, not from AI: what its card shows. Kept on the
/// header with the chips (`ChatExtras`); the calendar file itself is not, and Add to Calendar reads
/// it from the body (`calendarText`).
struct ChatInvite: Codable, Equatable, Sendable {
    let title: String
    let start: Date
    let end: Date?
    let isAllDay: Bool
    /// The organizer, then each attendee once, by name or else address: the first
    /// `ChatViewLayout.inviteNameCount`, more than the card's two lines hold.
    let people: [String]

    enum CodingKeys: String, CodingKey {
        case title = "t", start = "s", end = "e", isAllDay = "d", people = "p"
    }

    /// The calendar file holds an event the user can add: a request with a start time. Replies,
    /// refreshes and counters are refused, as by today's attachment tap.
    static func from(icsText: String) -> ChatInvite? {
        guard let parsed = ICSBuilder.parseIncoming(icsText), let start = parsed.startDate,
              ICSCalendarImporter.allowsAddToCalendar(Data(icsText.utf8)),
              parsed.method.uppercased() != "CANCEL" else { return nil }
        var names: [String] = []
        if let organizer = parsed.organizer {
            names.append(organizer.name.isEmpty ? organizer.email : organizer.name)
        }
        for attendee in parsed.attendees {
            let name = attendee.name.isEmpty ? attendee.email : attendee.name
            if !names.contains(name) { names.append(name) }
        }
        return ChatInvite(
            title: parsed.title, start: start, end: parsed.endDate, isAllDay: parsed.isAllDay,
            people: Array(names.prefix(ChatViewLayout.inviteNameCount)))
    }

    /// The email's calendar file, for Add to Calendar: from its cached body, or, when a cleanup
    /// took the body, from the body fetched again (`fetchBody`, the email view's own fetch). Nil
    /// when the body holds none.
    static func calendarText(
        for message: MessageHeader, pool: PrioritizedDatabase,
        fetchBody: @Sendable (MessageHeader) async throws -> Void
    ) async throws -> String? {
        if let cached = try await cachedCalendarText(id: message.id, pool: pool) { return cached }
        try await fetchBody(message)
        return try await cachedCalendarText(id: message.id, pool: pool)
    }

    private static func cachedCalendarText(id: String, pool: PrioritizedDatabase) async throws -> String? {
        try await pool.read { db in
            try String.fetchOne(db, sql: "SELECT icsText FROM messageBody WHERE id = ?", arguments: [id])
        }
    }
}

/// The database facts the chat needs besides its headers, read off the main thread.
struct ChatThreadContext {
    var accounts: [Account] = []
    var draftFolderIds: Set<String> = []
    var sentFolderIds: Set<String> = []
    /// The thread's user labels, as the collapsed inbox row shows them.
    var labels: [UserLabel] = []
    var extras: [String: ChatMemberExtras] = [:]
    var isLoaded = false

    var ownAddresses: Set<String> { Set(accounts.map { $0.emailAddress.lowercased() }) }

    /// The name of each of the user's addresses whose account has one (`Account.displayName`), for
    /// a chat whose people are the user's own addresses (`ChatThread.replyPeople`).
    var ownNames: [String: String] {
        var names: [String: String] = [:]
        for account in accounts where !account.displayName.trimmingCharacters(in: .whitespaces).isEmpty {
            let address = account.emailAddress.lowercased()
            if names[address] == nil { names[address] = account.displayName }
        }
        return names
    }

    /// A member's extras, when it has any to show.
    private mutating func show(_ memberExtras: ChatExtras, for id: String) {
        guard !memberExtras.isEmpty else { return }
        extras[id] = ChatMemberExtras(memberExtras)
    }

    static func load(members: [MessageHeader], pool: PrioritizedDatabase) async -> ChatThreadContext {
        let ids = members.map(\.id)
        let accountIds = Set(members.map(\.accountId))
        do {
            return try await pool.read { db in
                var context = ChatThreadContext()
                context.accounts = try Account.fetchAll(db)
                let folders = try Folder
                    .filter(accountIds.contains(Column("accountId")))
                    .filter([FolderRole.drafts.rawValue, FolderRole.sent.rawValue].contains(Column("role")))
                    .fetchAll(db)
                context.draftFolderIds = Set(folders.filter { $0.role == .drafts }.map(\.id))
                context.sentFolderIds = Set(folders.filter { $0.role == .sent }.map(\.id))
                let labelsById = try UserLabelStore.loadLabels(for: ids, in: db)
                context.labels = UserLabel.union(ids.map { labelsById[$0] ?? [] })
                // Every member's chips and invite, from its header (`ChatExtras`), which no
                // cleanup of the cached body takes. A member whose value is not computed yet
                // (NULL: a body cached before v119) is read from its cached body as before: its
                // attachment list and calendar file, never its HTML, as the thread is uncapped
                // (the bubbles show text messages).
                let stored = try Row.fetchAll(db, MessageHeader
                    .select(Column("id"), Column(ChatExtras.columnName))
                    .filter(keys: ids))
                var notComputed: [String] = []
                for row in stored {
                    let id: String = row["id"]
                    if let json: String = row[ChatExtras.columnName] {
                        if let extras = ChatExtras.decoded(json) { context.show(extras, for: id) }
                    } else {
                        notComputed.append(id)
                    }
                }
                if !notComputed.isEmpty {
                    let rows = try Row.fetchAll(db, MessageBody
                        .select(Column("id"), Column("attachmentsJSON"), Column("icsText"))
                        .filter(keys: notComputed))
                    for row in rows {
                        let extras = ChatExtras.make(attachmentsJSON: row["attachmentsJSON"], icsText: row["icsText"])
                        context.show(extras, for: row["id"])
                    }
                }
                context.isLoaded = true
                return context
            }
        } catch {
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[ChatView] context load failed: \(error)")
            }
            // Shown without extras; the next member change reads again.
            var context = ChatThreadContext()
            context.isLoaded = true
            return context
        }
    }
}

/// The time stamp between bubbles: "Today 17:49", "Yesterday 09:02", "Mon 09:12" within the
/// week, else "Mar 19, 09:12". Every date text is in the Gregorian calendar whatever
/// calendar the phone is set to, built by `FixedDateFormat` as the inbox row's
/// (`formattedForInbox`); the time keeps the phone's 12/24-hour setting. `calendar` (the phone's)
/// decides only the day boundaries, which fall at the same instants in every calendar.
enum ChatTimeStamp {
    static func text(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let zone = calendar.timeZone
        let time = FixedDateFormat.localized(dateStyle: .none, timeStyle: .short, timeZone: zone).string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return "Today \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday \(time)" }
        if let weekAgo = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now)),
           date >= weekAgo, date < now {
            return "\(FixedDateFormat.formatter("EEE", timeZone: zone).string(from: date)) \(time)"
        }
        // "This year" is the Gregorian year the text shows, not the phone calendar's year.
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = zone
        let format = gregorian.isDate(date, equalTo: now, toGranularity: .year) ? "MMM d" : "MMM d, yyyy"
        return "\(FixedDateFormat.formatter(format, timeZone: zone).string(from: date)), \(time)"
    }
}
