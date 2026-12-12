/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import UIKit

/// The system's back swipes (the screen-edge one, and the whole-screen one) on a screen that hides
/// the system Back to draw its own (`ChatNewThreadView`, whose Back saves first). UIKit refuses
/// both swipes while the system Back is hidden (seen on iOS 26; its documentation does not say so);
/// this gate decides instead, while the screen is on screen: a swipe goes back when `allows()` says so at the moment it starts, and never during a
/// push or pop. Every other question the delegate protocol declares each swipe's own delegate answers, as
/// before, never UIKit's private one (`Gate.ownAnswers`); it is given back its
/// own delegate when the screen leaves the window, so other screens keep UIKit's behaviour.
struct ChatBackSwipeGate: UIViewRepresentable {
    /// Read as a swipe starts, so state the view does not observe is read fresh.
    let allows: @MainActor () -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(allows: allows) }

    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.coordinator = context.coordinator
        return anchor
    }

    func updateUIView(_ anchor: Anchor, context: Context) {
        context.coordinator.allows = allows
    }

    static func dismantleUIView(_ anchor: Anchor, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    /// An empty view that installs the gate on its navigation controller while it is on screen.
    final class Anchor: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let coordinator else { return }
            guard window != nil else {
                coordinator.uninstall()
                return
            }
            var responder: UIResponder? = self
            while let current = responder, !(current is UINavigationController) { responder = current.next }
            guard let nav = responder as? UINavigationController else { return }
            coordinator.install(on: nav)
        }
    }

    @MainActor
    final class Coordinator {
        var allows: @MainActor () -> Bool
        private weak var nav: UINavigationController?
        /// One stand-in per swipe, holding that swipe's own delegate.
        private var gates: [(recognizer: UIGestureRecognizer, gate: Gate)] = []

        init(allows: @escaping @MainActor () -> Bool) {
            self.allows = allows
        }

        func install(on nav: UINavigationController) {
            guard self.nav !== nav else { return }
            uninstall()
            self.nav = nav
            let swipes = [nav.interactivePopGestureRecognizer, nav.interactiveContentPopGestureRecognizer].compactMap { $0 }
            for swipe in swipes {
                // A gate already there (another such screen still in the window) is unwrapped, never
                // chained: whichever screen leaves last gives the swipe its own delegate back.
                let gate = Gate(own: (swipe.delegate as? Gate)?.own ?? swipe.delegate) { [weak self, weak nav] recognizer in
                    guard let self, let nav else { return false }
                    return nav.viewControllers.count > 1 && nav.transitionCoordinator == nil
                        && Self.goesBack(recognizer, in: nav.view) && self.allows()
                }
                swipe.delegate = gate
                gates.append((swipe, gate))
            }
        }

        /// The whole-screen swipe starts on any pan, so it goes back only on a sideways pan toward
        /// the back side, as UIKit's own; the edge swipe's recognizer only starts from its edge. A
        /// recognizer of another kind never goes back.
        static func goesBack(_ recognizer: UIGestureRecognizer, in view: UIView) -> Bool {
            if recognizer is UIScreenEdgePanGestureRecognizer { return true }
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: view)
            let back = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -velocity.x : velocity.x
            return back > 0 && back > abs(velocity.y)
        }

        /// Each swipe gets its own delegate back, unless something else has replaced the gate since.
        func uninstall() {
            for (recognizer, gate) in gates where recognizer.delegate === gate {
                recognizer.delegate = gate.own
            }
            gates = []
            nav = nil
        }
    }

    /// A swipe's delegate while the gate holds it: whether it starts is the gate's; every other
    /// question the delegate protocol declares goes to the swipe's own delegate (`ownAnswers`).
    final class Gate: NSObject, UIGestureRecognizerDelegate {
        /// Held strongly: the recognizer holds its delegate weakly. Read by the runtime's forwarding,
        /// which UIKit only asks on the main thread; never changed after init.
        nonisolated(unsafe) let own: UIGestureRecognizerDelegate?
        private let begins: @MainActor (UIGestureRecognizer) -> Bool

        init(own: UIGestureRecognizerDelegate?, begins: @escaping @MainActor (UIGestureRecognizer) -> Bool) {
            self.own = own
            self.begins = begins
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            MainActor.assumeIsolated { begins(recognizer) }
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || ownAnswers(selector)
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            if ownAnswers(selector) { return own }
            return super.forwardingTarget(for: selector)
        }

        /// Only the questions `UIGestureRecognizerDelegate` declares go to the swipe's own delegate.
        /// UIKit's own delegate also answers a private question, asked before any of these, that
        /// refuses every touch while the system Back is hidden (seen on iOS 26): passed on, it kept
        /// both swipes from ever starting, and the gate was never asked (ios#1891).
        nonisolated private func ownAnswers(_ selector: Selector) -> Bool {
            guard let own, own.responds(to: selector), let declared = Self.declared else { return false }
            return protocol_getMethodDescription(declared, selector, false, true).name != nil
                || protocol_getMethodDescription(declared, selector, true, true).name != nil
        }

        /// The runtime's protocol record: immutable, read on the main thread only, where UIKit asks.
        nonisolated(unsafe) private static let declared = objc_getProtocol("UIGestureRecognizerDelegate")
    }
}
