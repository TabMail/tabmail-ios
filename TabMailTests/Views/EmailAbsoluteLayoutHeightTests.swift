/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import UIKit
import WebKit
@testable import TabMail

/// An email laid out entirely in absolutely positioned blocks (a report generator's export:
/// `div.<class> div {position:absolute}`, each section a `div` with `top`/`left`/`width`/`height`)
/// has no in-flow content, so its body box is 0px tall, and those blocks belong to the viewport,
/// not the body. The card was sized from the body alone and the email opened to an empty card.
/// Hosted through the production view and scripts (`HostedRenderView`, a message card with its
/// own fresh message key), the card must hold the whole lowest section and paint the markers at
/// its bottom and right edge, with the 720px layout scaled to the card width like any wide email.
@MainActor
@Suite("An email made only of absolutely positioned blocks is sized to its content", .serialized, .processGlobalState)
struct EmailAbsoluteLayoutHeightTests {

    /// Two 720px sections, no in-flow content; the lower one ends at 130 + 900 = 1030px. `#right`
    /// sits at the right edge of the layout and `#last` at the bottom of the lower section, both
    /// painted in solid green so a snapshot can tell them from the card.
    private nonisolated static let body = #"""
        <style>div.report div { position: absolute; }</style>
        <div class="report">
        <div style="top:0px;left:0px;width:720px;height:130px;">
        <div style="top:20px;left:10px;width:300px;height:24px;">Placeholder report title</div>
        <div id="right" style="top:20px;left:600px;width:110px;height:24px;background:#00c000;color:#00c000">Page 1</div>
        </div>
        <div id="lower" style="top:130px;left:0px;width:720px;height:900px;">
        <div id="last" style="top:860px;left:10px;width:300px;height:30px;background:#00c000;color:#00c000">Placeholder last line</div>
        </div>
        </div>
        """#

    /// Boxes in CSS px (document coordinates; the card never scrolls inside).
    private struct Box: Decodable {
        let left: Double
        let top: Double
        let right: Double
        let bottom: Double
        var midX: Double { (left + right) / 2 }
        var midY: Double { (top + bottom) / 2 }
    }

    private struct Layout: Decodable {
        let lower: Box
        let last: Box
        let right: Box
        let lastText: String
    }

    private func layout(_ webView: WKWebView) async throws -> Layout {
        let json = await CanaryKit.eval(webView, """
            (function () {
                function box(id) {
                    var r = document.getElementById(id).getBoundingClientRect();
                    return { left: r.left + scrollX, top: r.top + scrollY, right: r.right + scrollX, bottom: r.bottom + scrollY };
                }
                return JSON.stringify({ lower: box('lower'), last: box('last'), right: box('right'),
                                        lastText: document.getElementById('last').innerText });
            })()
            """)
        return try JSONDecoder().decode(Layout.self, from: Data(json.utf8))
    }

    /// The RGBA of the snapshot pixel at point (`x`, `y`) of the web view.
    private func pixel(_ image: CGImage, _ webView: WKWebView, x: Double, y: Double) throws -> [UInt8] {
        let perPoint = Double(image.width) / Double(webView.bounds.width)
        let px = Int(x * perPoint), py = Int(y * perPoint)
        try #require(px >= 0 && py >= 0 && px < image.width && py < image.height,
                     "point (\(x), \(y)) is outside the \(webView.bounds.width)x\(webView.bounds.height)pt card")
        var rgba = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: -px, y: py - image.height + 1, width: image.width, height: image.height))
        return rgba
    }

    private func isGreen(_ rgba: [UInt8]) -> Bool {
        rgba[3] > 200 && rgba[1] > 150 && rgba[0] < 80 && rgba[2] < 80
    }

    @Test("The card holds the lowest section, paints its bottom and right-edge markers, and fits the layout to its width")
    func absolutelyPositionedEmailIsSizedToItsContent() async throws {
        // A fresh message key: no height seed from an earlier render, so the card starts unsized
        // behind the loading placeholder, as a message does on its first open.
        let hosted = try #require(await HostedRenderView(html: Self.body, headerId: "abs-layout-\(UUID().uuidString)",
                                                         userInterfaceStyle: .light))
        defer { hosted.tearDown() }
        let webView = hosted.webView

        // Ready = the fixture is in the document and revealed (the initial about:blank is not).
        var ready = false
        for _ in 0..<400 where !ready {
            ready = await CanaryKit.eval(webView, """
                String(!!document.getElementById('last') && getComputedStyle(document.documentElement).opacity === '1')
                """, in: RenderContentWorld.isolated) == "true"
            if !ready { try await Task.sleep(for: .milliseconds(25)) }
        }
        try #require(ready, "the report was never loaded and revealed")

        // Points per CSS px as WebKit paints it (its own page scale, not the fit's bookkeeping).
        // Wait for the card to reach the bottom of the lower section at that scale. A card sized
        // from the empty body never gets a height, so this runs out its time and fails below.
        var l = try await layout(webView)
        var scale = 0.0
        var covered = false
        for _ in 0..<400 where !covered {
            hosted.window.layoutIfNeeded()
            l = try await layout(webView)
            scale = Double(webView.scrollView.zoomScale)
            covered = Double(webView.bounds.height) >= l.lower.bottom * scale - 1
            if !covered { try await Task.sleep(for: .milliseconds(25)) }
        }
        let width = Double(webView.bounds.width)
        let height = Double(webView.bounds.height)
        #expect(covered, "card is \(height)pt tall; the lower section ends at \(l.lower.bottom * scale)pt (scale \(scale))")
        // Sized to the content, not past it: no more than a few points of slack under the section.
        #expect(height <= l.lower.bottom * scale + 4, "card is \(height)pt tall for a section ending at \(l.lower.bottom * scale)pt")
        // Fitted to the width: scaled down so the right-edge marker ends inside the card.
        #expect(scale < 1, "the 720px layout was not scaled to the \(width)pt card (scale \(scale))")
        #expect(l.right.right * scale <= width + 1, "the right-edge marker ends at \(l.right.right * scale)pt on a \(width)pt card")
        #expect(l.lastText == "Placeholder last line")

        // Painted where the user looks: both markers show green in a snapshot of the card.
        var bottomPixel: [UInt8] = []
        var rightPixel: [UInt8] = []
        for _ in 0..<40 {
            let image = try #require(try await webView.takeSnapshot(configuration: nil).cgImage)
            bottomPixel = try pixel(image, webView, x: l.last.midX * scale, y: l.last.midY * scale)
            rightPixel = try pixel(image, webView, x: l.right.midX * scale, y: l.right.midY * scale)
            if isGreen(bottomPixel) && isGreen(rightPixel) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(isGreen(bottomPixel), "the bottom marker is not painted: \(bottomPixel)")
        #expect(isGreen(rightPixel), "the right-edge marker is not painted: \(rightPixel)")
    }
}
