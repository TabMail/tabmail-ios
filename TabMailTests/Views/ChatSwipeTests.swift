/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import Testing
import UIKit
// `reset`, which UIKit calls on the swipe's pan once a drag, tap or scroll is over.
import UIKit.UIGestureRecognizerSubclass
@testable import TabMail

/// ADR-IOS-114 decision 12: the chat's swipes.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. A right swipe on a read bubble offers "Unread from here": it and every newer email become
///     unread, never the user's own; on an unread bubble "Read up to here": it and every older
///     email become read.
///  2. Afterwards the Unread line marks the emails unread then.
///  3. Archive, Delete and Move act on every email in the opened email's folder, once each.
///  4. In the inbox, Read on a collapsed chat reads the whole chat when the chat view is on; every
///     other case is today's single-email toggle.
///  5. A let-go swipe opens, closes, or (where allowed) runs the edge button, and a drag never
///     goes past closed or fully open. A drag the system cancels or fails closes and runs
///     nothing, however far it went.
///  6. With nothing open a reveal takes a drag toward its buttons, but a bubble leaves the screen's
///     left edge to the back swipe; while one is open only it takes sideways drags on itself, and the
///     closer takes every other touch (a vertical drag anywhere, scrolling alongside), the screen's
///     recognizers waiting for it and the window's (the keyboard-dismiss tap) running alongside.
///     Both back swipes wait for the pans. Real drags: ChatSwipeUITests.
///  7. The views wire each of these: hosted SwiftUI views cannot be driven from a unit test, so the
///     wiring is read from the source.
@Suite("Chat swipes")
@MainActor
struct ChatSwipeTests {
    private static let me = "me@example.com"
    private static let now = Date()

    private static func header(
        _ uid: String, fromAddress: String = "alex@example.com", minutesAgo: Double,
        isRead: Bool, folder: String = "INBOX"
    ) -> MessageHeader {
        var header = MessageHeader(
            messageId: uid, subject: "Plans", from: "Alex Doe", fromAddress: fromAddress,
            to: me, date: now.addingTimeInterval(-minutesAgo * 60), snippet: "snippet \(uid)",
            folderId: "acc1:\(folder)", accountId: "acc1", folderPath: folder, isInInbox: folder == "INBOX")
        header.rfc822MessageId = "<\(uid)@example.com>"
        header.isRead = isRead
        return header
    }

    private static func items(_ members: [MessageHeader]) -> [ChatThread.Item] {
        ChatThread(
            members: members, replyAddresses: { [$0.fromAddress] }, ownAddresses: [me],
            draftFolderIds: [], sentFolderIds: ["acc1:Sent"], unreadAtOpen: [], preferredId: nil
        ).items
    }

    /// Oldest first: read, own (read), read, unread, read.
    private static let thread: [ChatThread.Item] = items([
        header("1", minutesAgo: 50, isRead: true),
        header("2", fromAddress: me, minutesAgo: 40, isRead: true, folder: "Sent"),
        header("3", minutesAgo: 30, isRead: true),
        header("4", minutesAgo: 20, isRead: false),
        header("5", minutesAgo: 10, isRead: true),
    ])

    private static func uids(_ headers: [MessageHeader]) -> [String] { headers.map(\.messageId) }

    // MARK: - 1. Unread from here, Read up to here

    @Test("A read bubble offers Unread from here, an unread one Read up to here")
    func readAction() {
        #expect(ChatSwipe.ReadAction(for: Self.thread[0].header) == .unreadFromHere)
        #expect(ChatSwipe.ReadAction(for: Self.thread[3].header) == .readUpToHere)
        #expect(ChatSwipe.ReadAction.unreadFromHere.title == "Unread from here")
        #expect(ChatSwipe.ReadAction.readUpToHere.title == "Read up to here")
        #expect(ChatSwipe.ReadAction.unreadFromHere.isRead == false)
        #expect(ChatSwipe.ReadAction.readUpToHere.isRead == true)
    }

    @Test("Unread from here takes this email and every newer one still read, never the user's own")
    func unreadFromHere() {
        let ids = Self.thread.map(\.id)
        #expect(Self.uids(ChatSwipe.readTargets(.unreadFromHere, at: ids[0], in: Self.thread)) == ["1", "3", "5"],
                "own email 2 and already-unread 4 are left alone")
        #expect(Self.uids(ChatSwipe.readTargets(.unreadFromHere, at: ids[2], in: Self.thread)) == ["3", "5"],
                "older emails stay read")
        #expect(ChatSwipe.readTargets(.unreadFromHere, at: "missing", in: Self.thread).isEmpty)
    }

    @Test("Read up to here takes this email and every older one still unread")
    func readUpToHere() {
        let older = Self.items([
            Self.header("1", minutesAgo: 30, isRead: false),
            Self.header("2", minutesAgo: 20, isRead: true),
            Self.header("3", minutesAgo: 10, isRead: false),
            Self.header("4", minutesAgo: 5, isRead: false),
        ])
        #expect(Self.uids(ChatSwipe.readTargets(.readUpToHere, at: older[2].id, in: older)) == ["1", "3"],
                "newer email 4 stays unread")
    }

    // MARK: - 2. The Unread line

    @Test("After Unread from here the line marks the emails it made unread and any still unread")
    func unreadLineAfterUnread() {
        let ids = Self.thread.map(\.id)
        let targets = ChatSwipe.readTargets(.unreadFromHere, at: ids[2], in: Self.thread)
        #expect(ChatSwipe.unreadIds(after: .unreadFromHere, targets: targets, items: Self.thread)
                == [ids[2], ids[3], ids[4]])
    }

    @Test("After Read up to here the line leaves the emails it read")
    func unreadLineAfterRead() {
        let ids = Self.thread.map(\.id)
        let targets = ChatSwipe.readTargets(.readUpToHere, at: ids[3], in: Self.thread)
        #expect(ChatSwipe.unreadIds(after: .readUpToHere, targets: targets, items: Self.thread).isEmpty)
    }

    // MARK: - 3. Whole-chat actions

    // The emails a whole-chat action takes are pinned by their effect in
    // `MessageDetailThreadActionTests` (several folders, one Undo).

    // MARK: - 4. The inbox row

    @Test("Read on a collapsed chat reads every email only with the chat view on")
    func inboxRead() {
        let ids = ["a", "b"]
        #expect(ChatSwipe.inboxReadIds(rowIsRead: false, memberIds: ids, collapsedThread: true, chatActive: true) == ids)
        #expect(ChatSwipe.inboxReadIds(rowIsRead: true, memberIds: ids, collapsedThread: true, chatActive: true) == nil,
                "Unread is the copies' rule (`inboxToggleIds`)")
        #expect(ChatSwipe.inboxReadIds(rowIsRead: false, memberIds: ids, collapsedThread: false, chatActive: true) == nil)
        #expect(ChatSwipe.inboxReadIds(rowIsRead: false, memberIds: ids, collapsedThread: true, chatActive: false) == nil)
    }

    // MARK: - 5. Letting go

    private static let reveal: CGFloat = 2 * ChatViewLayout.swipeButtonWidth
    private static let width: CGFloat = 400

    private static func settle(_ offset: CGFloat, velocity: CGFloat = 0, sign: CGFloat = -1,
                               allowsFull: Bool = true, finished: Bool = true) -> ChatSwipe.Settle {
        ChatSwipe.settle(offset: offset, velocity: velocity, sign: sign, revealWidth: reveal,
                         width: width, allowsFull: allowsFull, finished: finished)
    }

    @Test("A let-go swipe opens past half its buttons, closes short of that, and runs the edge button past the full-swipe line")
    func settleByDistance() {
        let half = Self.reveal / 2
        let full = Self.width * ChatViewLayout.swipeFullFraction
        #expect(Self.settle(-(half - 1)) == .closed)
        #expect(Self.settle(-(half + 1)) == .open)
        #expect(Self.settle(-(full - 1)) == .open)
        #expect(Self.settle(-(full + 1)) == .full)
        #expect(Self.settle(-(full + 1), allowsFull: false) == .open, "with no full swipe (a chat with no Inbox copy) it only opens")
        #expect(Self.settle(full + 1, sign: 1) == .full, "a right swipe opens the other way")
        #expect(Self.settle(full + 1) == .closed, "the wrong way never opens")
    }

    @Test("A flick opens or closes whatever the distance")
    func settleByFlick() {
        let flick = ChatViewLayout.swipeFlickVelocity + 1
        #expect(Self.settle(-1, velocity: -flick) == .open)
        #expect(Self.settle(-Self.reveal, velocity: flick) == .closed)
        #expect(Self.settle(-1, velocity: -(flick - 2)) == .closed)
        #expect(Self.settle(0, velocity: -flick) == .closed, "no distance, nothing to open")
    }

    @Test("A drag the system cancels or fails closes and runs nothing, however far it went")
    func interruptedDragRunsNothing() {
        let full = Self.width * ChatViewLayout.swipeFullFraction
        let flick = ChatViewLayout.swipeFlickVelocity + 1
        #expect(Self.settle(-(full + 1)) == .full, "control: the same drag, finished, runs the edge button")
        #expect(Self.settle(-(full + 1), finished: false) == .closed)
        #expect(Self.settle(-Self.reveal, finished: false) == .closed, "nor does it stay open")
        #expect(Self.settle(-1, velocity: -flick, finished: false) == .closed)

        #expect(ChatHorizontalPan.finished(.ended) == true)
        #expect(ChatHorizontalPan.finished(.cancelled) == false)
        #expect(ChatHorizontalPan.finished(.failed) == false)
        for moving in [UIGestureRecognizer.State.possible, .began, .changed] {
            #expect(ChatHorizontalPan.finished(moving) == nil, "still moving")
        }
    }

    @Test("A drag stays between closed and fully open")
    func clamp() {
        #expect(ChatSwipe.clamp(-1000, sign: -1, revealWidth: Self.reveal, width: Self.width, allowsFull: true) == -Self.width)
        #expect(ChatSwipe.clamp(-1000, sign: -1, revealWidth: Self.reveal, width: Self.width, allowsFull: false) == -Self.reveal)
        #expect(ChatSwipe.clamp(50, sign: -1, revealWidth: Self.reveal, width: Self.width, allowsFull: true) == 0)
        #expect(ChatSwipe.clamp(-40, sign: -1, revealWidth: Self.reveal, width: Self.width, allowsFull: true) == -40)
        #expect(ChatSwipe.clamp(40, sign: 1, revealWidth: Self.reveal, width: Self.width, allowsFull: false) == 40)
        // A right swipe with a full swipe (a bubble's) runs on to the width, past the buttons.
        #expect(ChatSwipe.clamp(1000, sign: 1, revealWidth: Self.reveal, width: Self.width, allowsFull: true) == Self.width)
    }

    @Test("The full-swipe hint shows exactly while a finished let-go would run the edge button, at any speed, both ways")
    func fullSwipeHintMatchesTheLetGo() {
        let full = Self.width * ChatViewLayout.swipeFullFraction
        let flick = ChatViewLayout.swipeFlickVelocity + 1
        #expect(!ChatSwipe.isPastFull(offset: -full, sign: -1, width: Self.width, allowsFull: true), "at the point: not yet")
        #expect(ChatSwipe.isPastFull(offset: -(full + 1), sign: -1, width: Self.width, allowsFull: true))
        #expect(ChatSwipe.isPastFull(offset: full + 1, sign: 1, width: Self.width, allowsFull: true), "a right swipe the other way")
        #expect(!ChatSwipe.isPastFull(offset: full + 1, sign: -1, width: Self.width, allowsFull: true), "the wrong way never")
        #expect(!ChatSwipe.isPastFull(offset: -Self.width, sign: -1, width: Self.width, allowsFull: false), "no full swipe, no hint")
        #expect(!ChatSwipe.isPastFull(offset: -1, sign: -1, width: 0, allowsFull: true), "before the width is known, no hint")
        for sign in [CGFloat(-1), 1] {
            for allowsFull in [true, false] {
                for step in 0...40 {
                    let offset = sign * Self.width * CGFloat(step) / 40
                    for velocity in [-flick, 0, flick] {
                        let runs = ChatSwipe.settle(offset: offset, velocity: velocity, sign: sign, revealWidth: Self.reveal,
                                                    width: Self.width, allowsFull: allowsFull, finished: true) == .full
                        #expect(ChatSwipe.isPastFull(offset: offset, sign: sign, width: Self.width, allowsFull: allowsFull) == runs,
                                "offset \(offset), sign \(sign), velocity \(velocity), allowsFull \(allowsFull)")
                    }
                }
            }
        }
    }

    /// A pan whose event the test sets: the chat's own recognizer type, as the swipe receives it.
    private final class DeliveredPan: ChatRestingPan {
        var event: UIGestureRecognizer.State = .possible
        var travel: CGFloat = 0
        var speed: CGFloat = 0
        override var state: UIGestureRecognizer.State {
            get { event }
            set { event = newValue }
        }
        override func translation(in view: UIView?) -> CGPoint { CGPoint(x: travel, y: 7) }
        override func velocity(in view: UIView?) -> CGPoint { CGPoint(x: speed, y: 9) }
    }

    @Test("A pan's events move the reveal by the drag's travel since it began, and its let-go settles it")
    func deliveredPanMovesTheReveal() {
        let pan = DeliveredPan()
        var drag = ChatSwipeDrag()
        var settled: [ChatSwipe.Settle] = []
        func send(_ state: UIGestureRecognizer.State, travel: CGFloat = 0, speed: CGFloat = 0) {
            pan.event = state
            pan.travel = travel
            pan.speed = speed
            ChatHorizontalPan.deliver(pan, changed: {
                drag.moved($0, sign: -1, revealWidth: Self.reveal, width: Self.width, allowsFull: true)
            }, ended: {
                settled.append(drag.letGo(velocity: $0, finished: $1, sign: -1, revealWidth: Self.reveal,
                                          width: Self.width, allowsFull: true))
            })
        }

        send(.possible, travel: -50)
        #expect(drag.offset == 0 && settled.isEmpty, "not a drag yet")
        send(.began, travel: -10)
        #expect(drag.offset == -10)
        send(.changed, travel: -Self.reveal * 0.75)
        #expect(drag.offset == -Self.reveal * 0.75, "the travel since the drag began, not added up")
        send(.ended, speed: 0)
        #expect(settled == [.open], "past half the buttons, let go: open")

        drag.offset = -Self.reveal  // the reveal springs open
        send(.began, travel: 5)
        #expect(drag.offset == -Self.reveal + 5, "the next drag starts where the reveal sits")
        send(.changed, travel: Self.reveal * 2)
        #expect(drag.offset == 0, "dragged shut, never past closed")
        send(.changed, travel: -Self.width)
        #expect(drag.offset == -Self.width, "back past the full-swipe line")
        send(.cancelled, speed: -(ChatViewLayout.swipeFlickVelocity + 1))
        #expect(settled.last == .closed, "the system cancelled it: closed, however far it went")

        drag.offset = 0
        send(.began, travel: -1)
        send(.changed, travel: -Self.width)
        #expect(drag.offset == -Self.width)
        send(.ended, speed: -10)
        #expect(settled.last == .full, "past the full-swipe line: the edge button runs")
        #expect(settled.count == 3, "one settle per let-go")
    }

    // ios#1235: UIKit's pan reports at its end the speed of the finger's last move, however long
    // the finger then held still, so a quick, short swipe held before the lift still flicked open
    // (measured in `ChatSwipeUITests`).
    @Test("A swipe held still before the lift lets go at rest: it settles by its distance; lifted with its move it still flicks")
    func heldSwipeLetsGoAtRest() {
        let flick = -(ChatViewLayout.swipeFlickVelocity * 2)
        let short = -Self.reveal / 4
        /// The settle of a short drag at `flick` speed whose finger lifted `rested` seconds after its
        /// last move; and the card's close for the same let-go (`ChatCardSwipe.closes`).
        func letGo(rested: TimeInterval, travel: CGFloat = short, speed: CGFloat = flick) -> (ChatSwipe.Settle?, Bool?) {
            let pan = DeliveredPan()
            var drag = ChatSwipeDrag()
            var settle: ChatSwipe.Settle?
            var closes: Bool?
            pan.event = .changed
            pan.travel = travel
            pan.moved(at: 10)
            ChatHorizontalPan.deliver(pan, changed: {
                drag.moved($0, sign: -1, revealWidth: Self.reveal, width: Self.width, allowsFull: true)
            }, ended: { _, _ in })
            pan.lifted(at: 10 + rested)
            pan.event = .ended
            pan.speed = speed
            ChatHorizontalPan.deliver(pan, changed: { _ in }, ended: { velocity, finished in
                settle = drag.letGo(velocity: velocity, finished: finished, sign: -1, revealWidth: Self.reveal,
                                    width: Self.width, allowsFull: true)
                closes = ChatCardSwipe.closes(travel: travel, velocity: velocity, finished: finished)
            })
            return (settle, closes)
        }
        #expect(abs(short) < ChatViewLayout.cardSwipeCloseDistance, "control: too short to close the card by distance")
        let lifted = letGo(rested: 0)
        #expect(lifted.0 == .open && lifted.1 == true, "lifted with its move, the short drag is a flick: it opens, and the card closes")
        let soon = letGo(rested: ChatViewLayout.flickRest.nextDown)
        #expect(soon.0 == .open, "lifted just short of the rest, still a flick")
        let held = letGo(rested: 0.5)
        #expect(held.0 == .closed, "held still half a second, it settles by its distance: closed")
        #expect(held.1 == false, "and the card stays")
        let heldFar = letGo(rested: 0.5, travel: -Self.reveal * 0.75)
        #expect(heldFar.0 == .open, "held past half the buttons, it still opens by its distance")
        // Shutting an open reveal: a quick drag back held still does not flick it shut.
        let pan = DeliveredPan()
        var drag = ChatSwipeDrag()
        var settles: [ChatSwipe.Settle] = []
        for rested in [0.0, 0.5] {
            drag.offset = -Self.reveal
            pan.reset()
            pan.event = .changed
            pan.travel = Self.reveal / 4
            pan.moved(at: 20)
            ChatHorizontalPan.deliver(pan, changed: {
                drag.moved($0, sign: -1, revealWidth: Self.reveal, width: Self.width, allowsFull: true)
            }, ended: { _, _ in })
            pan.lifted(at: 20 + rested)
            pan.event = .ended
            pan.speed = -flick
            ChatHorizontalPan.deliver(pan, changed: { _ in }, ended: {
                settles.append(drag.letGo(velocity: $0, finished: $1, sign: -1, revealWidth: Self.reveal,
                                          width: Self.width, allowsFull: true))
            })
        }
        #expect(settles == [.closed, .open], "a quick drag back flicks it shut when lifted at once, and leaves it open when held")
    }

    // MARK: - 6. Wiring

    private static func source(_ path: String) throws -> String {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let text = try String(contentsOf: projectRoot.appendingPathComponent(path), encoding: .utf8)
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func body(of signature: String, in text: String) throws -> String {
        let start = try #require(text.range(of: signature))
        let end = try #require(text[start.upperBound...].range(of: " private "))
        return String(text[start.upperBound..<end.lowerBound])
    }

    @Test("The reveal settles with whether the recognizer finished the drag")
    func interruptedDragWiring() throws {
        let text = try Self.source("TabMail/Views/Chat/ChatSwipe.swift")
        let ended = try Self.body(of: "private func ended(_ velocity: CGFloat, finished: Bool) {", in: text)
        #expect(ended.contains("switch drag.letGo(velocity: velocity, finished: finished, sign: sign, revealWidth: revealWidth, width: width, allowsFull: allowsFullSwipe) {"))
        let changed = try Self.body(of: "private func changed(_ translation: CGFloat) {", in: text)
        #expect(changed.contains("drag.moved(translation, sign: sign, revealWidth: revealWidth, width: width, allowsFull: allowsFullSwipe)"))
        #expect(text.contains(".gesture(ChatHorizontalPan( holdId: id, shouldBegin: { velocityX, atEdge in"),
                "the pan holds the freeze under its reveal's id, the one the reveal releases when its view leaves")
        #expect(text.contains("startsAtScreenEdge: atEdge) }, changed: changed, ended: ended))"),
                "the reveal hands the pan its drag")
        #expect(text.contains("func handleUIGestureRecognizerAction(_ recognizer: Recognizer, context: Context) { Self.handle(recognizer, holding: holdId, changed: changed, ended: ended) }"),
                "every recognizer event goes through `handle` (the freeze, ChatSwipeFreezeTests) and `deliver`")
        #expect(text.contains(".onDisappear { ChatSwipeHold.shared.releaseNow(id) open.left(id) }"),
                "a reveal torn down mid-drag lets go of the id it held")
    }

    @Test("Only a reveal being dragged or open reports its frame, and the open one keeps it current")
    func frameReportWiring() throws {
        let text = try Self.source("TabMail/Views/Chat/ChatSwipe.swift")
        #expect(text.contains("private var inPlay: Bool { drag.offset != 0 || open.id == id }"),
                "in play: dragged, or the open one")
        #expect(text.contains("let inPlay = inPlay content .offset(x: drag.offset)"),
                "read in the body, where the transform captures it")
        #expect(text.contains(".onGeometryChange(for: CGRect?.self) { inPlay ? $0.frame(in: .named(ChatSwipeOpen.space)) : nil } action: { let reported = $0 ?? .null"),
                "a reveal at rest reports nothing; one in play reports its frame")
        #expect(text.contains("#endif frame = reported open.moved(id, frame: reported, buttons: buttonsFrame) }"),
                "the reported frame is the one the let-go opens with and the open one follows")
        #expect(text.contains("if $0 != nil, drag.offset == 0, open.id != id { Self.idleFrameReportsForTesting += 1 }"),
                "the test seam counts a frame from a reveal at rest, read from its state, not from the gate")
        #expect(Self.count("$0.frame(in: .named(ChatSwipeOpen.space)) }", in: text) == 0,
                "no other observer reports a reveal's frame unconditionally")
        let ended = try Self.body(of: "private func ended(_ velocity: CGFloat, finished: Bool) {", in: text)
        #expect(ended.contains("case .open: open.open(id, frame: frame, buttons: buttonsFrame)"))
    }

    @Test("Past the full-swipe point the edge button's icon grows and a haptic marks the crossing; a full swipe's run has its own haptic; labels stay on one line")
    func fullSwipeFeelWiring() throws {
        let text = try Self.source("TabMail/Views/Chat/ChatSwipe.swift")
        #expect(text.contains("private var isPastFull: Bool { ChatSwipe.isPastFull(offset: drag.offset, sign: sign, width: width, allowsFull: allowsFullSwipe) }"),
                "the hint reads the same rule as the let-go")
        #expect(text.contains(".sensoryFeedback(.impact(weight: .medium), trigger: isPastFull) { _, past in past }"),
                "one haptic as the drag crosses into the full swipe, none on the way back")
        #expect(text.contains(".sensoryFeedback(.success, trigger: fullSwipes)"))
        let ended = try Self.body(of: "private func ended(_ velocity: CGFloat, finished: Bool) {", in: text)
        #expect(ended.contains("case .full: close() fullSwipes += 1 edgeButton?.action()"), "the run's haptic goes with the full swipe only")
        #expect(Self.count("fullSwipes += 1", in: text) == 1)
        #expect(text.contains(".scaleEffect(button.id == edgeButton?.id && isPastFull ? ChatViewLayout.swipeFullIconScale : 1) .animation(Self.iconSpring, value: isPastFull)"),
                "only the edge button's icon grows, only past the point, on the icon's spring")
        #expect(text.contains("HStack(alignment: .top, spacing: 0) { ForEach(buttons) { button in buttonView(button) } }"),
                "the round buttons sit in one row")
        #expect(text.contains("nonisolated static let iconRoom = ChatViewLayout.swipeCircleSize * (iconPeakScale - 1) / 2"),
                "the room is sized from the spring's peak, not its target")
        #expect(text.contains("private static let iconSpring = Animation.spring(response: ChatViewLayout.swipeFullIconSpringResponse, dampingFraction: ChatViewLayout.swipeFullIconSpringDamping)"),
                "the icon's spring comes from the config")
        #expect(Self.count(".animation(Self.iconSpring, value: isPastFull)", in: text) == 2,
                "the icon grows, and its label fades, on that spring")
        #expect(text.contains(".frame(width: ChatViewLayout.swipeCircleSize, height: ChatViewLayout.swipeCircleSize) .background(button.tint, in: Circle())"),
                "the round button is the circle the scale is of")
        #expect(text.contains(".opacity(button.id == edgeButton?.id && isPastFull ? 0 : 1) .animation(Self.iconSpring, value: isPastFull)"),
                "past the point only the edge button's label fades, on the icon's spring, as the grown icon reaches over it")
        #expect(text.contains("} .frame(width: ChatViewLayout.swipeButtonWidth) } .buttonStyle(.plain)"),
                "each button's column is the width the grown icon must fit")
        #expect(text.contains(".padding(.vertical, Self.iconRoom) .frame(width: abs(drag.offset), alignment: edge == .trailing ? .leading : .trailing) .clipped()"),
                "the clip leaves room for the grown icon above and below, never flattening it")
        #expect(text.contains("$0.frame(in: .named(ChatSwipeOpen.space)).insetBy(dx: 0, dy: Self.iconRoom) } action: { buttonsFrame = $0"),
                "the open reveal owns its buttons' frame for taps, never that room")
        #expect(text.contains(".lineLimit(1) .minimumScaleFactor(ChatViewLayout.swipeLabelMinScale)"), "a label never wraps")
        #expect(!text.contains(".lineLimit(2)"))
        #expect(ChatViewLayout.swipeFullIconScale > 1)
        #expect(ChatViewLayout.swipeFullIconSpringDamping > 0 && ChatViewLayout.swipeFullIconSpringDamping < 1,
                "the icon pops a little as it grows")
        #expect(ChatViewLayout.swipeLabelMinScale > 0 && ChatViewLayout.swipeLabelMinScale < 1)
    }

    @Test("At its spring's peak the grown edge icon fits its button's width and the room the clip leaves above and below")
    func grownIconFitsAtItsPeak() {
        let target = ChatViewLayout.swipeFullIconScale
        let peak = ChatSwipeReveal.iconPeakScale
        #expect(peak > target, "control: the under-damped spring overshoots its target")
        // The oracle: step SwiftUI's spring (natural frequency 2 pi / response, damping ratio =
        // dampingFraction) from rest at scale 1 toward the target and keep its largest scale.
        let simulated = Self.simulatedSpringPeak(from: 1, to: Double(target))
        #expect(abs(Double(peak) - simulated) < 0.001)
        #expect(ChatViewLayout.swipeCircleSize * peak <= ChatViewLayout.swipeButtonWidth,
                "the grown icon stays inside its own button's width, clear of the button beside it")
        let simulatedReach = ChatViewLayout.swipeCircleSize * (CGFloat(simulated) - 1) / 2
        #expect(simulatedReach <= ChatSwipeReveal.iconRoom + 0.01,
                "the clip never flattens the icon at its peak")
    }

    /// The largest value an under-damped spring reaches from rest at `start` toward `target`, by
    /// semi-implicit Euler steps of x'' = -w^2 (x - target) - 2 d w x' over two responses.
    private static func simulatedSpringPeak(from start: Double, to target: Double) -> Double {
        let omega = 2 * Double.pi / ChatViewLayout.swipeFullIconSpringResponse
        let damping = Double(ChatViewLayout.swipeFullIconSpringDamping)
        let step = 1e-5
        var position = start
        var velocity = 0.0
        var largest = start
        for _ in 0..<Int(2 * ChatViewLayout.swipeFullIconSpringResponse / step) {
            velocity += (-omega * omega * (position - target) - 2 * damping * omega * velocity) * step
            position += velocity * step
            largest = max(largest, position)
        }
        return largest
    }

    private static func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    @Test("The chat slides left for Trash then Archive, with a full swipe, acting on the whole chat; with no Inbox copy, Trash only and no full swipe")
    func chatSwipeWiring() throws {
        let text = try Self.source("TabMail/Views/Chat/ChatThreadView.swift")
        #expect(text.contains("let offersArchive = viewModel.chatHasInboxCopy"))
        #expect(text.contains("id: Self.chatSwipeId, edge: .trailing, buttons: chatSwipeButtons(offersArchive: offersArchive), allowsFullSwipe: offersArchive, open: swipeOpen))"),
                "the full swipe runs only while Archive is at the edge")
        #expect(text.contains("actions: bubbleSwipeButtons(item, thread: thread) + chatSwipeButtons(offersArchive: offersArchive).map { button in ChatSwipeButton(title: \"\\(button.title) chat\", systemImage: button.systemImage, tint: button.tint, action: button.action) },"),
                "VoiceOver's actions are the swipe's buttons, on the bubble")
        // On the bubble itself, never on the whole row: actions on a view of several elements
        // reorder what VoiceOver reads in it (the bubble came between its own chips).
        let bubble = try Self.source("TabMail/Views/Chat/ChatBubbleView.swift")
        // A prefix: the bubble's own actions may follow (the avatar's "Copy Address", CopyAddressTests).
        #expect(bubble.contains(".accessibilityAddTraits(.isButton) .accessibilityActions { ForEach(actions) { action in Button(action.title, action: action.action) }"))
        #expect(text.contains("allowsFullSwipe: true, open: swipeOpen)) .id(item.id)"), "control: the bubble's row, as the next check reads it")
        #expect(!text.contains("allowsFullSwipe: true, open: swipeOpen)) .accessibilityActions"), "no actions on the whole row")
        let swipe = try Self.source("TabMail/Views/Chat/ChatSwipe.swift")
        #expect(!swipe.contains(".accessibilityActions"), "the reveal names no actions on what it slides")
        let buttons = try Self.body(of: "private func chatSwipeButtons(offersArchive: Bool) -> [ChatSwipeButton] {", in: text)
        // The inbox row's word for a move to Trash.
        let delete = try #require(buttons.range(of: "title: \"Trash\""))
        let archive = try #require(buttons.range(of: "title: \"Archive\""))
        #expect(delete.lowerBound < archive.lowerBound, "Archive sits at the edge, so a full swipe archives")
        #expect(buttons.contains("{ deleteChat() }"))
        #expect(buttons.contains("if offersArchive { buttons.append(ChatSwipeButton(title: \"Archive\", systemImage: \"archivebox\", tint: Theme.archive) { archiveChat() }) }"))
        let archiveBody = try Self.body(of: "private func archiveChat() {", in: text)
        #expect(archiveBody.contains("let moved = viewModel.archiveChat(viewModel.chatRows) if !moved.isEmpty { dismissChat(moved: moved, destinationFolderId: nil) }"))
        let deleteBody = try Self.body(of: "private func deleteChat() {", in: text)
        #expect(deleteBody.contains("let moved = viewModel.deleteChat(viewModel.chatRows) if !moved.isEmpty { dismissChat(moved: moved, destinationFolderId: nil) }"))
        let move = try Self.body(of: "private func moveChat(toFolderPath path: String) {", in: text)
        #expect(move.contains("let moved = viewModel.moveChat(viewModel.chatRows, toFolderPath: path) if !moved.isEmpty {"))
        #expect(move.contains("dismissChat(moved: moved, destinationFolderId: MessageIdentity.folderId(accountId: opened.accountId, folderPath: path))"))
        let dismissal = try Self.body(of: "private func dismissChat(moved: Set<String>, destinationFolderId: String?) {", in: text)
        #expect(dismissal.contains("if moved.contains(viewModel.messageId) { MessageDetailView.hideRowBehind(viewModel.messageId, destinationFolderId: destinationFolderId) }"),
                "the list behind hides the opened row only if it moved")
        #expect(dismissal.contains("dismiss()"))
    }

    @Test("The email screen hides its row in the list behind as it closes; a move names the folder the email went to")
    func emailScreenDismissalWiring() throws {
        let text = try Self.source("TabMail/Views/Message/MessageDetailView+Actions.swift")
        #expect(text.contains("func dismissMessage(destinationFolderId: String?) { Self.hideRowBehind(viewModel.messageId, destinationFolderId: destinationFolderId) dismiss() }"))
        let detail = try Self.source("TabMail/Views/Message/MessageDetailView.swift")
        for (name, folder) in [("private func handleArchive(_ msg: MessageHeader) {", "nil"),
                               ("private func handleDelete(_ msg: MessageHeader) {", "nil"),
                               ("private func handleMove(_ msg: MessageHeader, toFolderPath: String) {",
                                "MessageIdentity.folderId( accountId: msg.accountId, folderPath: toFolderPath)")] {
            let body = try Self.body(of: name, in: detail)
            #expect(body.replacingOccurrences(of: "( destinationFolderId", with: "(destinationFolderId")
                .contains("dismissMessage(destinationFolderId: \(folder))"), "\(name)")
        }
    }

    @Test("A bubble slides right for its read action and Move, and the read action moves the Unread line")
    func bubbleSwipeWiring() throws {
        let text = try Self.source("TabMail/Views/Chat/ChatThreadView.swift")
        #expect(text.contains("id: item.id, edge: .leading, buttons: bubbleSwipeButtons(item, thread: thread), allowsFullSwipe: true, open: swipeOpen))"),
                "a full right swipe runs the bubble's edge button, as a full left swipe archives")
        let buttons = try Self.body(of: "private func bubbleSwipeButtons(_ item: ChatThread.Item, thread: ChatThread) -> [ChatSwipeButton] {", in: text)
        // A right swipe's edge is its first button: the read action, so the full swipe runs it.
        let readButton = try #require(buttons.range(of: "setRead(action, at: item, thread: thread)"))
        let moveButton = try #require(buttons.range(of: "title: \"Move\""))
        #expect(readButton.lowerBound < moveButton.lowerBound, "the read action sits at the edge, Move after it")
        #expect(buttons.contains("let action = ChatSwipe.ReadAction(for: item.header)"))
        #expect(buttons.contains("setRead(action, at: item, thread: thread)"))
        #expect(buttons.contains("title: \"Move\""))
        #expect(buttons.contains("{ guard TutorialCoordinator.shared.admits(.other) else { return } showsMove = true }"))
        // The tutorial's mail actions are off: every chat action asks it first.
        for signature in [
            "private func setRead(_ action: ChatSwipe.ReadAction, at item: ChatThread.Item, thread: ChatThread) {",
            "private func archiveChat() {",
            "private func deleteChat() {",
        ] {
            let body = try Self.body(of: signature, in: text)
            #expect(body.hasPrefix(" guard TutorialCoordinator.shared.admits(.other) else { return }"), "\(signature) asks the tutorial first")
        }
        let read = try Self.body(of: "private func setRead(_ action: ChatSwipe.ReadAction, at item: ChatThread.Item, thread: ChatThread) {", in: text)
        #expect(read.contains("let targets = ChatSwipe.readTargets(action, at: item.id, in: thread.items)"))
        #expect(read.contains("viewModel.setRead(targets, isRead: action.isRead)"))
        #expect(read.contains("unreadAtOpen = ChatSwipe.unreadIds(after: action, targets: targets, items: thread.items)"))
        #expect(text.contains("MoveFolderPicker(accountId: opened.accountId, currentFolderPath: opened.folderPath) { path in moveChat(toFolderPath: path) }"))
        #expect(text.contains("|| showsMove"), "the move sheet pauses the detail like every presentation")
    }

    private static func inboxRow(_ id: String, rfc: String?, isRead: Bool) -> MessageSnapshot {
        var header = MessageHeader(
            messageId: id, subject: "Launch plan", from: "sam@example.com", fromAddress: "sam@example.com",
            to: "me@example.com", date: Date(), snippet: "Note \(id)",
            folderId: MessageIdentity.folderId(accountId: "acc-swipe", folderPath: "INBOX"),
            accountId: "acc-swipe", folderPath: "INBOX", isInInbox: true)
        header.rfc822MessageId = rfc
        header.isRead = isRead
        return MessageSnapshot(from: header)
    }

    /// One email delivered to two of the user's addresses sits in the inbox twice, under one
    /// Message-ID, and the inbox shows it once (one chat, or one thread row). THE PROPERTY: a read or
    /// unread swipe on its row leaves both copies in one read state, each named by its own row;
    /// another email of the group, and a copy already in the new state, are left as they are.
    @Test("A read swipe on an inbox row toggles the email and its copies together, in both directions")
    func inboxToggle() {
        let alias = "<alias@example.com>"
        let readRow = Self.inboxRow("newest", rfc: alias, isRead: true)
        let readCopy = Self.inboxRow("copy", rfc: alias, isRead: true)
        let earlier = Self.inboxRow("earlier", rfc: "<earlier@example.com>", isRead: true)
        let unreadCopy = Self.inboxRow("unread-copy", rfc: alias, isRead: false)
        let unread = ChatSwipe.inboxToggleIds(row: readRow, members: [readRow, readCopy, earlier, unreadCopy])
        let unreadWanted = [readRow.id, readCopy.id]
        #expect(unread == unreadWanted,
                "Unread takes the read copy; the other email and an already unread copy are left")

        let unreadRow = Self.inboxRow("newest", rfc: alias, isRead: false)
        let otherUnread = Self.inboxRow("copy", rfc: alias, isRead: false)
        let readOne = Self.inboxRow("read-copy", rfc: alias, isRead: true)
        let read = ChatSwipe.inboxToggleIds(row: unreadRow, members: [otherUnread, unreadRow, earlier, readOne])
        let readWanted = [unreadRow.id, otherUnread.id]
        #expect(read == readWanted, "Read takes the unread copy, wherever it sits in the group")

        let lone = ChatSwipe.inboxToggleIds(row: readRow, members: [readRow])
        let loneWanted = [readRow.id]
        #expect(lone == loneWanted, "a single email toggles alone")
        let bareRow = Self.inboxRow("bare", rfc: nil, isRead: true)
        let bare = ChatSwipe.inboxToggleIds(
            row: bareRow, members: [bareRow, Self.inboxRow("other", rfc: nil, isRead: true)])
        let bareWanted = [bareRow.id]
        #expect(bare == bareWanted, "rows without a Message-ID are never each other's copies")
        let blankRow = Self.inboxRow("blank", rfc: "", isRead: true)
        let blank = ChatSwipe.inboxToggleIds(
            row: blankRow, members: [blankRow, Self.inboxRow("other", rfc: "", isRead: true)])
        let blankWanted = [blankRow.id]
        #expect(blank == blankWanted)
    }

    @Test("The inbox's Read on a collapsed chat goes through the chat rule")
    func inboxReadWiring() throws {
        let text = try Self.source("TabMail/Views/Inbox/InboxView.swift")
        #expect(text.contains("if let ids = ChatSwipe.inboxReadIds( rowIsRead: snapshot.isRead, memberIds: group.members.map(\\.id), collapsedThread: group.isThread && !isExpanded, chatActive: ChatViewConfig.isActive) { viewModel.markRead(ids, stamp: listStamp) } else { for id in ChatSwipe.inboxToggleIds(row: snapshot, members: group.members) { viewModel.toggleRead(id, stamp: listStamp) } }"))
        #expect(text.contains("Button { for id in ChatSwipe.inboxToggleIds(row: child, members: group.members) { viewModel.toggleRead(id, stamp: listStamp) } } label:"),
                "an expanded thread's row toggles its email's copies too")
        #expect(!text.contains("viewModel.toggleRead(child.id"))
    }

    @Test("A reveal's drag follows the one rule, from what is open and where it starts")
    func revealWiring() throws {
        let text = try Self.source("TabMail/Views/Chat/ChatSwipe.swift")
        #expect(text.contains("shouldBegin: { velocityX, atEdge in ChatSwipe.takesDrag(id: id, openId: open.id, sign: sign, velocityX: velocityX, startsAtScreenEdge: atEdge) },"))
        #expect(text.contains("return abs(velocity.x) > abs(velocity.y) && shouldBegin(velocity.x, startsAtScreenEdge)"),
                "a vertical drag stays the scroll view's")
        #expect(text.contains(".onDisappear { ChatSwipeHold.shared.releaseNow(id) open.left(id) }"),
                "a reveal whose view leaves the chat is no longer open")
        #expect(text.contains("Coordinator(shouldBegin: shouldBegin)") && text.contains("context.coordinator.shouldBegin = shouldBegin"),
                "the pan hands the rule to its coordinator when made and on every update")
        #expect(text.contains("if now != id, drag.offset != 0 { withAnimation(Self.spring) { drag.offset = 0 } }"))
    }

    // SwiftUI keeps a representable's recognizer outside the hosted view tree, so the pan is checked
    // where it is built, and the source shows the representable builds it that way.
    @Test("The swipe's pan asks its coordinator before it starts, so a vertical drag stays the scroll view's")
    func panAsksItsCoordinator() throws {
        var asked: [CGFloat] = []
        let coordinator = ChatHorizontalPan.Coordinator(shouldBegin: { velocity, _ in asked.append(velocity); return true })
        let pan = ChatHorizontalPan.makePan(delegate: coordinator)
        #expect(pan.delegate === coordinator)
        #expect(pan.delegate?.gestureRecognizerShouldBegin?(pan) == false,
                "a drag with no sideways speed does not start the swipe")
        #expect(asked.isEmpty, "a drag that is not sideways never reaches the chat's own check")

        let text = try Self.source("TabMail/Views/Chat/ChatSwipe.swift")
        #expect(text.contains("func makeUIGestureRecognizer(context: Context) -> Recognizer { Self.makePan(delegate: context.coordinator) }"))
    }

    /// A pan whose speed the test sets, as UIKit reports it to the delegate before the pan starts.
    private final class MovingPan: UIPanGestureRecognizer {
        var speed = CGPoint.zero
        override func velocity(in view: UIView?) -> CGPoint { speed }
    }

    // The owner's simulator run (2026-11-24): every chat swipe was dead, both ways, while the inbox's
    // list swipes worked. A UIKit pan takes no scrolls unless told to, so a two-finger trackpad swipe
    // or a scroll wheel never reached the chat's swipes; a drag did (the swipe UI tests).
    @Test("The swipes take a trackpad's two-finger swipe and a scroll wheel, as the inbox's list swipes do")
    func swipesTakeScrolls() {
        let coordinator = ChatHorizontalPan.Coordinator(shouldBegin: { _, _ in true })
        let pan = ChatHorizontalPan.makePan(delegate: coordinator)
        #expect(pan.allowedScrollTypesMask.contains(.continuous), "a trackpad's two-finger swipe")
        #expect(pan.allowedScrollTypesMask.contains(.discrete), "a mouse's scroll wheel")
    }

    @Test("A scroll never starts at the screen's edge, whatever an earlier finger's touch left")
    func scrollNeverStartsAtTheEdge() {
        let coordinator = ChatHorizontalPan.Coordinator(shouldBegin: { _, _ in true })
        let pan = ChatHorizontalPan.makePan(delegate: coordinator)
        // A finger comes down at the screen's left edge: its drag starts there, until it is over.
        let touch = PlacedTouch()
        touch.point = CGPoint(x: 1, y: 300)
        #expect(coordinator.gestureRecognizer(pan, shouldReceive: touch))
        #expect(coordinator.startsAtScreenEdge, "control: that touch is in the back swipe's zone")
        // UIKit resets the pan once the drag (or tap) is over; a scroll after it brings no touch.
        pan.reset()
        #expect(!coordinator.startsAtScreenEdge, "a scroll after it never starts at the edge")
        // A finger's next touch away from the edge, and one at it again, read as before.
        touch.point = CGPoint(x: 200, y: 300)
        #expect(coordinator.gestureRecognizer(pan, shouldReceive: touch))
        #expect(!coordinator.startsAtScreenEdge)
        pan.reset()
        touch.point = CGPoint(x: 1, y: 300)
        #expect(coordinator.gestureRecognizer(pan, shouldReceive: touch))
        #expect(coordinator.startsAtScreenEdge, "a drag from the edge is still the back swipe's")
    }

    @Test("While something is open a scroll elsewhere closes it as a drag does; with nothing open the closer takes no scroll")
    func closerTakesScrollsOnlyWhileOpen() {
        let open = ChatSwipeOpen()
        let closer = ChatSwipeCloser.Coordinator(open: open)
        #expect(closer.pan.allowedScrollTypesMask.isEmpty, "nothing open: no swipe waits for the closer on a scroll")
        open.open("b", frame: CGRect(x: 0, y: 100, width: 300, height: 50), buttons: .zero)
        #expect(closer.pan.allowedScrollTypesMask.contains(.continuous) && closer.pan.allowedScrollTypesMask.contains(.discrete),
                "something open: a trackpad or wheel scroll elsewhere closes it")
        open.close()
        #expect(closer.pan.allowedScrollTypesMask.isEmpty, "nothing open again")
        open.open("b", frame: .zero, buttons: .zero)
        open.left("b")
        #expect(closer.pan.allowedScrollTypesMask.isEmpty, "the open reveal's view left: nothing open")
    }

    @Test("A sideways drag starts the swipe unless the rule declines it; an upright drag never asks")
    func panAdmitsSidewaysMotion() {
        var asked: [CGFloat] = []
        var answer = true
        let coordinator = ChatHorizontalPan.Coordinator(shouldBegin: { velocity, _ in asked.append(velocity); return answer })
        let pan = MovingPan()
        pan.delegate = coordinator

        for given in [true, false] {
            answer = given
            asked.removeAll()
            pan.speed = CGPoint(x: -120, y: 4)
            #expect(pan.delegate?.gestureRecognizerShouldBegin?(pan) == given, "\(given)")
            #expect(asked == [-120], "the rule is asked with the drag's sideways speed")
        }

        answer = true
        asked.removeAll()
        for speed in [CGPoint(x: -4, y: 120), CGPoint(x: -40, y: 40)] {
            pan.speed = speed
            #expect(pan.delegate?.gestureRecognizerShouldBegin?(pan) == false, "not sideways enough: \(speed)")
        }
        #expect(asked.isEmpty, "an upright drag never reaches the rule")
    }

    @Test("A drag starts in the back swipe's zone only within the configured width of the screen's left edge")
    func screenEdgeZone() {
        let width = ChatViewLayout.backSwipeEdgeWidth
        #expect(width > 0)
        #expect(ChatHorizontalPan.Coordinator.startsAtScreenEdge(0))
        #expect(ChatHorizontalPan.Coordinator.startsAtScreenEdge(width))
        #expect(!ChatHorizontalPan.Coordinator.startsAtScreenEdge(width + 1))
    }

    // MARK: - Which pan takes a drag

    @Test("With nothing open, a reveal takes a drag toward its buttons; a bubble leaves the screen's left edge to the back swipe")
    func nothingOpen() {
        // A bubble opens rightward, the whole chat leftward.
        #expect(ChatSwipe.takesDrag(id: "b", openId: nil, sign: 1, velocityX: 300, startsAtScreenEdge: false))
        #expect(!ChatSwipe.takesDrag(id: "b", openId: nil, sign: 1, velocityX: 300, startsAtScreenEdge: true))
        #expect(!ChatSwipe.takesDrag(id: "b", openId: nil, sign: 1, velocityX: -300, startsAtScreenEdge: false))
        #expect(ChatSwipe.takesDrag(id: "chat", openId: nil, sign: -1, velocityX: -300, startsAtScreenEdge: false))
        #expect(!ChatSwipe.takesDrag(id: "chat", openId: nil, sign: -1, velocityX: 300, startsAtScreenEdge: false))
    }

    @Test("While a reveal is open only it takes drags, either way; every other reveal lets them go to the closer")
    func onlyTheOpenRevealTakesDrags() {
        for velocity in [CGFloat(300), -300] {
            for edge in [false, true] {
                #expect(ChatSwipe.takesDrag(id: "b", openId: "b", sign: 1, velocityX: velocity, startsAtScreenEdge: edge))
                #expect(!ChatSwipe.takesDrag(id: "other", openId: "b", sign: 1, velocityX: velocity, startsAtScreenEdge: edge))
                #expect(!ChatSwipe.takesDrag(id: "chat", openId: "b", sign: -1, velocityX: velocity, startsAtScreenEdge: edge))
            }
        }
    }

    @Test("What is open: one reveal, its frame and buttons; it closes, moves with its reveal, and clears when its view leaves")
    func openState() {
        let open = ChatSwipeOpen()
        let row = CGRect(x: 0, y: 100, width: 300, height: 50)
        let strip = CGRect(x: 0, y: 100, width: 80, height: 50)
        #expect(open.id == nil && !open.ownsDrag(.zero) && !open.ownsTap(.zero))
        open.open("b", frame: row, buttons: strip)
        #expect(open.id == "b" && open.ownsDrag(CGPoint(x: 200, y: 120)) && !open.ownsDrag(CGPoint(x: 10, y: 200)))
        #expect(open.ownsTap(CGPoint(x: 10, y: 120)), "its buttons stay tappable")
        #expect(!open.ownsTap(CGPoint(x: 200, y: 120)), "a tap on its own content only closes it")
        open.moved("other", frame: .zero, buttons: .zero)
        #expect(open.ownsDrag(CGPoint(x: 200, y: 120)), "another reveal's move changes nothing")
        open.moved("b", frame: row.offsetBy(dx: 0, dy: 80), buttons: strip.offsetBy(dx: 0, dy: 80))
        #expect(open.ownsDrag(CGPoint(x: 200, y: 200)) && !open.ownsDrag(CGPoint(x: 200, y: 120)), "the open one's frame follows it")
        #expect(open.ownsTap(CGPoint(x: 10, y: 200)))
        open.left("other")
        #expect(open.id == "b", "another view leaving changes nothing")
        open.left("b")
        #expect(open.id == nil && !open.ownsDrag(CGPoint(x: 200, y: 200)), "its view left: nothing is open")
        open.open("b", frame: .zero, buttons: .zero)
        open.close()
        #expect(open.id == nil)
    }

    @Test("Under the header or the reply field nothing is the open reveal's, though its frame runs under them")
    func openRevealOnlyWhereATouchReachesIt() {
        let open = ChatSwipeOpen()
        // The whole chat open: its frame is the scroll view, under the header and the reply field.
        open.open("chat", frame: CGRect(x: 0, y: 0, width: 400, height: 800),
                  buttons: CGRect(x: 240, y: 0, width: 160, height: 800))
        open.reach(top: 120, bottom: 700)
        for y: CGFloat in [10, 119, 700, 790] {
            #expect(!open.ownsDrag(CGPoint(x: 100, y: y)), "the header and the reply field are never the chat's")
            #expect(!open.ownsTap(CGPoint(x: 300, y: y)))
        }
        #expect(open.ownsDrag(CGPoint(x: 100, y: 400)))
        #expect(open.ownsTap(CGPoint(x: 300, y: 400)))
        #expect(!open.ownsTap(CGPoint(x: 100, y: 400)), "a tap on a bubble while the chat is open only closes")
    }

    /// A touch at a set point, as UIKit hands it to `shouldReceive`.
    private final class PlacedTouch: UITouch {
        var point = CGPoint.zero
        var readIn: UIView?
        override func location(in view: UIView?) -> CGPoint { readIn = view; return point }
    }

    @Test("The closer takes a touch only while something is open; a tap only off the open reveal's buttons, read in its anchor")
    func closerTakesOnlyTouchesOutsideTheOpenReveal() async throws {
        let (nav, window) = try await Self.pushedChat()
        defer { window.isHidden = true }
        let open = ChatSwipeOpen()
        let closer = ChatSwipeCloser.Coordinator(open: open)
        let anchor = ChatSwipeCloser.Anchor()
        anchor.coordinator = closer
        try #require(nav.topViewController).view.addSubview(anchor)
        let touch = PlacedTouch()
        touch.point = CGPoint(x: 200, y: 400)
        for recognizer in [closer.pan, closer.tap] as [UIGestureRecognizer] {
            #expect(!closer.gestureRecognizer(recognizer, shouldReceive: touch), "nothing open: the chat works as before")
            #expect(!closer.gestureRecognizerShouldBegin(recognizer))
        }
        open.open("b", frame: CGRect(x: 0, y: 100, width: 300, height: 50), buttons: CGRect(x: 0, y: 100, width: 80, height: 50))
        #expect(closer.gestureRecognizer(closer.tap, shouldReceive: touch), "a touch elsewhere is the closer's")
        #expect(touch.readIn === anchor, "read in the space the frames are measured in")
        #expect(closer.gestureRecognizerShouldBegin(closer.tap))
        touch.point = CGPoint(x: 200, y: 120)
        #expect(closer.gestureRecognizer(closer.tap, shouldReceive: touch), "a tap on its content only closes")
        #expect(closer.gestureRecognizer(closer.pan, shouldReceive: touch), "a drag on it is decided once it moves")
        touch.point = CGPoint(x: 10, y: 120)
        #expect(!closer.gestureRecognizer(closer.tap, shouldReceive: touch), "its buttons stay tappable")
    }

    @Test("A drag off the open reveal closes it whichever way it goes; on the open reveal only a vertical one does")
    func closerTakesEveryDragButTheOpenRevealsOwn() {
        let sideways = CGPoint(x: 300, y: 20)
        let vertical = CGPoint(x: 20, y: -300)
        #expect(ChatSwipeCloser.Coordinator.closes(velocity: sideways, startsOnTheOpenReveal: false))
        #expect(ChatSwipeCloser.Coordinator.closes(velocity: vertical, startsOnTheOpenReveal: false),
                "a vertical drag elsewhere closes it, and the chat scrolls alongside")
        #expect(!ChatSwipeCloser.Coordinator.closes(velocity: sideways, startsOnTheOpenReveal: true),
                "a sideways drag on the open reveal is its own")
        #expect(!ChatSwipeCloser.Coordinator.closes(velocity: CGPoint(x: -300, y: 20), startsOnTheOpenReveal: true))
        #expect(ChatSwipeCloser.Coordinator.closes(velocity: vertical, startsOnTheOpenReveal: true),
                "a vertical drag on the open reveal closes it too")
    }

    // UIKit arbitrates by asking the delegates; the keyboard UI test covers the real touch.
    @Test("The screen's recognizers wait for the closer; a scroll view's pan scrolls alongside its drag; the window's own recognizers, the keyboard-dismiss tap among them, run alongside it")
    func closerBeatsOnlyTheScreensRecognizers() async throws {
        let (nav, window) = try await Self.pushedChat()
        defer { window.isHidden = true }
        let open = ChatSwipeOpen()
        let closer = ChatSwipeCloser.Coordinator(open: open)
        let screen: UIView = try #require(nav.topViewController).view
        let bubble = UIView()
        screen.addSubview(bubble)
        let bubbleTap = UITapGestureRecognizer()
        bubble.addGestureRecognizer(bubbleTap)
        let scroll = UIScrollView()
        screen.addSubview(scroll)
        let contentPop = try #require(nav.interactiveContentPopGestureRecognizer)
        // As `dismissKeyboardOnTap` installs it: a tap on the window itself.
        let windowTap = UITapGestureRecognizer()
        window.addGestureRecognizer(windowTap)
        defer { window.removeGestureRecognizer(windowTap) }
        for recognizer in [closer.pan, closer.tap] as [UIGestureRecognizer] {
            for other in [bubbleTap, contentPop, UIPanGestureRecognizer()] as [UIGestureRecognizer] {
                #expect(closer.gestureRecognizer(recognizer, shouldBeRequiredToFailBy: other), "waits for the closer: \(other)")
                #expect(!closer.gestureRecognizer(recognizer, shouldRecognizeSimultaneouslyWith: other), "\(other)")
            }
            #expect(!closer.gestureRecognizer(recognizer, shouldBeRequiredToFailBy: windowTap), "the keyboard-dismiss tap never waits")
            #expect(closer.gestureRecognizer(recognizer, shouldRecognizeSimultaneouslyWith: windowTap),
                    "a closing tap also drops the keyboard")
        }
        #expect(!closer.gestureRecognizer(closer.pan, shouldBeRequiredToFailBy: scroll.panGestureRecognizer), "the scroll never waits for a closing drag")
        #expect(closer.gestureRecognizer(closer.pan, shouldRecognizeSimultaneouslyWith: scroll.panGestureRecognizer),
                "a vertical drag both closes and scrolls")
        #expect(closer.gestureRecognizer(closer.tap, shouldBeRequiredToFailBy: scroll.panGestureRecognizer))
        #expect(!closer.gestureRecognizer(closer.pan, shouldBeRequiredToFailBy: closer.tap))
        #expect(!closer.gestureRecognizer(closer.tap, shouldBeRequiredToFailBy: closer.pan))
    }

    @Test("The closer installs on the navigation controller's own view, the bar included; the edge back swipe is off only while something is open")
    func closerCoversTheWholeScreen() async throws {
        let (nav, window) = try await Self.pushedChat()
        defer { window.isHidden = true }
        let open = ChatSwipeOpen()
        let closer = ChatSwipeCloser.Coordinator(open: open)
        let anchor = ChatSwipeCloser.Anchor()
        anchor.coordinator = closer
        let edgePop = try #require(nav.interactivePopGestureRecognizer)
        try #require(nav.topViewController).view.addSubview(anchor)
        #expect(closer.pan.view === nav.view && closer.tap.view === nav.view, "on the view that holds the bar and the chat")
        #expect(edgePop.isEnabled, "nothing open: the edge back swipe works")
        open.open("b", frame: .zero, buttons: .zero)
        #expect(!edgePop.isEnabled, "something open: an edge drag only closes it")
        open.close()
        #expect(edgePop.isEnabled, "closed: the next edge drag goes back")
        open.open("b", frame: .zero, buttons: .zero)
        anchor.removeFromSuperview()
        #expect(closer.pan.view == nil && closer.tap.view == nil, "gone with the chat")
        #expect(edgePop.isEnabled, "and the edge back swipe is back on")
    }

    // MARK: - The back swipes wait for the rule

    /// A screen that records when its appearance transition has finished.
    private final class AppearanceProbe: UIViewController {
        private(set) var hasAppeared = false
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            hasAppeared = true
        }
    }

    /// Waits until `screen` has finished appearing. UIKit ends a new window's appearance transition,
    /// and a push's, on a later pass; presenting or pushing before then unbalances the transitions
    /// ("Unbalanced calls to begin/end appearance transitions") and the sheet may never show.
    private static func waitUntilAppeared(_ screen: AppearanceProbe, _ what: String,
                                          sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<500 {
            if screen.hasAppeared { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(screen.hasAppeared, "control: \(what) has appeared", sourceLocation: sourceLocation)
    }

    /// A real navigation controller with a pushed screen, on screen, so its back swipes are live.
    /// `presented`: the pushed chat lives in a second navigation controller presented as a sheet
    /// over the first (search opens chats that way). Each step waits for the one before it to
    /// finish appearing, as a user's taps do.
    private static func pushedChat(presented: Bool = false) async throws -> (nav: UINavigationController, window: UIWindow) {
        let first = AppearanceProbe()
        let root = UINavigationController(rootViewController: first)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = root
        window.makeKeyAndVisible()
        try await waitUntilAppeared(first, "the window's first screen")
        var nav = root
        if presented {
            let sheetFirst = AppearanceProbe()
            nav = UINavigationController(rootViewController: sheetFirst)
            root.present(nav, animated: false)
            try await waitUntilAppeared(sheetFirst, "the presented stack's first screen")
        }
        let chat = AppearanceProbe()
        nav.pushViewController(chat, animated: false)
        try await waitUntilAppeared(chat, "the pushed chat")
        return (nav, window)
    }

    /// The swipe's pan as `ChatSwipeReveal` builds it, kept alive by the returned coordinator (a
    /// recognizer holds its delegate weakly). It is attached to no UIKit view, as SwiftUI may host it.
    private static func pan() -> (UIPanGestureRecognizer, ChatHorizontalPan.Coordinator) {
        let coordinator = ChatHorizontalPan.Coordinator(shouldBegin: { _, _ in true })
        return (ChatHorizontalPan.makePan(delegate: coordinator), coordinator)
    }

    // UIKit arbitrates two recognizers on a touch by asking their delegates these questions; a unit
    // test cannot make a real touch, so it asks them about the real navigation controller's own
    // back-swipe recognizers. A device check covers the gesture itself.
    @Test("Both back swipes wait for a chat drag's decision and never run with it; nothing else changes",
          arguments: [false, true])
    func backSwipesWaitForTheRule(presented: Bool) async throws {
        let (nav, window) = try await Self.pushedChat(presented: presented)
        defer { nav.presentingViewController?.dismiss(animated: false); window.isHidden = true }
        let (pan, coordinator) = Self.pan()
        let contentPop = try #require(nav.interactiveContentPopGestureRecognizer)
        let edgePop = try #require(nav.interactivePopGestureRecognizer)
        if presented {
            #expect(nav.presentingViewController != nil && nav.view.window != nil, "control: the second stack is presented, on screen")
        }
        let popDelegates = (contentPop.delegate, edgePop.delegate)
        for pop in [contentPop, edgePop] {
            #expect(coordinator.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: pop) == false, "\(pop)")
            #expect(coordinator.gestureRecognizer(pan, shouldBeRequiredToFailBy: pop) == true, "\(pop)")
        }
        // The chat's scroll, inside the pushed screen as in the app; a recognizer outside any
        // navigation controller; and one on no view: none waits for the swipe.
        let scroll = UIScrollView()
        try #require(nav.topViewController).view.addSubview(scroll)
        let loose = UIView()
        let looseWindow = UIWindow(windowScene: try #require(window.windowScene))
        looseWindow.addSubview(loose)
        let looseTap = UITapGestureRecognizer()
        loose.addGestureRecognizer(looseTap)
        for other in [scroll.panGestureRecognizer, looseTap, UIPanGestureRecognizer()] {
            #expect(coordinator.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: other) == false,
                    "a swipe runs alone, so a tap never also opens the bubble's card: \(other)")
            #expect(coordinator.gestureRecognizer(pan, shouldBeRequiredToFailBy: other) == false, "never waits for the swipe: \(other)")
        }
        #expect(contentPop.isEnabled && edgePop.isEnabled, "both back swipes stay on")
        #expect(contentPop.delegate === popDelegates.0 && edgePop.delegate === popDelegates.1, "they keep their own delegates")
    }

}
