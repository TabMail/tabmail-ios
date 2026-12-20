/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// `HostedAccessibility.labels(in:)` reads what VoiceOver reads, nothing else: the chat tests judge what a user
/// hears by it, and a label on a view VoiceOver never reaches must not count.
@MainActor
@Suite("Hosted accessibility labels follow VoiceOver")
struct HostedAccessibilityLabelsTests {
    private func element(_ label: String) -> UIView {
        let view = UIView()
        view.isAccessibilityElement = true
        view.accessibilityLabel = label
        return view
    }

    private func container(_ subviews: [UIView]) -> UIView {
        let view = UIView()
        subviews.forEach(view.addSubview)
        return view
    }

    @Test("A labelled view that is not an accessibility element is never read")
    func nonElementLabel() {
        let picture = UIImageView()
        picture.accessibilityLabel = "Sending ·, Summarizing"
        picture.isAccessibilityElement = false
        let root = container([element("Sent"), picture])
        #expect(HostedAccessibility.labels(in: root) == ["Sent"])
    }

    @Test("VoiceOver does not go into an accessibility element")
    func elementChildrenNotRead() {
        let parent = element("You said: Lunch?")
        parent.addSubview(element("Lunch?"))
        #expect(HostedAccessibility.labels(in: container([parent])) == ["You said: Lunch?"])
    }

    @Test("A subtree with accessibilityElementsHidden is skipped")
    func elementsHidden() {
        let hidden = container([element("Sending ·")])
        hidden.accessibilityElementsHidden = true
        #expect(HostedAccessibility.labels(in: container([element("Sent"), hidden])) == ["Sent"])
    }

    @Test("A hidden view's subtree is skipped")
    func isHidden() {
        let hidden = container([element("Sending ·")])
        hidden.isHidden = true
        #expect(HostedAccessibility.labels(in: container([element("Sent"), hidden])) == ["Sent"])
    }

    // 0.01 itself is not a case: UIView keeps alpha as a 32-bit float, so it reads back just under 0.01.
    @Test("A fully transparent view's subtree is skipped; a faint one is read", arguments: [
        (CGFloat(0), false), (CGFloat(0.005), false), (CGFloat(0.02), true), (CGFloat(0.5), true),
    ])
    func transparent(alpha: CGFloat, read: Bool) {
        let faded = container([element("Sending ·")])
        faded.alpha = alpha
        let labels = HostedAccessibility.labels(in: container([element("Sent"), faded]))
        #expect(labels == (read ? ["Sent", "Sending ·"] : ["Sent"]))
    }

    @Test("A visible modal view hides its siblings, not its own subtree")
    func modalHidesSiblings() {
        let modal = container([element("Undo send")])
        modal.accessibilityViewIsModal = true
        #expect(HostedAccessibility.labels(in: container([element("Sent"), modal, element("Later")])) == ["Undo send"])
    }

    @Test("A hidden modal view hides nothing")
    func hiddenModalHidesNothing() {
        let modal = container([element("Undo send")])
        modal.accessibilityViewIsModal = true
        modal.isHidden = true
        #expect(HostedAccessibility.labels(in: container([element("Sent"), modal])) == ["Sent"])
    }

    @Test("A container that lists its accessibility elements is read through them, not its subviews")
    func listedElements() {
        let root = container([element("not listed")])
        let listed = UIAccessibilityElement(accessibilityContainer: root)
        listed.isAccessibilityElement = true
        listed.accessibilityLabel = "listed"
        root.accessibilityElements = [listed]
        #expect(HostedAccessibility.labels(in: root) == ["listed"])
    }

    /// A container that answers VoiceOver through the element-count pair, not an element list.
    private final class CountedContainer: UIView {
        let counted: UIAccessibilityElement
        init(label: String) {
            counted = UIAccessibilityElement(accessibilityContainer: NSObject())
            counted.isAccessibilityElement = true
            counted.accessibilityLabel = label
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func accessibilityElementCount() -> Int { 1 }
        override func accessibilityElement(at index: Int) -> Any? { index == 0 ? counted : nil }
    }

    @Test("A container that answers through the element count is read through it, not its subviews")
    func countedElements() {
        let root = CountedContainer(label: "counted")
        root.addSubview(element("not counted"))
        #expect(HostedAccessibility.labels(in: root) == ["counted"])
    }

    @Test("A listed element that is not a view is skipped when it hides its elements")
    func listedElementHidden() {
        let root = UIView()
        let shown = UIAccessibilityElement(accessibilityContainer: root)
        shown.isAccessibilityElement = true
        shown.accessibilityLabel = "Sent"
        let hidden = UIAccessibilityElement(accessibilityContainer: root)
        hidden.isAccessibilityElement = true
        hidden.accessibilityLabel = "Sending ·"
        hidden.accessibilityElementsHidden = true
        root.accessibilityElements = [shown, hidden]
        #expect(HostedAccessibility.labels(in: root) == ["Sent"])
    }

    @Test("A hosted SwiftUI view: its texts are read, an accessibility-hidden one is not")
    func hostedSwiftUI() async throws {
        try #require(HostedAccessibility.isAvailable)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        defer { window.isHidden = true; window.rootViewController = nil }
        let controller = UIHostingController(rootView: VStack {
            Text("Sent")
            Text("Sending ·").accessibilityHidden(true)
        })
        window.rootViewController = controller
        window.makeKeyAndVisible()
        try await HostedAccessibility.withAutomation {
            var labels: [String] = []
            for _ in 0..<40 {
                labels = HostedAccessibility.labels(in: controller.view)
                if labels.contains("Sent") { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(labels.contains("Sent"))
            #expect(!labels.contains("Sending ·"))
            // Every hosted label VoiceOver reads is one the old walk also found: the new walk only leaves labels out.
            let all = HostedAccessibility.elements(under: controller.view).compactMap { $0.accessibilityLabel }
            #expect(labels.allSatisfy(all.contains))
        }
    }
}
