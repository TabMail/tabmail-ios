/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import Testing
import UIKit
import WebKit
@testable import TabMail

/// The heights a loaded page reports to the app, each as height/layout width. Every message goes on to the app.
@MainActor
private final class HeightReports: NSObject, WKScriptMessageHandler {
    private let app: any WKScriptMessageHandler
    private(set) var reported: [String] = []

    init?(on webView: WKWebView) {
        guard let app = webView.navigationDelegate as? any WKScriptMessageHandler else { return nil }
        self.app = app
        super.init()
        let controller = webView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: "heightChanged", contentWorld: RenderContentWorld.isolated)
        controller.add(self, contentWorld: RenderContentWorld.isolated, name: "heightChanged")
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        // The re-reads after a page was scaled name their source; they are sent whether the height is new or not.
        if let body = message.body as? [String: Any], body["source"] == nil,
           let height = body["h"] as? Double, let width = body["vp"] as? Double {
            reported.append("\(Int(height))/\(Int(width))")
        }
        app.userContentController(controller, didReceive: message)
    }
}

/// The card of an email is as high as the page says, at the scale the page's layout width gives. A turned
/// phone can change that scale and leave the page's own height as it was.
@Suite("An email is whole after the phone is turned", .serialized, .processGlobalState)
@MainActor
struct EmailHeightAfterTurnTests {
    enum Place: String, Sendable, CaseIterable {
        case emailScreen, chatCard, attachedEmailSheet, composeQuote
    }

    /// Laid out in fixed boxes, as exported reports are: 1030 high at every width, and 720 wide.
    private nonisolated static let report = """
        <style>div.report div { position: absolute; }</style><div class="report">
        <div style="top:0px;left:0px;width:720px;height:130px;"><div style="top:20px;left:0px;width:300px;height:24px;">Placeholder report title</div>
        <div style="top:20px;left:600px;width:110px;height:24px;">Page 1</div></div>
        <div style="top:130px;left:0px;width:720px;height:900px;"><div id="last" style="top:860px;left:0px;width:300px;height:30px;">Placeholder last line</div></div></div>
        """

    /// The same with a margin of its own, which the app takes off the card's gutter while the email loads.
    private nonisolated static let reportWithMargin = report.replacingOccurrences(of: "left:0px;width:300px", with: "left:10px;width:300px")

    /// A report whose whole page is one box of a fixed size, which hides what is outside it. The box around it has a
    /// fixed place too and holds nothing else but a tiny image, so it is about 1 wide.
    enum OneBox: String, Sendable, CaseIterable {
        case inAnAbsoluteBox, inAFixedBox
        /// Its least width keeps it wider than the card from the start. At 395 it is narrower than the phone, so
        /// `constrainWidthsJS` leaves it to the fit.
        case withALeastWidth

        var width: Int { self == .withALeastWidth ? 395 : 720 }
        var rightEdge: Int { width - 120 }
        var everyText: String { "title 10,20 300; right \(rightEdge),50 110; last 10,990 300" }
        var html: String {
            """
            <style>div.report div { position: absolute; }</style><div class="report"><div style="top:0px;left:0px;\(self == .inAFixedBox ? "position:fixed;" : "")">
            <div id="page" style="top:0px;left:0px;width:\(width)px;\(self == .withALeastWidth ? "min-width:\(width)px;" : "")height:1030px;overflow:hidden;">
            <div id="title" style="top:20px;left:10px;width:300px;height:24px;">Placeholder report title</div>
            <div id="right" style="top:50px;left:\(rightEdge)px;width:110px;height:24px;">Page 1</div>
            <div id="last" style="top:990px;left:10px;width:300px;height:30px;">Placeholder last line</div></div>
            <img src="data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7" alt="" width="1" height="1"></div></div>
            """
        }
    }

    /// Two boxes the fit must not take for a report's page: one in an ordinary wrapper, wider than the card and narrower
    /// than the phone, and one that isn't shown.
    private nonisolated static let ordinaryBoxes = """
        <div style="position:relative;height:200px;"><div id="box" style="position:absolute;top:0px;left:0px;width:395px;min-width:395px;">\
        Placeholder sentence that is long enough to need more than one line on a phone held upright.</div></div>
        <div style="display:none"><div style="position:absolute;width:395px;">Placeholder hidden</div></div><p id="last">Placeholder last line</p>
        """

    /// Wraps at other places on a phone held sideways, so it is lower there.
    private nonisolated static let letter = "<p>" + (1...14).map {
        "Paragraph \($0). Placeholder sentence that is long enough to wrap on a phone held upright and to take fewer lines on one held sideways."
    }.joined(separator: "</p><p>") + "</p><p id='last'>Placeholder last line</p>"

    private nonisolated static let attachedLetter = "<p>Placeholder text of the email that carries it.</p>"
        + EmlMarker.build(filename: "attached.eml", partSection: "2",
                          envelope: EmlMarker.Envelope(subject: "Placeholder", from: "Ana <ana@example.com>"), bodyHtml: letter)

    private struct ChatCardHost: View {
        let email: MessageHeader
        @State private var isShown = true
        var body: some View {
            Color.clear.sheet(isPresented: $isShown) {
                NavigationStack {
                    MessageDetailView(messageId: email.id, expectedRfc822MessageId: email.rfc822MessageId, asChatCard: true, onChatReplyTag: {})
                }
                .presentationDetents([.fraction(ChatViewLayout.cardHeightFraction)])
            }
            .environment(NavigationStore())
            .environment(\.hasTabMailSession, true)
        }
    }

    /// Zoom, layout width (0 when the page isn't scaled), the card's height and the end of the last line in the page.
    private static func measure(_ webView: WKWebView) async -> [Double] {
        let end = Double(await CanaryKit.eval(webView, "String(document.getElementById('last').getBoundingClientRect().bottom + scrollY)")) ?? 0
        let vp = Double(await CanaryKit.eval(webView, "String(window.__tmLayoutVp || 0)", in: RenderContentWorld.isolated)) ?? 0
        return [Double(webView.scrollView.zoomScale), vp, Double(webView.bounds.height), end]
    }

    /// An email's page in one of the app's screens.
    @MainActor
    private struct Page {
        let place: Place
        let window: UIWindow
        let webView: WKWebView

        /// Waits until the page is right and stays so.
        @discardableResult
        func settles(_ what: String, _ isRight: @MainActor ([Double]) -> Bool) async throws -> [Double] {
            var last: [Double] = []
            var inARow = 0
            for _ in 0..<400 where inARow < 10 {
                window.layoutIfNeeded()
                last = await EmailHeightAfterTurnTests.measure(webView)
                inARow = isRight(last) ? inARow + 1 : 0
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(inARow == 10, "\(place), \(what): card \(webView.bounds.size), zoom, layout width, height, end of text \(last)")
            return last
        }

        /// Scaled to the card, high enough for the last line and not much higher.
        func isWhole(_ now: [Double]) -> Bool {
            let scale = now[1] > 0 ? Double(webView.bounds.width) / now[1] : 1
            let end = now[3] * scale
            return now[3] > 0 && abs(now[0] - scale) < 0.004 && now[2] >= end - 1 && now[2] <= end + 40
        }

        func isAs(_ opened: [Double], _ now: [Double]) -> Bool {
            isWhole(now) && abs(now[0] - opened[0]) < 0.004 && now[1] == opened[1] && abs(now[2] - opened[2]) <= 1
        }

        /// Turns the phone once the page is at rest. A page that was just scaled reads its height again up to 1.5 s
        /// later and sends it whether it is new or not, which would hide a report left out after the turn.
        func turn(_ sideways: Bool) async throws {
            try await Task.sleep(for: .milliseconds(1600))
            window.frame = CGRect(x: 0, y: 0, width: sideways ? 844 : 390, height: sideways ? 390 : 844)
        }

        var isSideways: Bool { webView.bounds.width > 400 }
    }

    private func withPage(_ place: Place, html: String, _ body: @MainActor (Page) async throws -> Void) async throws {
        try await AttachedEmailOpensOnATapTests().withScreen(html: html, files: [], id: "5", kind: .imap, provider: MockEmailProvider(), showing: { email, account in
            switch place {
            case .emailScreen:
                AnyView(NavigationStack { MessageDetailView(messageId: email.id) }.environment(NavigationStore()).environment(\.hasTabMailSession, true))
            case .chatCard: AnyView(ChatCardHost(email: email))
            case .attachedEmailSheet: AnyView(EmlAttachmentPreview(html: html, filename: "attached.eml", nestedAttachments: [], listFiles: nil, parentMessage: email, emailFiles: [], onDismiss: {}))
            case .composeQuote:
                AnyView(NavigationStack { ComposeView(replyTo: email, account: account) }.environment(NavigationStore()).environment(\.hasTabMailSession, true))
            }
        }) { window, controller in
            @MainActor func page() -> WKWebView? {
                let presented = controller.presentedViewController?.view
                return presented.flatMap { HostedRenderView.findWebView($0) } ?? HostedRenderView.findWebView(window)
            }
            window.overrideUserInterfaceStyle = .light
            _ = await CanaryKit.waitUntil(20) { page() != nil }
            let webView = try #require(page(), "the page is on screen")
            try #require(await CanaryKit.waitForInitialLoad(webView), "the email never loaded")
            try await body(Page(place: place, window: window, webView: webView))
        }
    }

    @Test("A wide email is whole in every position of the phone", arguments: [Place.emailScreen, .chatCard], [false, true])
    func aWideEmailIsWhole(_ place: Place, hasMargin: Bool) async throws {
        try await withPage(place, html: hasMargin ? Self.reportWithMargin : Self.report) { page in
            let opened = try await page.settles("opened") { page.isWhole($0) }
            try #require(opened[1] > page.webView.bounds.width, "control: upright the page is scaled down. \(opened)")
            for _ in 0..<2 {
                try await page.turn(true)
                try await page.settles("turned") { page.isSideways && page.isWhole($0) && $0[0] == 1 }
                try await page.turn(false)
                try await page.settles("turned back") { page.isAs(opened, $0) }
            }
            page.window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraLarge
            try await page.settles("larger text") { page.isAs(opened, $0) }
            try await page.turn(true)
            try await page.settles("larger text, turned") { page.isSideways && page.isWhole($0) && $0[0] == 1 }
        }
    }

    /// The texts of a `OneBox` report a reader sees, each with its place and width: a text that is cut off isn't hit.
    private static func textsShown(_ webView: WKWebView) async -> String {
        await CanaryKit.eval(webView, """
            ['title', 'right', 'last'].filter(function (id) {
                var r = document.getElementById(id).getBoundingClientRect();
                var hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
                return !!hit && hit.id === id;
            }).map(function (id) {
                var r = document.getElementById(id).getBoundingClientRect();
                return id + ' ' + Math.round(r.left) + ',' + Math.round(r.top) + ' ' + Math.round(r.width);
            }).join('; ')
            """)
    }

    @Test("A report in one box of a fixed size keeps its text when the phone is turned and turned back", arguments: [Place.emailScreen, .chatCard], OneBox.allCases)
    func aReportInOneBoxKeepsItsText(_ place: Place, _ report: OneBox) async throws {
        try await withPage(place, html: report.html) { page in
            let opened = try await page.settles("opened") { page.isWhole($0) }
            let atOpening = await Self.textsShown(page.webView)
            try #require(atOpening == report.everyText, "\(place), opened")
            try #require(opened[1] >= Double(report.width), "control: upright the page is scaled down. \(opened)")
            for round in 1...2 {
                try await page.turn(true)
                try await page.settles("turned") { page.isSideways && page.isWhole($0) && $0[0] == 1 }
                let turned = await Self.textsShown(page.webView)
                #expect(turned == report.everyText, "\(place), turned, round \(round)")
                try await page.turn(false)
                try await page.settles("turned back") { page.isAs(opened, $0) }
                let turnedBack = await Self.textsShown(page.webView)
                #expect(turnedBack == report.everyText, "\(place), turned back, round \(round)")
            }
        }
    }

    /// The widths of the two boxes of `report` and of the picture in one of them.
    private static func boxesAndPicture(_ webView: WKWebView) async -> String {
        await CanaryKit.eval(webView, """
            Array.prototype.map.call(document.querySelectorAll('.report > div, #late'), function (el) {
                return Math.round(el.getBoundingClientRect().width);
            }).join(' ')
            """)
    }

    @Test("A picture that comes late and sticks out of a report's box is shown whole, also when the phone is turned and turned back",
          arguments: [Place.emailScreen, .chatCard], [1, 2])
    func aLatePictureIsShown(_ place: Place, _ box: Int) async throws {
        let picture = #"<img id="late" data-tmsrc="" alt="" style="position:absolute;top:60px;left:690px;width:300px;height:40px">"#
        let start = box == 1 ? #"<div style="top:20px;left:0px;width:300px;height:24px;">"# : #"<div id="last""#
        let html = Self.report.replacingOccurrences(of: start, with: picture + start)
        try #require(html != Self.report)
        let whole = box == 1 ? "720 300 720" : "720 720 300"
        try await withPage(place, html: html) { page in
            let opened = try await page.settles("opened") { page.isWhole($0) }
            // Its last text ends at 710.
            try #require(opened[1] >= 700 && opened[1] < 990, "control: opened, the page is scaled down for the boxes, not yet for the picture. \(opened)")
            _ = await CanaryKit.eval(page.webView, """
                (function () { var late = document.getElementById('late'); late.removeAttribute('data-tmsrc');
                late.setAttribute('src', 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7'); return ''; })()
                """)
            let arrived = try await page.settles("the picture is there") { page.isWhole($0) && $0[1] >= 990 }
            let widths = await Self.boxesAndPicture(page.webView)
            #expect(widths == whole, "\(place), the picture is there")
            try await page.turn(true)
            try await page.settles("turned") { page.isSideways && page.isWhole($0) }
            let turned = await Self.boxesAndPicture(page.webView)
            #expect(turned == whole, "\(place), turned")
            try await page.turn(false)
            try await page.settles("turned back") { page.isAs(arrived, $0) }
            let turnedBack = await Self.boxesAndPicture(page.webView)
            #expect(turnedBack == whole, "\(place), turned back")
        }
    }

    @Test("A wide box in an ordinary wrapper is narrowed to the card, and the email isn't scaled down for it")
    func anOrdinaryBoxIsNarrowed() async throws {
        try await withPage(.emailScreen, html: Self.ordinaryBoxes) { page in
            try await page.settles("opened") { page.isWhole($0) && $0[1] == 0 }
            let width = Double(await CanaryKit.eval(page.webView, "String(document.getElementById('box').getBoundingClientRect().width)")) ?? 0
            #expect(width > 100 && width <= page.webView.bounds.width + 1, "the box is \(width) wide on a card of \(page.webView.bounds.width)")
        }
    }

    @Test("A long letter is whole in every position of the phone", arguments: [Place.emailScreen, .chatCard, .attachedEmailSheet])
    func aLongLetterIsWhole(_ place: Place) async throws {
        try await withPage(place, html: place == .attachedEmailSheet ? Self.attachedLetter : Self.letter) { page in
            let opened = try await page.settles("opened") { page.isWhole($0) }
            for _ in 0..<2 {
                try await page.turn(true)
                try await page.settles("turned") { page.isSideways && page.isWhole($0) && $0[2] < opened[2] - 50 }
                try await page.turn(false)
                try await page.settles("turned back") { page.isAs(opened, $0) }
            }
        }
    }

    @Test("A turned email reports its height once for each new width, and nothing when neither changed", arguments: [Place.emailScreen, .chatCard])
    func eachWidthIsReportedOnce(_ place: Place) async throws {
        try await withPage(place, html: Self.report) { page in
            let opened = try await page.settles("opened") { page.isWhole($0) }
            let watching = HeightReports(on: page.webView)
            let reports = try #require(watching)
            // Turned back, the app first undoes the old scale and then fits the page. A layout in between reports
            // the page unscaled. The fit's own report follows, so that one may be there or not.
            let unscaled = "1030/\(Int(page.webView.bounds.width))"
            var expected: [String] = []
            for _ in 0..<2 {
                try await page.turn(true)
                try await page.settles("turned") { page.isSideways && page.isWhole($0) }
                // Turned, the email fits as it is: its layout width is the card's.
                expected.append("1030/\(Int(page.webView.bounds.width))")
                try await page.turn(false)
                try await page.settles("turned back") { page.isAs(opened, $0) }
                expected.append("1030/\(Int(opened[1]))")
            }
            for _ in 0..<5 { _ = await CanaryKit.eval(page.webView, "window.__tmReportHeight(); ''", in: RenderContentWorld.isolated) }
            try await Task.sleep(for: .milliseconds(300))
            #expect(reports.reported.filter { $0 != unscaled } == expected, "\(reports.reported)")
        }
    }

    /// The email a reply quotes isn't fitted again when the phone is turned.
    @Test("The quote of a reply stays as it was opened when the phone is turned", arguments: [false, true])
    func aQuoteStaysAsItWas(hasMargin: Bool) async throws {
        try await withPage(.composeQuote, html: hasMargin ? Self.reportWithMargin : Self.report) { page in
            let opened = try await page.settles("opened") { page.isWhole($0) }
            for _ in 0..<2 {
                try await page.turn(true)
                try await page.settles("turned") { page.isSideways && abs($0[0] - opened[0]) < 0.004 && $0[2] >= $0[3] * $0[0] - 1 }
                try await page.turn(false)
                try await page.settles("turned back") { page.isAs(opened, $0) }
            }
        }
    }
}
