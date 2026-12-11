/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import UIKit
@testable import TabMail

/// The gate the new email's chat puts on the system back swipes (`ChatBackSwipeGate`, ios#1891),
/// on a real navigation controller in a window: which swipe it lets start, and that the swipes get
/// their own delegate back once no gated screen is left, whatever order the screens come and go in.
@Suite("The new email's chat back-swipe gate", .serialized)
@MainActor
struct ChatBackSwipeGateTests {
    /// A pan whose velocity the test sets.
    final class Pan: UIPanGestureRecognizer {
        var shown: CGPoint = .zero
        override func velocity(in view: UIView?) -> CGPoint { shown }
        static func moving(_ x: CGFloat, _ y: CGFloat) -> Pan {
            let pan = Pan(target: nil, action: nil)
            pan.shown = CGPoint(x: x, y: y)
            return pan
        }
    }

    private static func stack(depth: Int) throws -> (nav: UINavigationController, window: UIWindow) {
        let nav = UINavigationController(rootViewController: UIViewController())
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = nav
        window.makeKeyAndVisible()
        for _ in 1..<depth { nav.pushViewController(UIViewController(), animated: false) }
        return (nav, window)
    }

    private static func swipes(of nav: UINavigationController) -> [UIGestureRecognizer] {
        [nav.interactivePopGestureRecognizer, nav.interactiveContentPopGestureRecognizer].compactMap { $0 }
    }

    enum Order: CaseIterable { case firstLeavesComesBackAndLeavesLast, lastInFirstOut }

    @Test("Two gated screens on one stack: once both have left, each swipe has its own delegate again, in either order", arguments: Order.allCases)
    func swipesGetTheirOwnDelegateBack(order: Order) throws {
        let (nav, window) = try Self.stack(depth: 2)
        defer { window.isHidden = true }
        let swipes = Self.swipes(of: nav)
        #expect(!swipes.isEmpty, "control: the stack has its back swipes")
        let own: [AnyObject?] = swipes.map { $0.delegate }
        #expect(own.allSatisfy { $0 != nil && !($0 is ChatBackSwipeGate.Gate) }, "control: UIKit's own delegates")
        let first = ChatBackSwipeGate.Coordinator(allows: { true })
        let second = ChatBackSwipeGate.Coordinator(allows: { true })
        first.install(on: nav)
        second.install(on: nav)
        #expect(swipes.allSatisfy { $0.delegate is ChatBackSwipeGate.Gate }, "control: gated while the screens are shown")
        switch order {
        case .firstLeavesComesBackAndLeavesLast:
            first.uninstall()
            #expect(swipes.allSatisfy { $0.delegate is ChatBackSwipeGate.Gate }, "one screen left: the other, still shown, keeps its gate")
            first.install(on: nav)
            second.uninstall()
            #expect(swipes.allSatisfy { $0.delegate is ChatBackSwipeGate.Gate }, "the screen that came back keeps its gate")
            first.uninstall()
        case .lastInFirstOut:
            second.uninstall()
            first.uninstall()
        }
        for (swipe, delegate) in zip(swipes, own) {
            #expect(swipe.delegate === delegate, "\(order): the swipe has its own delegate back, not \(String(describing: swipe.delegate))")
        }
    }

    @Test("The gate lets a swipe start only above the stack's root, outside a push or pop, toward the back side, and when the screen allows it")
    func gateAsksDepthTransitionDirectionAndScreen() async throws {
        let (nav, window) = try Self.stack(depth: 1)
        defer { window.isHidden = true }
        // UIKit animates a push only on a stack already on screen: wait for the window's first frame.
        @MainActor func settled() async throws {
            for _ in 0..<300 where nav.topViewController?.viewIfLoaded?.window == nil || nav.transitionCoordinator != nil {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try await settled()
        @MainActor final class Answer { var allows = true }
        let answer = Answer()
        let coordinator = ChatBackSwipeGate.Coordinator(allows: { answer.allows })
        coordinator.install(on: nav)
        defer { coordinator.uninstall() }
        let edge = try #require(nav.interactivePopGestureRecognizer)
        func begins(_ recognizer: UIGestureRecognizer, asking swipe: UIGestureRecognizer) -> Bool {
            (swipe.delegate as? ChatBackSwipeGate.Gate)?.gestureRecognizerShouldBegin(recognizer) == true
        }
        #expect(!begins(edge, asking: edge), "at the stack's root nothing goes back")

        nav.pushViewController(UIViewController(), animated: false)
        try await settled()
        #expect(begins(edge, asking: edge), "above the root the edge swipe goes back")
        answer.allows = false
        #expect(!begins(edge, asking: edge), "the screen says no: the swipe waits")
        answer.allows = true

        let content = try #require(nav.interactiveContentPopGestureRecognizer, "control: iOS 26 has the whole-screen swipe")
        #expect(content is UIPanGestureRecognizer, "control: the real whole-screen swipe is a pan, which goesBack reads")
        #expect(begins(Pan.moving(400, 20), asking: content), "the whole-screen swipe goes back on a pan toward the back side")
        #expect(!begins(Pan.moving(-400, 20), asking: content), "a pan the other way does not")

        nav.pushViewController(UIViewController(), animated: true)
        #expect(nav.transitionCoordinator != nil,
                "control: the push is still running (top on screen: \(nav.viewControllers.first?.viewIfLoaded?.window != nil), depth \(nav.viewControllers.count))")
        #expect(!begins(edge, asking: edge), "no swipe starts during a push")
        for _ in 0..<200 where nav.transitionCoordinator != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(begins(edge, asking: edge), "control: once the push is over the swipe goes back again")
    }

    /// A delegate that answers one question UIKit asks a swipe, so the test sees whether the gate
    /// passes it on.
    final class Recorder: NSObject, UIGestureRecognizerDelegate {
        var calls = 0
        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            calls += 1
            return true
        }
    }

    @Test("Every declared question but whether to start goes to the swipe's own delegate, and the gate claims no answer that delegate lacks")
    func gateForwardsTheOtherQuestions() throws {
        let (nav, window) = try Self.stack(depth: 2)
        defer { window.isHidden = true }
        let swipe = try #require(nav.interactivePopGestureRecognizer)
        let recorder = Recorder()
        swipe.delegate = recorder
        let coordinator = ChatBackSwipeGate.Coordinator(allows: { true })
        coordinator.install(on: nav)
        let gate = try #require(swipe.delegate as? ChatBackSwipeGate.Gate, "control: the gate is installed")
        let simultaneous = #selector(UIGestureRecognizerDelegate.gestureRecognizer(_:shouldRecognizeSimultaneouslyWith:))
        let requireFailure = #selector(UIGestureRecognizerDelegate.gestureRecognizer(_:shouldRequireFailureOf:))
        #expect(gate.responds(to: simultaneous), "it answers what the own delegate answers")
        #expect(!gate.responds(to: requireFailure), "and nothing the own delegate does not")
        let other = UIPanGestureRecognizer(target: nil, action: nil)
        // Asked as UIKit asks: through the delegate protocol, which the gate answers by forwarding.
        let asked: UIGestureRecognizerDelegate = gate
        let answer = asked.gestureRecognizer?(swipe, shouldRecognizeSimultaneouslyWith: other)
        #expect(answer == true && recorder.calls == 1, "the own delegate's answer, asked once: \(String(describing: answer)), \(recorder.calls)")
        coordinator.uninstall()
        #expect(swipe.delegate === recorder, "control: the own delegate is back")
    }

    /// UIKit's own delegate of each swipe answers a private question, asked before any declared one,
    /// that refuses every touch while the system Back is hidden; passed on, it kept the swipes from
    /// ever starting on device (ios#1891). Read on the real delegates UIKit gives the swipes.
    @Test("The gate passes on only what the delegate protocol declares: never UIKit's own private touch check, which refuses while the system Back is hidden (ios#1891)")
    func gateNeverPassesOnUIKitsPrivateQuestion() throws {
        let (nav, window) = try Self.stack(depth: 2)
        defer { window.isHidden = true }
        let swipes = Self.swipes(of: nav)
        let own: [NSObject] = try swipes.map { try #require($0.delegate as? NSObject, "control: UIKit's own delegate") }
        let privateCheck = NSSelectorFromString("_gestureRecognizer:shouldReceiveEvent:")
        let receivesTouch = NSSelectorFromString("gestureRecognizer:shouldReceiveTouch:")
        #expect(own.allSatisfy { $0.responds(to: privateCheck) }, "control: UIKit's own delegates answer the private check")
        #expect(own.allSatisfy { $0.responds(to: receivesTouch) }, "control: and the declared touch question")
        let coordinator = ChatBackSwipeGate.Coordinator(allows: { true })
        coordinator.install(on: nav)
        defer { coordinator.uninstall() }
        for swipe in swipes {
            let gate = try #require(swipe.delegate as? ChatBackSwipeGate.Gate, "control: the gate is installed")
            #expect(!gate.responds(to: privateCheck), "the private check is not passed on")
            #expect(gate.forwardingTarget(for: privateCheck) == nil, "nor forwarded")
            #expect(gate.responds(to: receivesTouch), "the declared touch question still is")
        }
    }

    @Test("A whole-screen pan goes back only sideways toward the back side, mirrored right to left; the edge swipe always does; another recognizer never does")
    func goesBackReadsTheDirection() {
        let leftToRight = UIView()
        leftToRight.semanticContentAttribute = .forceLeftToRight
        let rightToLeft = UIView()
        rightToLeft.semanticContentAttribute = .forceRightToLeft
        let goesBack = ChatBackSwipeGate.Coordinator.goesBack
        #expect(goesBack(Pan.moving(300, 10), leftToRight))
        #expect(!goesBack(Pan.moving(-300, 10), leftToRight))
        #expect(!goesBack(Pan.moving(10, 300), leftToRight), "mostly vertical")
        #expect(!goesBack(Pan.moving(200, 200), leftToRight), "as much vertical as sideways")
        #expect(!goesBack(Pan.moving(0, 0), leftToRight), "no movement")
        #expect(goesBack(Pan.moving(-300, 10), rightToLeft), "right to left, back is leftward")
        #expect(!goesBack(Pan.moving(300, 10), rightToLeft))
        #expect(goesBack(UIScreenEdgePanGestureRecognizer(target: nil, action: nil), leftToRight))
        #expect(!goesBack(UITapGestureRecognizer(target: nil, action: nil), leftToRight), "another kind fails closed")
    }
}
