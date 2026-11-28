/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import UIKit
import WebKit
@testable import TabMail

/// An email laid out entirely in absolutely positioned blocks (a report generator's export:
/// `div.<class> div {position:absolute}`, each section a `div` with `top`/`left`/`width`/`height`)
/// has no in-flow content, so its body box is 0px tall. The card is sized from
/// `document.body.scrollHeight`, which counted none of those blocks while they belonged to the
/// viewport, and the email opened to an empty card. Hosted through the production view and
/// scripts (`HostedRenderView`), the card must cover the lowest block, show its text, and fit the
/// 720px layout to the screen width like any other wide email.
@MainActor
@Suite("An email made only of absolutely positioned blocks is sized to its content", .serialized, .processGlobalState)
struct EmailAbsoluteLayoutHeightTests {

    /// Two 720px sections, no in-flow content. `#right` reaches the right edge of the layout,
    /// `#last` is the lowest block (its bottom is 130 + 860 + 24 = 1014px).
    private nonisolated static let body = #"""
        <style>div.report div { position: absolute; }</style>
        <div class="report">
        <div style="top:0px;left:0px;width:720px;height:130px;">
        <div id="title" style="top:20px;left:10px;width:300px;height:24px;">Placeholder report title</div>
        <div id="right" style="top:20px;left:600px;width:110px;height:24px;">Page 1 of 1</div>
        </div>
        <div style="top:130px;left:0px;width:720px;height:900px;">
        <div id="last" style="top:860px;left:10px;width:300px;height:24px;">Placeholder last line</div>
        </div>
        </div>
        """#

    private struct Layout: Decodable {
        /// Bottom of the lowest block and right edge of the rightmost block, in CSS px.
        let lastBottom: Double
        let lastTop: Double
        let rightEdge: Double
        let lastText: String
        let opacity: String
    }

    private func layout(_ webView: WKWebView) async throws -> Layout {
        let json = await CanaryKit.eval(webView, """
            (function () {
                var last = document.getElementById('last').getBoundingClientRect();
                return JSON.stringify({
                    lastBottom: last.bottom, lastTop: last.top,
                    rightEdge: document.getElementById('right').getBoundingClientRect().right,
                    lastText: document.getElementById('last').innerText,
                    opacity: getComputedStyle(document.documentElement).opacity
                });
            })()
            """)
        return try JSONDecoder().decode(Layout.self, from: Data(json.utf8))
    }

    /// The layout viewport the pipeline fitted to, in CSS px (the card's points per CSS px is
    /// `bounds.width / vp`, the conversion `handleHeightMessage` applies).
    private func layoutViewport(_ webView: WKWebView) async -> Double {
        let raw = await CanaryKit.eval(webView, "String(window.__tmLayoutVp || window.__tmDeviceWidth || 0)",
                                       in: RenderContentWorld.isolated)
        return Double(raw) ?? 0
    }

    @Test("The card covers the lowest block, shows its text, and fits the layout to the screen width")
    func absolutelyPositionedEmailIsSizedToItsContent() async throws {
        let hosted = try #require(await HostedRenderView(html: Self.body, headerId: nil))
        defer { hosted.tearDown() }
        let webView = hosted.webView

        // Wait for the reveal and for the card to reach the lowest block. On a card sized only
        // from the 0px body box the height never arrives, so this runs out its time and the
        // expectations below fail.
        var l = try await layout(webView)
        var vp = 0.0
        var covered = false
        for _ in 0..<400 {
            l = try await layout(webView)
            vp = await layoutViewport(webView)
            hosted.window.layoutIfNeeded()
            if l.opacity == "1", vp > 0, Double(webView.bounds.height) >= l.lastBottom * Double(webView.bounds.width) / vp - 1 {
                covered = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let width = Double(webView.bounds.width)
        let height = Double(webView.bounds.height)
        try #require(vp > 0, "the pipeline never stamped a layout viewport")
        let scale = width / vp
        #expect(covered, "card is \(height)pt tall; the lowest block ends at \(l.lastBottom * scale)pt (\(l.lastBottom)px at \(scale)pt/px)")
        #expect(height > 100, "card is \(height)pt tall: blank")
        // The text is there and shown inside the card.
        #expect(l.opacity == "1", "page never revealed (opacity \(l.opacity))")
        #expect(l.lastText == "Placeholder last line")
        #expect(l.lastTop * scale < height, "the lowest block starts at \(l.lastTop * scale)pt, below the \(height)pt card")
        // Fitted to the screen width: the 720px layout is scaled down, not cut off on the right.
        #expect(l.rightEdge <= vp + 1, "the rightmost block ends at \(l.rightEdge)px on a \(vp)px layout viewport")
        #expect(scale < 1, "the 720px layout was not scaled to the \(width)pt card (scale \(scale))")
    }
}
