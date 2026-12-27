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
            case .attachedEmailSheet: AnyView(EmlAttachmentPreview(html: html, filename: "attached.eml", nestedAttachments: [], listFiles: nil, parentMessage: email, onDismiss: {}))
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

    @Test("A wide email is whole in every position of the phone", arguments: [Place.emailScreen, .chatCard])
    func aWideEmailIsWhole(_ place: Place) async throws {
        try await withPage(place, html: Self.report) { page in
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
    @Test("The quote of a reply stays as it was opened when the phone is turned")
    func aQuoteStaysAsItWas() async throws {
        try await withPage(.composeQuote, html: Self.report) { page in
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
