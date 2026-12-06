/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Observation

/// A thread read before it shows, so its first frame is the whole thread (ADR-IOS-114 decision 24).
///
/// A new email's chat becomes its sent email's thread once the Sent copy is in. A thread built from
/// the copy's id alone reads it after it shows: for its first frames it drew a spinner, then faded
/// the email in on the other person's side, and moved it to the user's side once it had read the
/// user's own addresses. Between the new email and the thread, that was a blink. So the chat reads
/// the thread first, with the reads the thread makes anyway: its view model resolves the email and
/// reads the thread's other emails (`MessageDetailViewModel.loadBody`; a chat's loads no body,
/// ios#1764), and its context (`ChatThreadContext.load`) tells the user's own emails apart. The
/// thread then starts with both (`ChatThreadView(opened:)`).
///
/// Its header (`ChatThreadHeader`) is shown by the hosting screen's own toolbar item, the one item
/// it keeps for its whole life, first with the new email's header, then with the thread's: an item
/// the thread brought itself would come into the navigation bar some commits after the thread's
/// content, and for those commits the bar had no header at all.
@MainActor
struct ChatThreadOpened {
    let viewModel: MessageDetailViewModel
    let context: ChatThreadContext
    let header: ChatThreadHeader

    /// Reads the thread of the email `messageId`: until the email is resolved and the thread's other
    /// emails are read (`threadReadEnded`, a failed read included), all local rows; then the context
    /// of all of them. A chat loads no body (`loadsBody: false`, ios#1764). Cancelled, it cancels the
    /// load it started; a load cancelled while it resolves the email runs once more on a task of its
    /// own and ends after the thread read (`deferAfterCancel`); like any open, it syncs the email's
    /// folder only when the email is not on the device.
    static func read(messageId: String) async -> ChatThreadOpened {
        await read(viewModel: MessageDetailViewModel(messageId: messageId, loadsBody: false))
    }

    /// `read(messageId:)` with the view model given, which starts its load here (the tests give
    /// theirs a held body fetch).
    static func read(viewModel: MessageDetailViewModel) async -> ChatThreadOpened {
        let load = Task { await viewModel.loadBody() }
        return await withTaskCancellationHandler {
            for await read in Observations({ @MainActor in
                viewModel.messageNotFound || (viewModel.message != nil && viewModel.threadReadEnded)
            }) where read { break }
            let members = viewModel.messageNotFound ? [] : ChatThreadView.members(of: viewModel)
            let context = members.isEmpty
                ? ChatThreadContext()
                : await ChatThreadContext.load(members: members, pool: AppDatabase.dbPool)
            let thread = ChatThreadView.thread(
                members: ChatThreadView.members(of: viewModel), context: context, unreadAtOpen: [],
                preferredId: viewModel.message?.id)
            return ChatThreadOpened(viewModel: viewModel, context: context,
                                    header: ChatThreadHeader(people: thread.replyPeople))
        } onCancel: {
            load.cancel()
        }
    }
}

/// The header of a thread another screen hosts (`ChatThreadOpened`): who a reply goes to, kept by
/// the thread (`ChatThreadView`), and the names' tap, which the thread answers by opening who its
/// reply goes to.
@MainActor @Observable
final class ChatThreadHeader {
    var people: [ChatThread.Person]
    /// The names were tapped; the thread clears it as it opens who the reply goes to.
    var asksReplyTo = false

    init(people: [ChatThread.Person]) {
        self.people = people
    }
}

/// An open from a list that slides its chat in only once the chat is read (ios#1757, ADR-IOS-114):
/// the inbox's row tap and its Reply tag read the chat first (`ChatThreadOpened.read`, off the main
/// actor's own work: the view model's reads), and only then set the selection that pushes it. The
/// chat (`MessageOpenView`) takes the read in place of reading again after it shows, so its first
/// frame already has what the read found. While a read runs, its row keeps its selected look
/// (`pendingId`). One open at a time: a later tap, or the list going away, drops the earlier one
/// (the last tap wins, nothing is queued). The finished read is held for as long as its open is the
/// selection (`selectionChanged`): on iPhone the collapsed split view builds the chat again for the
/// same open (ADR-IOS-054), and the chat built again takes the same read.
@MainActor @Observable
final class ChatOpenPreparation {
    static let shared = ChatOpenPreparation()

    /// The email whose chat is being read for an open, until its read ends or a later open drops it.
    private(set) var pendingId: String?
    /// The finished read, while its open is the selection, until a later open replaces it.
    @ObservationIgnored private var prepared: (id: String, opened: ChatThreadOpened)?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// How many opens have started, so a test can tell that one tap starts one open: a second open
    /// for the same tap drops the first one's read and starts it again.
    @ObservationIgnored private(set) var opensStarted = 0

    /// Reads the chat of `messageId`, then runs `open` (which sets the selection that pushes it),
    /// unless a later open or `cancel` came first.
    func open(_ messageId: String, then open: @escaping @MainActor () -> Void) {
        opensStarted += 1
        task?.cancel()
        pendingId = messageId
        task = Task {
            let opened = await ChatThreadOpened.read(messageId: messageId)
            guard !Task.isCancelled, self.pendingId == messageId else { return }
            self.prepared = (messageId, opened)
            self.pendingId = nil
            self.task = nil
            open()
        }
    }

    /// Drops the open still reading, if any (its list went away). A finished read stays for its chat.
    func cancel() {
        task?.cancel()
        task = nil
        pendingId = nil
    }

    /// The finished read for `messageId`'s chat, if the last open read it and is still the selection.
    func read(for messageId: String) -> ChatThreadOpened? {
        prepared?.id == messageId ? prepared?.opened : nil
    }

    /// The selection is now `selectedId` (`MailNavigationView`): a read held for another open is let
    /// go, as the open it was for has ended (the user went back or opened another email).
    func selectionChanged(to selectedId: String?) {
        if let prepared, prepared.id != selectedId { self.prepared = nil }
    }
}
