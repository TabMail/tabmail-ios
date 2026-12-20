/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The Action Rules page, hosted for real in a navigation stack and scrolled the way a finger
/// would. At each stop the bar's title is checked against an oracle the test builds from the
/// list itself: each section's extent from the collection view's own layout, and the visible band
/// from the navigation bar's bottom to the window's bottom safe area. A section scrolled up under
/// the translucent bar does not count for the part the bar hides (#1793).
@Suite("Action Rules section title, hosted", .serialized, .processGlobalState)
@MainActor
struct ActionRulesSectionTitleHostedTests {
    /// The bar's titles, by section: the settings area first, then the four rule sections in order.
    private static let titles = ["Action Classification", "Emails to Delete", "Emails to Archive", "Emails to Reply", "Emails to Mark as None"]
    /// A stop is checked only when its winner leads the runner-up by this much, so the check never
    /// rests on a few points of layout rounding.
    private static let margin: CGFloat = 40
    /// The height the band's top was pushed down by when it added the list's top safe area to a
    /// frame that already starts below the bar, measured hosted (frame 116, top inset 116).
    private static let measuredDoubleCount: CGFloat = 116
    /// The sweep's step: small enough that each section boundary crosses a stop where a band that
    /// much lower names another section by the margin (a lead between `margin` and the double
    /// count less `margin`).
    private static let sweepStep: CGFloat = 20

    @Test("The bar names the section that fills the visible list, not one hidden under the bar")
    func titleFollowsTheVisibleBand() async throws {
        #expect(HostedAccessibility.isAvailable, "control: the test can read the hosted page")
        try await HostedAccessibility.withAutomation { try await body() }
    }

    private func body() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: NavigationStack { ActionRulesView() })
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let list = try #require(try await Self.waitFor(within: .seconds(5)) { Self.collectionView(in: controller.view) },
                                "control: the page has its list")
        let bar = try #require(Self.navigationBars(in: window).first { !$0.isHidden && $0.bounds.height > 0 },
                               "control: the page has its navigation bar")
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await Self.waitFor(within: .seconds(3)) { Self.shownTitle(in: window, bar: bar) == Self.titles[0] ? true : nil } != nil,
                "control: at rest the bar reads \(Self.titles[0]): \(Self.shownTitle(in: window, bar: bar) ?? "none")")

        let sections = list.numberOfSections
        // The four rule sections come last, before the reset button's section.
        #expect(sections >= 6, "control: settings, four rule sections and reset: \(sections)")
        let firstRule = sections - 5
        let scrollable = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
        #expect(scrollable > 300, "control: the page scrolls: \(scrollable)")

        var checked = 0
        var oldBandDiffers = 0
        var loweredDiffers = 0
        var offset = -list.adjustedContentInset.top
        while offset <= scrollable {
            list.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            try await Task.sleep(for: .milliseconds(200))
            let band = (top: bar.convert(bar.bounds, to: nil).maxY, bottom: window.bounds.height - window.safeAreaInsets.bottom)
            // Visible points per title index, from the layout's own frames.
            // `counted` is the same sum over the band the page used before #1793: as tall as the
            // visible list, but counted from the window's top, so rows under the bar counted.
            var visible = [CGFloat](repeating: 0, count: Self.titles.count)
            var counted = [CGFloat](repeating: 0, count: Self.titles.count)
            // `lowered` is the band that also added the list's top safe area (the double count).
            var lowered = [CGFloat](repeating: 0, count: Self.titles.count)
            for section in 0..<(sections - 1) {
                let index = section < firstRule ? 0 : section - firstRule + 1
                guard index < Self.titles.count, let extent = Self.extent(of: section, in: list) else { continue }
                visible[index] += max(0, min(extent.maxY, band.bottom) - max(extent.minY, band.top))
                counted[index] += max(0, min(extent.maxY, band.bottom - band.top) - max(extent.minY, 0))
                lowered[index] += max(0, min(extent.maxY, band.bottom) - max(extent.minY, band.top + Self.measuredDoubleCount))
            }
            let ranked = visible.enumerated().sorted { $0.element > $1.element }
            if ranked[0].element - ranked[1].element >= Self.margin {
                let want = Self.titles[ranked[0].offset]
                let shown = try await Self.waitFor(within: .seconds(1)) {
                    Self.shownTitle(in: window, bar: bar) == want ? want : nil
                }
                #expect(shown == want, "at offset \(Int(offset)) the bar reads \(Self.shownTitle(in: window, bar: bar) ?? "none"), expected \(want); visible \(visible.map { Int($0) }) old band \(counted.map { Int($0) })")
                checked += 1
                // A stop where the old band names another section by the same margin.
                let old = counted.enumerated().sorted { $0.element > $1.element }
                if old[0].offset != ranked[0].offset, old[0].element - old[1].element >= Self.margin {
                    oldBandDiffers += 1
                }
                // A stop where the double-counted band names another section by the same margin.
                let low = lowered.enumerated().sorted { $0.element > $1.element }
                if low[0].offset != ranked[0].offset, low[0].element - low[1].element >= Self.margin {
                    loweredDiffers += 1
                }
            }
            offset += Self.sweepStep
        }
        #expect(checked >= 5, "control: enough stops were checked: \(checked)")
        #expect(oldBandDiffers >= 1, "control: some checked stop is one the old band reads wrong: \(oldBandDiffers)")
        #expect(loweredDiffers >= 1, "control: some checked stop is one a band that counts the bar twice reads wrong: \(loweredDiffers)")
    }

    /// A section's rows in window coordinates, from the list's layout (the page measures rows, not
    /// headers).
    private static func extent(of section: Int, in list: UICollectionView) -> CGRect? {
        var frames: [CGRect] = []
        for item in 0..<list.numberOfItems(inSection: section) {
            if let row = list.layoutAttributesForItem(at: IndexPath(item: item, section: section)) { frames.append(row.frame) }
        }
        guard let first = frames.first else { return nil }
        return list.convert(frames.dropFirst().reduce(first) { $0.union($1) }, to: nil)
    }

    /// The title the bar shows: the one title label inside the navigation bar's own views. A
    /// section header scrolled up under the bar carries the same words but is not in the bar.
    private static func shownTitle(in window: UIWindow, bar: UINavigationBar) -> String? {
        HostedAccessibility.elements(under: bar).compactMap { element -> String? in
            guard let label = element.accessibilityLabel, titles.contains(label) else { return nil }
            return label
        }.first
    }

    private static func collectionView(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        for child in view.subviews {
            if let found = collectionView(in: child) { return found }
        }
        return nil
    }

    private static func navigationBars(in view: UIView) -> [UINavigationBar] {
        var found: [UINavigationBar] = []
        if let bar = view as? UINavigationBar { found.append(bar) }
        for child in view.subviews { found += navigationBars(in: child) }
        return found
    }

    /// The first non-nil value of `probe` within `limit`.
    private static func waitFor<T>(within limit: Duration, _ probe: @MainActor () async throws -> T?) async throws -> T? {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while clock.now < deadline {
            if let value = try await probe() { return value }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try await probe()
    }
}
