/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import UIKit
import WebKit
@testable import TabMail

/// One email shape for the shared measure, `window.__tmMeasureBodyHeight()`, and the height
/// in CSS px it must return. All blocks are 200px wide, so the layout is never widened.
struct AbsoluteLayoutMeasureCase: Sendable, CustomTestStringConvertible {
    let name: String
    let html: String
    /// The element to wait for before measuring.
    let ready: String
    /// JavaScript that must return `'true'` before the case means anything (its setup held).
    let premise: String
    /// JavaScript returning the height the measure must give, as a string.
    let expected: String
    var testDescription: String { name }
}

private let absoluteLayoutMeasureCases: [AbsoluteLayoutMeasureCase] = [
    // The blocks belong to the viewport, so a sender's body margin does not move them: the
    // card shows the document from its top, and the block ends at 300px there.
    AbsoluteLayoutMeasureCase(
        name: "a body pushed down by a sender margin does not cut off the block",
        html: #"<style>body{margin-top:40px !important}</style><div id="block" style="position:absolute;top:100px;left:0;width:200px;height:200px;background:#00c000">Placeholder block</div>"#,
        ready: "block",
        premise: "String(document.body.getBoundingClientRect().top >= 40)",
        expected: "String(Math.ceil(document.getElementById('block').getBoundingClientRect().bottom + scrollY))"),
    // A positioned block that clips its overflow paints nothing below its own bottom.
    AbsoluteLayoutMeasureCase(
        name: "a block clipped by its positioned parent counts only to the parent's bottom",
        html: #"<div id="clipper" style="position:absolute;top:0;left:0;width:200px;height:300px;overflow:hidden"><div id="inner" style="position:absolute;top:250px;left:0;width:200px;height:400px;background:#00c000">Placeholder clipped</div></div>"#,
        ready: "inner",
        premise: "String(document.getElementById('inner').getBoundingClientRect().bottom > document.getElementById('clipper').getBoundingClientRect().bottom + 100)",
        expected: "String(Math.ceil(document.getElementById('clipper').getBoundingClientRect().bottom + scrollY))"),
    // A static parent that clips does not hold an absolutely positioned child: the child
    // paints in full, so it counts in full.
    AbsoluteLayoutMeasureCase(
        name: "a block escapes a clipping parent that is not positioned",
        html: #"<div style="overflow:hidden"><div id="block" style="position:absolute;top:0;left:0;width:200px;height:500px;background:#00c000">Placeholder escaped</div></div>"#,
        ready: "block",
        premise: "'true'",
        expected: "String(Math.ceil(document.getElementById('block').getBoundingClientRect().bottom + scrollY))"),
    // Control: nothing rendered, nothing to size; the measure stays 0 and posts nothing.
    AbsoluteLayoutMeasureCase(
        name: "an email with nothing rendered measures 0",
        html: #"<div id="hidden" style="display:none">Placeholder hidden</div>"#,
        ready: "hidden",
        premise: "String(document.body.scrollHeight === 0)",
        expected: "'0'"),
    // Control: in-flow content keeps the body measurement and never scans, even with an
    // absolutely positioned block below it (the known limit for mixed layouts).
    AbsoluteLayoutMeasureCase(
        name: "an email with in-flow content keeps the body measurement",
        html: #"<p id="flow" style="margin:0;height:50px">Placeholder line</p><div style="position:absolute;top:400px;left:0;width:200px;height:500px"></div>"#,
        ready: "flow",
        premise: "String(document.body.getBoundingClientRect().height > 0 && document.body.getBoundingClientRect().height < 400)",
        expected: "String(Math.ceil(document.body.getBoundingClientRect().height))"),
]

/// An email laid out entirely in absolutely positioned blocks (a report generator's export:
/// `div.<class> div {position:absolute}`, each section a `div` with `top`/`left`/`width`/`height`)
/// has no in-flow content, so its body box is 0px tall, and those blocks belong to the viewport,
/// not the body. The card was sized from the body alone and the email opened to an empty card.
/// Hosted through the production view and scripts (`HostedRenderView`, a message card with its
/// own fresh message key), the card must hold the whole lowest painted block, whichever height
/// producer posts it (first layout and fit, a late image, a quote or invite toggle).
@MainActor
@Suite("An email made only of absolutely positioned blocks is sized to its content", .serialized, .processGlobalState)
struct EmailAbsoluteLayoutHeightTests {

    /// Two 720px sections, no in-flow content; the lower one ends at 130 + 900 = 1030px. `#right`
    /// sits at the right edge of the layout and `#last` at the bottom of the lower section, both
    /// painted in solid green so a snapshot can tell them from the card.
    private nonisolated static let report = #"""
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

    /// A 1x1 PNG: drawn into a 200px-wide box it is 200px tall once it has loaded.
    private nonisolated static let onePixelPNG = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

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

    private func box(_ webView: WKWebView, _ id: String) async throws -> Box {
        let json = await CanaryKit.eval(webView, """
            (function () {
                var r = document.getElementById('\(id)').getBoundingClientRect();
                return JSON.stringify({ left: r.left + scrollX, top: r.top + scrollY, right: r.right + scrollX, bottom: r.bottom + scrollY });
            })()
            """)
        return try JSONDecoder().decode(Box.self, from: Data(json.utf8))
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

    /// Hosts `html` as a message card with a fresh message key (no height seed from an earlier
    /// render, so the card starts unsized behind the loading placeholder, as a message does on its
    /// first open), and waits until element `ready` is in the document and the document is
    /// revealed (the initial about:blank is not).
    private func host(_ html: String, ready id: String,
                      onUserDisclosureToggle: @escaping () -> Void = {}) async throws -> HostedRenderView {
        let hosted = try #require(await HostedRenderView(html: html, headerId: "abs-layout-\(UUID().uuidString)",
                                                         userInterfaceStyle: .light,
                                                         onUserDisclosureToggle: onUserDisclosureToggle))
        var ready = false
        for _ in 0..<400 where !ready {
            ready = await CanaryKit.eval(hosted.webView, """
                String(!!document.getElementById('\(id)') && getComputedStyle(document.documentElement).opacity === '1')
                """, in: RenderContentWorld.isolated) == "true"
            if !ready { try await Task.sleep(for: .milliseconds(25)) }
        }
        if !ready { hosted.tearDown() }
        try #require(ready, "the email was never loaded and revealed")
        return hosted
    }

    /// Waits until the card is tall enough to hold element `id` at WebKit's own page scale
    /// (`scrollView.zoomScale`, points per CSS px as painted, not the fit's bookkeeping), and
    /// returns that box, the scale, and whether the card got there.
    private func waitForCardToHold(_ hosted: HostedRenderView, _ id: String,
                                   tries: Int = 400) async throws -> (box: Box, scale: Double, held: Bool) {
        let webView = hosted.webView
        var b = try await box(webView, id)
        var scale = Double(webView.scrollView.zoomScale)
        for _ in 0..<tries {
            hosted.window.layoutIfNeeded()
            b = try await box(webView, id)
            scale = Double(webView.scrollView.zoomScale)
            if Double(webView.bounds.height) >= b.bottom * scale - 1 { return (b, scale, true) }
            try await Task.sleep(for: .milliseconds(25))
        }
        return (b, scale, false)
    }

    /// The RGBA of the snapshot pixel at point (`x`, `y`) of the web view.
    private func pixel(_ image: CGImage, _ webView: WKWebView, x: Double, y: Double) throws -> [UInt8] {
        let perPoint = Double(image.width) / Double(webView.bounds.width)
        let px = Int(x * perPoint), py = Int(y * perPoint)
        try #require(px >= 0 && py >= 0 && px < image.width && py < image.height,
                     "point (\(x), \(y)) is outside the \(webView.bounds.width)x\(webView.bounds.height)pt card")
        var rgba = [UInt8](repeating: 0, count: 4)
        // The context writes into `rgba` while it draws, so it lives only inside the buffer's scope.
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: -px, y: py - image.height + 1, width: image.width, height: image.height))
            return true
        }
        try #require(drawn, "could not create a 1x1 RGBA context")
        return rgba
    }

    private func isGreen(_ rgba: [UInt8]) -> Bool {
        rgba[3] > 200 && rgba[1] > 150 && rgba[0] < 80 && rgba[2] < 80
    }

    @Test("The card holds the lowest section, paints its bottom and right-edge markers, and fits the layout to its width")
    func absolutelyPositionedEmailIsSizedToItsContent() async throws {
        let hosted = try await host(Self.report, ready: "last")
        defer { hosted.tearDown() }
        let webView = hosted.webView

        // A card sized from the empty body never gets a height, so this runs out its time and
        // fails below.
        let (_, scale, covered) = try await waitForCardToHold(hosted, "lower")
        let l = try await layout(webView)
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

    @Test("The shared measure returns the lowest painted bottom of an empty-bodied email", arguments: absoluteLayoutMeasureCases)
    func measureFollowsThePaintedBottom(_ measureCase: AbsoluteLayoutMeasureCase) async throws {
        let hosted = try await host(measureCase.html, ready: measureCase.ready)
        defer { hosted.tearDown() }
        let webView = hosted.webView
        #expect(await CanaryKit.eval(webView, measureCase.premise) == "true", "the fixture's setup did not hold")
        let measured = await CanaryKit.eval(webView, "String(window.__tmMeasureBodyHeight().h)", in: RenderContentWorld.isolated)
        let expected = await CanaryKit.eval(webView, measureCase.expected)
        #expect(measured == expected, "measured \(measured), expected \(expected)")
    }

    @Test("A remote image that loads late and grows a block resizes the card")
    func lateImageResizesTheCard() async throws {
        // `#late` has no src at first, like a remote image before the deferred loader swaps it
        // in: it is `complete`, 0px tall, and the box ends at 100px.
        let html = #"<div id="box" style="position:absolute;top:0;left:0;width:200px;background:#00c000"><div style="height:100px"></div><img id="late" alt="" style="display:block;width:200px"></div>"#
        let hosted = try await host(html, ready: "late")
        defer { hosted.tearDown() }
        let webView = hosted.webView
        let (before, beforeScale, sized) = try await waitForCardToHold(hosted, "box")
        try #require(sized, "the card was never sized for the block before the image loaded")
        // Let the load-time re-reads (100ms, 500ms, fit timers) pass, so only an image wakeup is left.
        try await Task.sleep(for: .milliseconds(800))
        try #require(Double(webView.bounds.height) < (before.bottom + 150) * beforeScale - 1,
                     "the card (\(webView.bounds.height)pt) already holds the grown block, so the test would prove nothing")

        // The swap: a src arrives, the image loads at 200x200, and the box grows to 300px. The
        // body stays empty, so its size observer never fires.
        _ = await CanaryKit.eval(webView, "document.getElementById('late').setAttribute('src', '\(Self.onePixelPNG)'); 'swapped'")
        var grown = before
        for _ in 0..<200 where grown.bottom < before.bottom + 150 {
            grown = try await box(webView, "box")
            if grown.bottom < before.bottom + 150 { try await Task.sleep(for: .milliseconds(25)) }
        }
        try #require(grown.bottom >= before.bottom + 150, "the image never loaded (box still ends at \(grown.bottom)px)")

        let (after, scale, held) = try await waitForCardToHold(hosted, "box", tries: 200)
        #expect(held, "card is \(webView.bounds.height)pt tall; the grown block ends at \(after.bottom * scale)pt")
    }

    @Test("A quote or invite toggle in an empty-bodied email posts the new height as the user's own disclosure")
    func disclosureToggleResizesTheCard() async throws {
        var disclosureSignals = 0
        let html = #"<div id="block" style="position:absolute;top:0;left:0;width:200px;height:300px;background:#00c000">Placeholder block</div>"#
        let hosted = try await host(html, ready: "block", onUserDisclosureToggle: { disclosureSignals += 1 })
        defer { hosted.tearDown() }
        let webView = hosted.webView
        let (_, beforeScale, sized) = try await waitForCardToHold(hosted, "block")
        try #require(sized, "the card was never sized for the block before the toggle")
        try await Task.sleep(for: .milliseconds(800))
        try #require(Double(webView.bounds.height) < 700 * beforeScale - 1,
                     "the card (\(webView.bounds.height)pt) already holds the expanded block, so the test would prove nothing")

        // What a toggle does: the content changes size, the toggle arms the one-shot disclosure
        // tag, and the disclosure height producer posts. The body stays empty throughout.
        _ = await CanaryKit.eval(webView, """
            var tmBlock = document.getElementById('block');
            tmBlock.style.height = '700px';
            window.__tmArmUserDisclosure(tmBlock);
            \(_postDisclosureHeightJS)
            'posted';
            """, in: RenderContentWorld.isolated)

        let signalled = await CanaryKit.waitUntil(5) { disclosureSignals >= 1 }
        #expect(signalled, "the toggle's height never reached the app as the user's disclosure")
        let (after, scale, held) = try await waitForCardToHold(hosted, "block", tries: 200)
        #expect(held, "card is \(webView.bounds.height)pt tall; the expanded block ends at \(after.bottom * scale)pt")
        #expect(await CanaryKit.eval(webView, "String(window.__tmUserDisclosurePending)", in: RenderContentWorld.isolated) == "false",
                "the disclosure tag must be consumed by the post that carried it")
    }
}
