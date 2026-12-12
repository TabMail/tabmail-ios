/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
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
    // card shows the document from its top, and the block ends at 300px there. The block sits
    // inside a wrapper, so the text read adds only its text line, not its box (it adds the boxes
    // of body's direct children only): the element walk's coordinates are what this case pins.
    AbsoluteLayoutMeasureCase(
        name: "a body pushed down by a sender margin does not cut off the block",
        html: #"<style>body{margin-top:40px !important}</style><div id="wrap"><div id="block" style="position:absolute;top:100px;left:0;width:200px;height:200px;background:#00c000">Placeholder block</div></div>"#,
        ready: "block",
        premise: "(function () { var r = document.createRange(); r.selectNodeContents(document.body); return String(document.body.getBoundingClientRect().top >= 40 && r.getBoundingClientRect().bottom + 40 < document.getElementById('block').getBoundingClientRect().bottom); })()",
        expected: "String(Math.ceil(document.getElementById('block').getBoundingClientRect().bottom + scrollY))"),
    // The measure reads boxes, not paint: a block cut off by its parent's overflow still counts
    // in full. The cost is blank space under the parent; the measure never cuts content off.
    AbsoluteLayoutMeasureCase(
        name: "a block clipped by its parent still counts in full, so nothing is ever cut off",
        html: #"<div id="clipper" style="position:absolute;top:0;left:0;width:200px;height:300px;overflow:hidden"><div id="inner" style="position:absolute;top:250px;left:0;width:200px;height:400px;background:#00c000">Placeholder clipped</div></div>"#,
        ready: "inner",
        premise: "String(document.getElementById('inner').getBoundingClientRect().bottom > document.getElementById('clipper').getBoundingClientRect().bottom + 100)",
        expected: "String(Math.ceil(document.getElementById('inner').getBoundingClientRect().bottom + scrollY))"),
    // An element box with no area adds nothing: an empty positioned marker (0px tall) and a
    // 0px-wide strut both reach below the block, and neither stretches the card. They sit
    // inside a wrapper, so only the element walk sees them (the text read adds the boxes of
    // body's direct children only).
    AbsoluteLayoutMeasureCase(
        name: "positioned boxes with no area add nothing below the content",
        html: #"<div id="wrap"><div id="block" style="position:absolute;top:0;left:0;width:200px;height:200px;background:#00c000">Placeholder block</div><div id="marker" style="position:absolute;top:600px;left:0;width:200px"></div><div id="strut" style="position:absolute;top:0;left:0;width:0;height:900px"></div></div>"#,
        ready: "strut",
        premise: "(function () { var b = document.getElementById('block').getBoundingClientRect(), m = document.getElementById('marker').getBoundingClientRect(), s = document.getElementById('strut').getBoundingClientRect(); return String(document.body.scrollHeight === 0 && m.height === 0 && m.width > 0 && m.top > b.bottom && s.width === 0 && s.height > 0 && s.bottom > b.bottom); })()",
        expected: "String(Math.ceil(document.getElementById('block').getBoundingClientRect().bottom + scrollY))"),
    // Text that overflows a fixed-height block has no element box of its own: the block's box
    // ends at 20px, so only the text read reaches the last line.
    AbsoluteLayoutMeasureCase(
        name: "text overflowing a fixed-height block counts to its last line",
        html: #"<div id="block" style="position:absolute;top:0;left:0;width:120px;height:20px;font-size:16px;line-height:20px">Placeholder text that wraps onto several lines in this narrow fixed-height block and overflows it</div>"#,
        ready: "block",
        premise: "(function () { var r = document.createRange(); var t = document.getElementById('block').firstChild; r.setStart(t, t.length - 1); r.setEnd(t, t.length); return String(r.getBoundingClientRect().bottom > document.getElementById('block').getBoundingClientRect().bottom + 40); })()",
        expected: "(function () { var r = document.createRange(); var t = document.getElementById('block').firstChild; r.setStart(t, t.length - 1); r.setEnd(t, t.length); return String(Math.ceil(r.getBoundingClientRect().bottom + scrollY)); })()"),
    // The content of a closed <details> is still laid out, so it counts while closed: opening
    // it can never put text below the card. The cost is blank space while it is closed.
    AbsoluteLayoutMeasureCase(
        name: "a closed details section counts its hidden content, so opening it cuts nothing off",
        html: #"<div style="position:absolute;top:0;left:0;width:200px"><div style="height:100px"></div><details id="section"><summary>Placeholder summary</summary><div id="hidden" style="height:300px">Placeholder details</div></details></div>"#,
        ready: "section",
        premise: "String(document.getElementById('section').open === false)",
        expected: "String(Math.ceil(document.getElementById('hidden').getBoundingClientRect().bottom + scrollY))"),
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

/// The clipped report fixture's page width (its `width:720px`).
private let clippedReportPageWidth: Double = 720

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

    /// The full-document form of the report export. The outer positioned wrapper holds only the
    /// mail service's inline 1x1 open-tracking image besides the absolute page, so it is one line
    /// tall and about 1px wide, and the 720px page clips its nowrap lines. The block glyphs in the
    /// first line give the snapshot solid glyph interiors to sample at either page scale.
    private nonisolated static let clippedReport = #"""
        <!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Transitional//EN" "http://example.com/xhtml1-transitional.dtd"><HTML><style>
        div.crystalstyle div {position:absolute;z-index:25}
        div.crystalstyle a {text-decoration:none}
        div.crystalstyle a img {border-style:none;border-width:0}
        div.crystalstyle div.tbg {background:url("js/dhtmllib/images/transp.gif") repeat-x repeat-y}
        .fc-0 {font-size:11pt;color:#000000;font-family:"Calibri";font-weight:normal}
        .fc-1 {font-size:10pt;color:#000000;font-family:"Arial";font-weight:normal}
        .fc-4 {font-size:11pt;color:#0563C1;font-family:"Calibri";font-weight:normal;text-decoration:underline !important}
        .ad-0 {border-color:#000000;border-left-width:0px;border-right-width:0px;border-top-width:0px;border-bottom-width:0px}
        </style>
        <TITLE>Placeholder Report Viewer</TITLE>
        <BODY BGCOLOR="FFFFFF" LEFTMARGIN=31 TOPMARGIN=31>
        <Div class="crystalstyle" style="position:absolute;top:31px;left:31px;">
        <div id="report-page" class="crystalstyle" style="margin-top:16px;margin-bottom:16px;margin-left:48px;margin-right:48px;top:0px;left:0px;width:720px;height:1023px;overflow:hidden;">
        <div id="PageHeaderSection8" style="z-index:3;top:0px;left:0px;width:720px;height:46px;"></div>
        <div id="DetailSection2" style="z-index:3;top:46px;left:0px;width:720px;height:105px;"></div>
        <div id="Text2-0" class="ad-0" style="top:86px;left:0px;width:720px;height:63px;">
        <p style="position:relative;padding-left:1px;margin:0px;white-space:nowrap;"><span style="position:relative;display:block;line-height:24px;"><span id="report-ink" class="fc-0" style="font-size:18px;">████████████████████████████████████</span></span></p>
        </div>
        <div class="ad-0" style="top:162px;left:0px;width:720px;height:63px;">
        <p style="position:relative;padding-left:1px;margin:0px;white-space:nowrap;"><span style="position:relative;display:block;line-height:18px;"><span class="fc-1">Placeholder details for the report page, with a long line of text that extends beyond the visible card.</span></span></p>
        <p style="position:relative;padding-left:1px;margin:0px;white-space:nowrap;"><span style="position:relative;display:block;line-height:18px;"><span class="fc-4">Placeholder reference line for the report page, with another long line of text that extends across the page.</span></span></p>
        </div>
        <div id="report-last" class="ad-0" style="top:995px;left:0px;width:720px;height:28px;">
        <p style="position:relative;padding-left:1px;margin:0px;white-space:nowrap;"><span style="position:relative;display:block;line-height:18px;"><span class="fc-0">Placeholder last report line</span></span></p>
        </div>
        </div>
        <img src="https://example.com/open.gif" alt="" width="1" height="1" border="0" style="height:1px !important;width:1px !important;border-width:0 !important;margin-top:0 !important;margin-bottom:0 !important;margin-right:0 !important;margin-left:0 !important;padding:0 !important">
        </div>
        </BODY></HTML>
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
    /// revealed (the initial about:blank is not). A paint check can wait for the element
    /// alone so it can diagnose a document that stays hidden.
    private func host(_ html: String, ready id: String,
                      userInterfaceStyle: UIUserInterfaceStyle = .light,
                      waitForReveal: Bool = true,
                      onUserDisclosureToggle: @escaping () -> Void = {}) async throws -> HostedRenderView {
        let render = await HostedRenderView(html: html, headerId: "abs-layout-\(UUID().uuidString)",
                                            userInterfaceStyle: userInterfaceStyle,
                                            onUserDisclosureToggle: onUserDisclosureToggle)
        let hosted = try #require(render)
        let revealCheck = waitForReveal ? " && getComputedStyle(document.documentElement).opacity === '1'" : ""
        var ready = false
        for _ in 0..<400 where !ready {
            ready = await CanaryKit.eval(hosted.webView, """
                String(!!document.getElementById('\(id)')\(revealCheck))
                """, in: RenderContentWorld.isolated) == "true"
            if !ready { try await Task.sleep(for: .milliseconds(25)) }
        }
        if !ready { hosted.tearDown() }
        try #require(ready, "the email was never loaded and revealed")
        return hosted
    }

    /// Waits until the card is tall enough to hold element `id` at WebKit's own page scale
    /// (`scrollView.zoomScale`, points per CSS px as painted, not the fit's bookkeeping) and the
    /// card's height, the scale and the element's box have stopped changing, and returns that box,
    /// the scale, and whether the card got there. The page can be fitted more than once after it is
    /// shown, and an earlier fit can leave a smaller scale for a moment (0.504 before the final
    /// 0.532 for the report) under which the card already holds the element, so the first reading
    /// that holds it is not always the final layout (ios#1715).
    private func waitForCardToHold(_ hosted: HostedRenderView, _ id: String, tries: Int = 400,
                                   steadyReadings: Int = 10) async throws -> (box: Box, scale: Double, held: Bool) {
        let webView = hosted.webView
        var b = try await box(webView, id)
        var scale = Double(webView.scrollView.zoomScale)
        var previous: (height: Double, scale: Double, box: [Double])?
        var steady = 0
        for _ in 0..<tries {
            hosted.window.layoutIfNeeded()
            b = try await box(webView, id)
            scale = Double(webView.scrollView.zoomScale)
            let height = Double(webView.bounds.height)
            let now = (height: height, scale: scale, box: [b.left, b.top, b.right, b.bottom])
            if let previous, previous == now { steady += 1 } else { steady = 0 }
            previous = now
            if height >= b.bottom * scale - 1 && steady >= steadyReadings { return (b, scale, true) }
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

    /// The report can have the full height of its page while the card still looks empty.
    /// Sample the ink inside the visible width, beside an empty row of the same text block.
    @Test("A clipped report paints visible text in light and dark mode",
          arguments: [UIUserInterfaceStyle.light, .dark])
    func clippedReportPaintsVisibleText(_ style: UIUserInterfaceStyle) async throws {
        let hosted = try await host(Self.clippedReport, ready: "report-ink", userInterfaceStyle: style,
                                    waitForReveal: false)
        defer { hosted.tearDown() }
        let webView = hosted.webView
        let (last, scale, held) = try await waitForCardToHold(hosted, "report-last")

        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        let backdrop = UIColor(Theme.cardBackground).resolvedColor(with: webView.traitCollection)
        let resolved = backdrop.getRed(&r, green: &g, blue: &b, alpha: &a)
        try #require(resolved, "the card backdrop could not be read as RGBA")
        let backdropRGBA = [r, g, b, a].map { Int(($0 * 255).rounded()) }

        // The snapshot keeps WebKit's transparency. Compare the colours the reader sees
        // over the card, using the premultiplied RGB values returned by pixel(_:_:x:y:).
        func luminance(_ rgba: [UInt8]) -> Double {
            let uncovered = Double(255 - Int(rgba[3])) / 255
            let linear = (0..<3).map { channel in
                let value = (Double(rgba[channel]) + Double(backdropRGBA[channel]) * uncovered) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }

        var inkPixels: [[UInt8]] = []
        var backgroundPixels: [[UInt8]] = []
        var maxContrast = 1.0
        var visible = false
        for _ in 0..<40 {
            hosted.window.layoutIfNeeded()
            let line = try await box(webView, "report-ink")
            let zoom = Double(webView.scrollView.zoomScale)
            let width = Double(webView.bounds.width)
            let height = Double(webView.bounds.height)
            let left = max(0, line.left * zoom)
            let right = min(width, line.right * zoom)
            let top = max(0, line.top * zoom)
            let bottom = min(height, line.bottom * zoom)
            let blankY = (line.bottom + 6) * zoom
            if right > left, bottom > top, blankY < height {
                let snapshot = try await webView.takeSnapshot(configuration: nil)
                let cgImage = snapshot.cgImage
                let image = try #require(cgImage)
                inkPixels.removeAll()
                backgroundPixels.removeAll()
                maxContrast = 1
                for column in 1...7 {
                    let x = left + (right - left) * Double(column) / 8
                    let background = try pixel(image, webView, x: x, y: blankY)
                    backgroundPixels.append(background)
                    let backgroundLight = luminance(background)
                    for fraction in [0.25, 0.5, 0.75] {
                        let y = top + (bottom - top) * fraction
                        let ink = try pixel(image, webView, x: x, y: y)
                        inkPixels.append(ink)
                        let inkLight = luminance(ink)
                        let contrast = (max(inkLight, backgroundLight) + 0.05) / (min(inkLight, backgroundLight) + 0.05)
                        maxContrast = max(maxContrast, contrast)
                    }
                }
                if maxContrast >= 3 {
                    let opacity = await CanaryKit.eval(webView, "getComputedStyle(document.documentElement).opacity")
                    visible = opacity == "1"
                    if visible { break }
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        var diagnostics = ""
        if !held || !visible {
            let state = await CanaryKit.eval(webView, """
                (function () {
                    const line = document.getElementById('report-ink');
                    const css = getComputedStyle(line);
                    const ancestors = [];
                    for (let el = line; el; el = el.parentElement) {
                        const s = getComputedStyle(el);
                        ancestors.push({ tag: el.tagName, id: el.id, background: s.backgroundColor,
                                         opacity: s.opacity, visibility: s.visibility, overflowX: s.overflowX });
                    }
                    return JSON.stringify({ rect: line.getBoundingClientRect().toJSON(),
                                            color: css.color, opacity: css.opacity, visibility: css.visibility,
                                            ancestors: ancestors,
                                            htmlOpacity: getComputedStyle(document.documentElement).opacity,
                                            viewportScale: window.visualViewport?.scale });
                })()
                """)
            diagnostics = """
                \(style) appearance, \(webView.bounds.width)x\(webView.bounds.height)pt card
                Lowest block ends at \(last.bottom * scale)pt
                \(state)
                Ink RGBA: \(inkPixels)
                Effective background at the sampled columns: blank-row snapshot RGBA \(backgroundPixels)
                over card RGBA \(backdropRGBA). Maximum contrast: \(maxContrast):1.
                """
        }
        #expect(held, "the card did not hold the lowest text block. \(diagnostics)")
        #expect(visible, "no sampled glyph reached 3:1 contrast on the revealed page. \(diagnostics)")

        // Light and dark lay out the same page, so this check does not depend on colour: the
        // report's page keeps its own width and fits inside the card. Before the fix the
        // wrapper's width cap left it 0px wide at 1.0x in both styles; the light snapshot
        // only looked right because it held black text painted before the cap applied.
        let page = try await box(webView, "report-page")
        let pageZoom = Double(webView.scrollView.zoomScale)
        let pageWidth = page.right - page.left
        let cardWidth = Double(webView.bounds.width)
        let keepsWidth = pageWidth >= clippedReportPageWidth - 1
        let fitsCard = page.right * pageZoom <= cardWidth + 1
        let pageState = "\(style) appearance: page \(pageWidth)px wide, right edge \(page.right * pageZoom)pt at zoom \(pageZoom), card \(cardWidth)pt"
        #expect(keepsWidth, "the report page lost its \(clippedReportPageWidth)px width. \(pageState)")
        #expect(fitsCard, "the report page runs past the card's right edge. \(pageState)")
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
    /// follow them with one re-read, not one full walk per image. The burst is dispatched in one
    /// turn so the expected count is exact (the real load and error paths, and the card following
    /// them, are `lateImageResizesTheCard`). A load event from anything but an image is not an
    /// image settling and reads nothing.
    @Test("A burst of image settles re-reads the height once, a later settle once more, and a non-image load not at all")
    func imageBurstReadsOnce() async throws {
        let count = 8
        let (hosted, _, _) = try await hostSizedBox(Self.lateImages(count, alt: "", width: 50))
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
        func reads() async -> String {
            await CanaryKit.eval(webView, "String(window.__tmTestMeasureCount)", in: RenderContentWorld.isolated)
        }

        _ = await CanaryKit.eval(webView, "document.getElementById('box').dispatchEvent(new Event('load')); 'dispatched'")
        try await Task.sleep(for: .milliseconds(300))
        let afterBlock = await reads()
        #expect(afterBlock == "0", "a load event from a block is not an image settling (\(afterBlock) reads)")

        // Eight image settles in one turn share one pending re-read.
        _ = await CanaryKit.eval(webView, """
            for (var i = 0; i < \(count); i++) document.getElementById('late' + i).dispatchEvent(new Event('load'));
            'dispatched';
            """)
        try await Task.sleep(for: .milliseconds(300))
        let afterBurst = await reads()
        #expect(afterBurst == "1", "\(count) image settles in one turn took \(afterBurst) height reads")

        // The slot cleared when that read ran, so a later settle gets its own.
        _ = await CanaryKit.eval(webView, "document.getElementById('late0').dispatchEvent(new Event('load')); 'dispatched'")
        try await Task.sleep(for: .milliseconds(300))
        let afterLater = await reads()
        #expect(afterLater == "2", "a later settle took the count from 1 to \(afterLater)")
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
}
