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
    // The measure reads boxes, not paint: a block cut off by its parent's overflow still counts
    // in full. The cost is blank space under the parent; the measure never cuts content off.
    AbsoluteLayoutMeasureCase(
        name: "a block clipped by its parent still counts in full, so nothing is ever cut off",
        html: #"<div id="clipper" style="position:absolute;top:0;left:0;width:200px;height:300px;overflow:hidden"><div id="inner" style="position:absolute;top:250px;left:0;width:200px;height:400px;background:#00c000">Placeholder clipped</div></div>"#,
        ready: "inner",
        premise: "String(document.getElementById('inner').getBoundingClientRect().bottom > document.getElementById('clipper').getBoundingClientRect().bottom + 100)",
        expected: "String(Math.ceil(document.getElementById('inner').getBoundingClientRect().bottom + scrollY))"),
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
    // Control: when the body's box is shorter than its scroll height (a negative margin pulls
    // the box up past its content), the measure keeps the box height, as before.
    AbsoluteLayoutMeasureCase(
        name: "an in-flow body shorter than its scroll height keeps the box height",
        html: #"<div id="flow" style="height:100px;margin-bottom:-60px">Placeholder line</div>"#,
        ready: "flow",
        premise: "String(Math.ceil(document.body.getBoundingClientRect().height) > 0 && Math.ceil(document.body.getBoundingClientRect().height) < document.body.scrollHeight)",
        expected: "String(Math.ceil(document.body.getBoundingClientRect().height))"),
]

/// A 1x1 PNG: drawn into a 200px-wide box it is 200px tall once it has loaded. At file scope
/// because a `@Test` argument list cannot name a static member of its own suite.
private let absoluteLayoutOnePixelPNG = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

/// A late image and how it changes its block once it settles. The failed image gets its own
/// height from `[src]` (a broken image's fallback box is WebKit's own business), so the
/// block's growth does not depend on how WebKit draws the fallback.
struct AbsoluteLayoutLateImageCase: Sendable, CustomTestStringConvertible {
    let name: String
    let src: String
    let style: String
    /// The event the image fires when it settles.
    let event: String
    var testDescription: String { name }
}

private let absoluteLayoutLateImageCases = [
    AbsoluteLayoutLateImageCase(name: "an image that loads", src: absoluteLayoutOnePixelPNG, style: "", event: "load"),
    AbsoluteLayoutLateImageCase(name: "an image that fails", src: "data:image/png;base64,AAAA",
                                style: "<style>#late0[src]{height:250px !important}</style>", event: "error"),
]

/// An email laid out entirely in absolutely positioned blocks (a report generator's export:
/// `div.<class> div {position:absolute}`, each section a `div` with `top`/`left`/`width`/`height`)
/// has no in-flow content, so its body box is 0px tall, and those blocks belong to the viewport,
/// not the body. The card was sized from the body alone and the email opened to an empty card.
/// Hosted through the production view and scripts (`HostedRenderView`, a message card with its
/// own fresh message key), the card must hold the whole lowest block, whichever height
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
        // The first layout asked for the fit itself rather than waiting for the navigation to
        // finish: the early request reads the shared measure, which sees the blocks.
        #expect(await CanaryKit.eval(webView, "String(window.__tmFitRequested === true)", in: RenderContentWorld.isolated) == "true",
                "the first layout never requested the early fit")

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

    @Test("The shared measure returns the lowest box bottom of an empty-bodied email", arguments: absoluteLayoutMeasureCases)
    func measureFollowsTheLowestBox(_ measureCase: AbsoluteLayoutMeasureCase) async throws {
        let hosted = try await host(measureCase.html, ready: measureCase.ready)
        defer { hosted.tearDown() }
        let webView = hosted.webView
        #expect(await CanaryKit.eval(webView, measureCase.premise) == "true", "the fixture's setup did not hold")
        let measured = await CanaryKit.eval(webView, "String(window.__tmMeasureBodyHeight().h)", in: RenderContentWorld.isolated)
        let expected = await CanaryKit.eval(webView, measureCase.expected)
        #expect(measured == expected, "measured \(measured), expected \(expected)")
    }

    /// A block holding `count` src-less images (like remote images before the deferred loader
    /// swaps their `src` in: `complete`, showing only their `alt` text), each `width` px wide.
    private static func lateImages(_ count: Int, alt: String, width: Int) -> String {
        let images = (0..<count).map {
            #"<img id="late\#($0)" alt="\#(alt)" style="display:block;width:\#(width)px">"#
        }.joined()
        return #"<div id="box" style="position:absolute;top:0;left:0;width:200px;background:#00c000"><div style="height:100px"></div>"#
            + images + "</div>"
    }

    /// Hosts `html`, waits for the card to hold `#box`, then lets the load-time re-reads (100ms,
    /// 500ms, the 700ms liveness timer) pass so only the wakeup under test is left.
    private func hostSizedBox(_ html: String,
                              onUserDisclosureToggle: @escaping () -> Void = {}) async throws -> (HostedRenderView, Box, Double) {
        let hosted = try await host(html, ready: "box", onUserDisclosureToggle: onUserDisclosureToggle)
        let (before, scale, sized) = try await waitForCardToHold(hosted, "box")
        if !sized { hosted.tearDown() }
        try #require(sized, "the card was never sized for the block")
        try await Task.sleep(for: .milliseconds(800))
        return (hosted, before, scale)
    }

    /// Waits until `#box` ends at least `growth` px lower than `before`.
    private func waitForBoxToGrow(_ webView: WKWebView, from before: Box, by growth: Double) async throws -> Box {
        var grown = before
        for _ in 0..<200 where grown.bottom < before.bottom + growth {
            grown = try await box(webView, "box")
            if grown.bottom < before.bottom + growth { try await Task.sleep(for: .milliseconds(25)) }
        }
        try #require(grown.bottom >= before.bottom + growth, "the block never grew (it still ends at \(grown.bottom)px)")
        return grown
    }

    /// A late image that loads, and one that fails: either way the block changes size while the
    /// body stays empty, so its size observer never fires.
    @Test("A remote image that settles late and changes a block resizes the card", arguments: absoluteLayoutLateImageCases)
    func lateImageResizesTheCard(_ lateCase: AbsoluteLayoutLateImageCase) async throws {
        let (hosted, before, beforeScale) = try await hostSizedBox(lateCase.style + Self.lateImages(1, alt: "Placeholder late image", width: 200))
        defer { hosted.tearDown() }
        let webView = hosted.webView
        try #require(Double(webView.bounds.height) < (before.bottom + 100) * beforeScale - 1,
                     "the card (\(webView.bounds.height)pt) already holds the grown block, so the test would prove nothing")

        // Witness the settle event itself, so a pass means the image really loaded or failed.
        _ = await CanaryKit.eval(webView, """
            window.__tmTestSettled = '';
            document.getElementById('late0').addEventListener('\(lateCase.event)', function () { window.__tmTestSettled = '\(lateCase.event)'; });
            'listening';
            """, in: RenderContentWorld.isolated)
        _ = await CanaryKit.eval(webView, "document.getElementById('late0').setAttribute('src', '\(lateCase.src)'); 'swapped'")
        var fired = ""
        for _ in 0..<200 where fired != lateCase.event {
            fired = await CanaryKit.eval(webView, "String(window.__tmTestSettled)", in: RenderContentWorld.isolated)
            if fired != lateCase.event { try await Task.sleep(for: .milliseconds(25)) }
        }
        try #require(fired == lateCase.event, "the image never fired '\(lateCase.event)'")
        _ = try await waitForBoxToGrow(webView, from: before, by: 100)
        #expect(await CanaryKit.eval(webView, "String(document.body.getBoundingClientRect().height)") == "0",
                "the body must stay empty, or its own size observer would carry the change")

        let (after, scale, held) = try await waitForCardToHold(hosted, "box", tries: 200)
        #expect(held, "card is \(webView.bounds.height)pt tall; the grown block ends at \(after.bottom * scale)pt")
    }

    /// Every image the deferred loader swaps in settles at about the same time; the card must
    /// follow them with one re-read, not one full walk per image. A load event from anything but
    /// an image is not an image settling and reads nothing.
    @Test("A burst of image settles re-reads the height once, and a non-image load reads nothing")
    func imageBurstReadsOnce() async throws {
        let count = 8
        // One more image than the burst, for a later settle of its own.
        let (hosted, before, _) = try await hostSizedBox(Self.lateImages(count + 1, alt: "", width: 50))
        defer { hosted.tearDown() }
        let webView = hosted.webView
        // Count the shared measure's calls from here on (every height producer calls it through
        // `window`, so the wrapper sees them all).
        _ = await CanaryKit.eval(webView, """
            window.__tmTestMeasureCount = 0;
            var tmTestMeasure = window.__tmMeasureBodyHeight;
            window.__tmMeasureBodyHeight = function() { window.__tmTestMeasureCount++; return tmTestMeasure(); };
            'counting';
            """, in: RenderContentWorld.isolated)

        _ = await CanaryKit.eval(webView, "document.getElementById('box').dispatchEvent(new Event('load')); 'dispatched'")
        try await Task.sleep(for: .milliseconds(300))
        #expect(await CanaryKit.eval(webView, "String(window.__tmTestMeasureCount)", in: RenderContentWorld.isolated) == "0",
                "a load event from a block is not an image settling")

        _ = await CanaryKit.eval(webView, """
            for (var i = 0; i < \(count); i++) document.getElementById('late' + i).setAttribute('src', '\(absoluteLayoutOnePixelPNG)');
            'swapped';
            """)
        _ = try await waitForBoxToGrow(webView, from: before, by: Double(count) * 50 - 1)
        let (after, scale, held) = try await waitForCardToHold(hosted, "box", tries: 200)
        #expect(held, "card is \(webView.bounds.height)pt tall; the grown block ends at \(after.bottom * scale)pt")
        try await Task.sleep(for: .milliseconds(300))
        let reads = Int(await CanaryKit.eval(webView, "String(window.__tmTestMeasureCount)", in: RenderContentWorld.isolated)) ?? -1
        #expect(reads >= 1 && reads <= count / 2, "\(count) image settles took \(reads) height reads")

        // A later settle after the burst gets its own re-read: the card follows the last image.
        _ = await CanaryKit.eval(webView, "document.getElementById('late\(count)').setAttribute('src', '\(absoluteLayoutOnePixelPNG)'); 'swapped'")
        let last = try await waitForBoxToGrow(webView, from: before, by: Double(count + 1) * 50 - 1)
        let (_, lastScale, heldLast) = try await waitForCardToHold(hosted, "box", tries: 200)
        #expect(heldLast, "card is \(webView.bounds.height)pt tall; after the last image the block ends at \(last.bottom * lastScale)pt")
        try await Task.sleep(for: .milliseconds(300))
        let laterReads = Int(await CanaryKit.eval(webView, "String(window.__tmTestMeasureCount)", in: RenderContentWorld.isolated)) ?? -1
        #expect(laterReads > reads, "the later settle was not re-read (\(laterReads) reads after \(reads))")
    }

    /// A width re-fit of fixed-size content keeps its CSS height but changes the layout viewport,
    /// so the card's height in points changes. Here the layout viewport the fit records is moved
    /// by hand (as a re-fit to a wider card would move it) and the monitor asked to report.
    @Test("A new layout viewport with the same content height still resizes the card")
    func sameHeightNewViewportResizesTheCard() async throws {
        let hosted = try await host(Self.report, ready: "last")
        defer { hosted.tearDown() }
        let webView = hosted.webView
        let (_, _, covered) = try await waitForCardToHold(hosted, "lower")
        try #require(covered, "the card was never sized for the report")
        // Let every load-time producer finish first, the fit's last delayed re-read (1500ms
        // after the widen) included, so the monitor's report below is the only one that can
        // apply the new viewport.
        try await Task.sleep(for: .milliseconds(2500))

        let h = try #require(Double(await CanaryKit.eval(webView, "String(window.__tmMeasureBodyHeight().h)", in: RenderContentWorld.isolated)))
        let vp = try #require(Double(await CanaryKit.eval(webView, "String(window.__tmLayoutVp)", in: RenderContentWorld.isolated)))
        let newVp = (vp * 1.25).rounded()
        let width = Double(webView.bounds.width)
        hosted.window.layoutIfNeeded()
        let heightBefore = Double(webView.bounds.height)
        try #require(abs(heightBefore - (h * width / vp).rounded(.up)) <= 1,
                     "card is \(heightBefore)pt before the change; \(h)px at a \(vp)px viewport is \((h * width / vp).rounded(.up))pt")
        _ = await CanaryKit.eval(webView, "window.__tmLayoutVp = \(Int(newVp)); window.__tmReportHeight(); 'reported'",
                                 in: RenderContentWorld.isolated)
        let expected = (h * width / newVp).rounded(.up)
        try #require(heightBefore - expected > 2, "the new viewport must change the card's height (\(heightBefore)pt to \(expected)pt)")
        let resized = await CanaryKit.waitUntil(5) {
            hosted.window.layoutIfNeeded()
            return abs(Double(webView.bounds.height) - expected) <= 1
        }
        #expect(resized, "card is \(webView.bounds.height)pt; \(h)px at a \(newVp)px viewport on a \(width)pt card is \(expected)pt")
    }

    /// The card's height changes through another producer (a quote or invite toggle posts its
    /// own height), then the content returns to its earlier height and an image settle wakes the
    /// monitor. The return must apply even though it equals what the monitor itself last posted.
    @Test("A height that returns to an earlier value after another producer changed the card still applies")
    func heightReturningToAnEarlierValueApplies() async throws {
        // The image sits out of the way (1px, at the top), so its load changes nothing but wakes
        // the monitor. 200px wide: no widen, so CSS px and points are 1:1.
        let html = #"<div id="box" style="position:absolute;top:0;left:0;width:200px;height:300px;background:#00c000"><img id="late0" alt="" style="position:absolute;top:0;left:0;width:1px"></div>"#
        let (hosted, _, scale) = try await hostSizedBox(html)
        defer { hosted.tearDown() }
        let webView = hosted.webView
        try #require(scale == 1, "the block was scaled (\(scale)), so the heights below are not 1:1")
        let heightA = Double(webView.bounds.height)

        // B: the block grows and the disclosure producer posts it.
        _ = await CanaryKit.eval(webView, """
            document.getElementById('box').style.height = '500px';
            \(_postDisclosureHeightJS)
            'posted';
            """, in: RenderContentWorld.isolated)
        let atB = await CanaryKit.waitUntil(5) {
            hosted.window.layoutIfNeeded()
            return abs(Double(webView.bounds.height) - 500) <= 1
        }
        try #require(atB, "the disclosure post did not take the card to 500pt (it is \(webView.bounds.height)pt)")

        // Back to A: the block shrinks and an image settles.
        _ = await CanaryKit.eval(webView, "document.getElementById('box').style.height = '300px'; 'shrunk'")
        _ = await CanaryKit.eval(webView, "document.getElementById('late0').setAttribute('src', '\(absoluteLayoutOnePixelPNG)'); 'swapped'")
        let backAtA = await CanaryKit.waitUntil(5) {
            hosted.window.layoutIfNeeded()
            return abs(Double(webView.bounds.height) - heightA) <= 1
        }
        #expect(backAtA, "card is \(webView.bounds.height)pt; the block is back to \(heightA)pt")
    }

    /// A quote inside an absolutely positioned block: the body stays empty, so only the toggle's
    /// own height post can resize the card, and each click must reach the app as the user's
    /// disclosure with the matching height.
    @Test("Clicking a quote toggle in an empty-bodied email resizes the card as the user's disclosure")
    func quoteToggleResizesTheCard() async throws {
        var disclosureSignals = 0
        let quotedLines = (0..<8)
            .map { "<p>Quoted line \($0): placeholder text long enough to change the block's height.</p>" }
            .joined()
        let html = #"<div id="box" style="position:absolute;top:0;left:0;width:300px">"#
            + "<p>Placeholder reply stays visible.</p><div>-----Original Message-----</div>"
            + "<div>From: Placeholder &lt;someone@example.com&gt;</div>" + quotedLines + "</div>"
        let (hosted, collapsed, _) = try await hostSizedBox(html, onUserDisclosureToggle: { disclosureSignals += 1 })
        defer { hosted.tearDown() }
        let webView = hosted.webView
        try #require(await CanaryKit.eval(webView, "String(!!document.querySelector('#box .tm-quote-wrapper.tm-collapsed'))",
                                          in: RenderContentWorld.isolated) == "true",
                     "the quote was not collapsed inside the block")
        #expect(await CanaryKit.eval(webView, "String(document.body.getBoundingClientRect().height)") == "0")
        let collapsedHeight = Double(webView.bounds.height)

        // Expand: one tagged post, and the card holds the grown block.
        _ = await CanaryKit.eval(webView, "document.querySelector('#box .tm-quote-toggle').click(); 'clicked'", in: RenderContentWorld.isolated)
        let expandedSignal = await CanaryKit.waitUntil(5) { disclosureSignals >= 1 }
        #expect(expandedSignal, "expanding never reached the app as the user's disclosure")
        let expanded = try await waitForBoxToGrow(webView, from: collapsed, by: 150)
        let (_, scale, heldExpanded) = try await waitForCardToHold(hosted, "box", tries: 200)
        #expect(heldExpanded, "card is \(webView.bounds.height)pt tall; the expanded block ends at \(expanded.bottom * scale)pt")
        #expect(await CanaryKit.eval(webView, "String(document.body.getBoundingClientRect().height)") == "0")

        // Collapse: one more tagged post, and the card shrinks back.
        _ = await CanaryKit.eval(webView, "document.querySelector('#box .tm-quote-toggle').click(); 'clicked'", in: RenderContentWorld.isolated)
        let collapsedSignal = await CanaryKit.waitUntil(5) { disclosureSignals >= 2 }
        #expect(collapsedSignal, "collapsing never reached the app as the user's disclosure")
        let shrunk = await CanaryKit.waitUntil(5) {
            hosted.window.layoutIfNeeded()
            return abs(Double(webView.bounds.height) - collapsedHeight) <= 1
        }
        #expect(shrunk, "card is \(webView.bounds.height)pt after collapsing; it was \(collapsedHeight)pt collapsed")
        try await Task.sleep(for: .milliseconds(300))
        #expect(disclosureSignals == 2, "each click is one disclosure; got \(disclosureSignals) for two clicks")
    }

    /// A sender's own `<details>` inside an absolutely positioned block: the body stays empty and
    /// no app control is involved, so the toggle itself must wake the monitor, or the opened text
    /// stays below the card for good.
    @Test("Opening and closing a sender's details section in an empty-bodied email resizes the card")
    func detailsToggleResizesTheCard() async throws {
        var disclosureSignals = 0
        let html = #"<div id="box" style="position:absolute;top:0;left:0;width:200px;background:#00c000"><div style="height:100px"></div>"#
            + #"<details id="section"><summary id="summary">Placeholder summary</summary><div style="height:300px">Placeholder details</div></details></div>"#
        let (hosted, closed, _) = try await hostSizedBox(html, onUserDisclosureToggle: { disclosureSignals += 1 })
        defer { hosted.tearDown() }
        let webView = hosted.webView
        try #require(await CanaryKit.eval(webView, "String(document.getElementById('section').open === false)") == "true",
                     "the details section is missing or already open")
        let closedHeight = Double(webView.bounds.height)

        // Witness each toggle event, so a pass means the section really opened and closed.
        _ = await CanaryKit.eval(webView, """
            window.__tmTestToggles = 0;
            document.getElementById('section').addEventListener('toggle', function () { window.__tmTestToggles += 1; });
            'listening';
            """, in: RenderContentWorld.isolated)
        func toggles() async -> String {
            await CanaryKit.eval(webView, "String(window.__tmTestToggles)", in: RenderContentWorld.isolated)
        }

        // Open: the block grows while the body stays empty, and the card holds it.
        _ = await CanaryKit.eval(webView, "document.getElementById('summary').click(); 'clicked'")
        var fired = await toggles()
        for _ in 0..<200 where fired != "1" {
            try await Task.sleep(for: .milliseconds(25))
            fired = await toggles()
        }
        try #require(fired == "1", "the section never fired 'toggle' on opening")
        let opened = try await waitForBoxToGrow(webView, from: closed, by: 250)
        #expect(await CanaryKit.eval(webView, "String(document.body.getBoundingClientRect().height)") == "0",
                "the body must stay empty, or its own size observer would carry the change")
        let (_, scale, held) = try await waitForCardToHold(hosted, "box", tries: 200)
        #expect(held, "card is \(webView.bounds.height)pt tall; the opened block ends at \(opened.bottom * scale)pt")

        // Close: the card shrinks back to the closed height.
        _ = await CanaryKit.eval(webView, "document.getElementById('summary').click(); 'clicked'")
        let shrunk = await CanaryKit.waitUntil(5) {
            hosted.window.layoutIfNeeded()
            return abs(Double(webView.bounds.height) - closedHeight) <= 1
        }
        let closingToggles = await toggles()
        #expect(closingToggles == "2", "the section never fired 'toggle' on closing")
        #expect(shrunk, "card is \(webView.bounds.height)pt after closing; it was \(closedHeight)pt closed")
        #expect(disclosureSignals == 0, "a sender's details section is not the app's quote or invite control")
    }
}
