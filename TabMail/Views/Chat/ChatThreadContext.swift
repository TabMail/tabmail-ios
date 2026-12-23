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
    /// Set while the chips come from the user's own files (`ChatExtras.isFromOwnFiles`): shown with
    /// nothing to tap (`AttachmentChipLabels`).
    let ownFiles: ChatExtras?

    var attachmentNames: [String] { attachments.map(\.filename) }

    init(_ extras: ChatExtras) {
        attachments = (extras.chips ?? []).map(\.attachment)
        moreAttachments = extras.moreAttachments ?? 0
        invite = extras.invite
        ownFiles = extras.isFromOwnFiles ? extras : nil
    }
}

/// An invite read from the email's calendar file, not from AI: what its card shows. Kept on the
/// header with the chips (`ChatExtras`); the calendar file itself is not, and Add to Calendar reads
/// it from the body (`calendarText`).
struct ChatInvite: Codable, Equatable, Sendable {
    let title: String
    /// A timed event's start and end, as instants, shown in the device's zone as the card is drawn.
    let start: Date?
    let end: Date?
    /// An all-day event's first day and end day (the calendar file's own end, the day after the
    /// last), as calendar dates in `dayFormat`: the same days in every time zone, where an instant
    /// read at one zone's midnight would show the day before in a zone further west.
    let startDay: String?
    let endDay: String?
    /// The organizer, then each attendee once, by name or else address: the first
    /// `ChatViewLayout.inviteNameCount`.
    let people: [String]
    /// How many people past `people`, shown as "and N more"; nil when none.
    let morePeople: Int?

    enum CodingKeys: String, CodingKey {
        case title = "t", start = "s", end = "e", startDay = "sd", endDay = "ed", people = "p", morePeople = "m"
    }

    /// The calendar-date text of `startDay` and `endDay`.
    static let dayFormat = "yyyy-MM-dd"

    var isAllDay: Bool { startDay != nil }

    /// The card's start and end to format in `zone`: an all-day event's days at that zone's
    /// midnight, a timed event's instants as they are. Nil when neither is stored.
    func shownTimes(in zone: TimeZone) -> (start: Date, end: Date)? {
        if let startDay {
            let format = FixedDateFormat.formatter(Self.dayFormat, timeZone: zone)
            guard let first = format.date(from: startDay) else { return nil }
            return (first, endDay.flatMap { format.date(from: $0) } ?? first)
        }
        guard let start else { return nil }
        return (start, end ?? start)
    }

    /// The people line: the names, then "and N more" for the rest.
    var peopleLine: String {
        let names = people.joined(separator: ", ")
        guard let morePeople, morePeople > 0 else { return names }
        return "\(names) and \(morePeople) more"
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
        let shown = Array(names.prefix(ChatViewLayout.inviteNameCount))
        let more = names.count - shown.count
        if parsed.isAllDay {
            // The parser reads a date-only value at the device zone's midnight; the same zone,
            // now, gives back its calendar date.
            let format = FixedDateFormat.formatter(dayFormat, timeZone: .current)
            return ChatInvite(
                title: parsed.title, start: nil, end: nil,
                startDay: format.string(from: start), endDay: parsed.endDate.map { format.string(from: $0) },
                people: shown, morePeople: more > 0 ? more : nil)
        }
        return ChatInvite(
            title: parsed.title, start: start, end: parsed.endDate, startDay: nil, endDay: nil,
            people: shown, morePeople: more > 0 ? more : nil)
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
    /// The accounts whose folders are in the two sets above: those of the emails this was read for.
    var accountIdsWithFolders: Set<String> = []
    /// The thread's user labels, as the collapsed inbox row shows them.
    var labels: [UserLabel] = []
    var extras: [String: ChatMemberExtras] = [:]
    /// Read from the database; false before the first read and for a read that failed.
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
                context.accountIdsWithFolders = accountIds.intersection(context.accounts.map(\.id))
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
                    let json: String? = row[ChatExtras.columnName]
                    if let json, let extras = ChatExtras.decoded(json) {
                        context.show(extras, for: id)
                    } else {
                        // A value that does not decode (written by another build, or damaged)
                        // counts as not computed: read from the cached body, as NULL is.
                        if json != nil, DebugModeManager.isLoggingEnabled() {
                            BackgroundSyncLogger.logDebug("[ChatView] chat extras of \(id.prefix(12))… do not decode; reading the body")
                        }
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
            // Not loaded: the chat keeps what it last read, and the next member change reads again.
            return ChatThreadContext()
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
