/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import TipKit
import UIKit

/// Whether anything is presented over the screen a pill stands on, asked of UIKit at the moment the
/// pill would take an agent's compose card (ADR-IOS-030 amendment 2026-12-27, ios#1189, ios#1182).
///
/// UIKit refuses a card presented while something else is on its way over the same screen, and
/// SwiftUI then shows no further sheet or cover until the app starts again. A list of the screen's
/// own sheets misses what its children and UIKit present (a file's preview, a bubble's list, a
/// share sheet, a tip), so the question goes to the screen's controller instead.
///
/// Something there: the card stays in the queue, and a view put into that presentation's container
/// offers the queue again when it leaves its window. It never takes a card itself. A file's preview
/// offers the queue itself as it ends (`AttachmentQuickLook`).
///
/// An open chat asks the same question before it marks a new email read (`isInSight`), and is told by the
/// same view when what was in the way has gone (`goneCount`).
@MainActor @Observable
final class PresentedOverScreen {
    @ObservationIgnored fileprivate(set) weak var anchor: UIView?
    /// Moves when what `isInSight` found over the screen may have gone: ask again. Never moves unless it was asked and
    /// said no.
    fileprivate(set) var goneCount = 0

    /// False while something is over the screen, or the pill is not in its screen yet; each of the two
    /// offers the queue again when it ends. Whether the screen itself shows is its host's word
    /// (`composeHostShown`), not asked here.
    ///
    /// Ask only when a card would open now: the calendar's import page is closed for it.
    func isClear() -> Bool {
        guard let anchor, let screen = Self.controller(of: anchor) else { return false }
        // A file's preview says so itself: UIKit names it only once it really starts to come up.
        guard !AttachmentQuickLook.isShowing else { return false }
        // The first thing over the screen, one that is just closing included; what is over that goes with it.
        guard let over = screen.presentedViewController else { return true }
        ClosingProbe.watch(ICSCalendarImporter.makeWay(over))
        return false
    }

    /// Whether the user can see the screen: nothing is over it but a tip or the calendar's import page, which
    /// both leave it in sight; the page stays, unseen, after its question is done.
    /// It closes nothing. Not in sight: `goneCount` moves when that may have changed.
    func isInSight() -> Bool {
        guard let anchor, let screen = Self.controller(of: anchor) else { return NextFrameOffer.tellLater(self) }
        guard !AttachmentQuickLook.isShowing else { return NextFrameOffer.tellLater(self) }
        var next = screen.presentedViewController
        while let over = next {
            guard over is TipUIPopoverViewController || ICSCalendarImporter.isImportPage(over) else {
                ClosingProbe.watch(over)
                return NextFrameOffer.tellLater(self)
            }
            next = over.presentedViewController
        }
        return true
    }

    private static func controller(of view: UIView) -> UIViewController? {
        var responder: UIResponder? = view
        while let current = responder {
            if let controller = current as? UIViewController { return controller }
            responder = current.next
        }
        return nil
    }

    /// Offers the queue again when the presentation whose container it is in has gone.
    private final class ClosingProbe: UIView {
        static func watch(_ presented: UIViewController) {
            // UIKit has not put it in the window yet, or still names it after it left: the next frame answers.
            guard let container = presented.presentationController?.containerView, container.window != nil else {
                return NextFrameOffer.request()
            }
            guard !container.subviews.contains(where: { $0 is ClosingProbe }) else { return }
            let probe = ClosingProbe()
            probe.isHidden = true
            probe.isUserInteractionEnabled = false
            probe.accessibilityElementsHidden = true
            container.addSubview(probe)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // UIKit still names the presentation in this turn.
            if window == nil { NextFrameOffer.request() }
        }
    }
}

/// Offers the queue again on the next frame, once however often it is asked. SwiftUI drops a change that
/// comes several times within one frame: were the last offer dropped, nobody would ask again.
@MainActor
final class NextFrameOffer {
    private static var isRequested = false
    /// The screens told on the next offer (`PresentedOverScreen.isInSight`). Each is told once and asks again itself.
    private static let waiting = NSHashTable<PresentedOverScreen>.weakObjects()

    /// Always false: the screen is not in sight.
    fileprivate static func tellLater(_ screen: PresentedOverScreen) -> Bool {
        waiting.add(screen)
        return false
    }

    static func request() {
        guard !isRequested else { return }
        isRequested = true
        // The link keeps its target until `offer` ends it.
        CADisplayLink(target: NextFrameOffer(), selector: #selector(offer)).add(to: .main, forMode: .common)
    }

    @objc private func offer(_ link: CADisplayLink) {
        link.invalidate()
        Self.isRequested = false
        AgentToolRouter.shared.offerQueuedCompose()
        let screens = Self.waiting.allObjects
        Self.waiting.removeAllObjects()
        for screen in screens { screen.goneCount += 1 }
    }
}

/// Puts the pill's place in its screen into `presentedOver`. Behind the pill, it draws nothing.
struct PresentedOverScreenAnchor: UIViewRepresentable {
    let presentedOver: PresentedOverScreen

    final class Anchor: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { NextFrameOffer.request() }
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.isUserInteractionEnabled = false
        anchor.accessibilityElementsHidden = true
        presentedOver.anchor = anchor
        return anchor
    }

    func updateUIView(_ anchor: Anchor, context: Context) {
        presentedOver.anchor = anchor
    }
}
