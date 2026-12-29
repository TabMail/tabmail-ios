/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import Testing
import UIKit
import WebKit
@testable import TabMail

/// What comes first when an email opens.
enum CardLoadOrder: String, Sendable, CaseIterable {
    /// The card has its final width before the email is first fitted.
    case widensFirst
    /// The email is fitted, the card widens, and the app notices before the load ends.
    case noticedBeforeTheEnd
    /// The email is fitted, the card widens, and the load ends before the app notices.
    case endsBeforeNoticed
    /// The margin comes first, and the app looks at the card for it. The email is fitted only then, just before
    /// the layout that widens the card. The load ends right after that layout, so nothing makes the app look again.
    case fittedAsItWidens
    /// The email is fitted and the load ends, and only then the card widens.
    case endsBeforeWidening
}

/// Every pass of the fit that measured the page, by the card's width it measured for. A call that
/// found the page fitted already did nothing and isn't in the list.
@MainActor
private enum FitLog {
    static func install(in webView: WKWebView) {
        webView.configuration.userContentController.addUserScript(WKUserScript(source: """
            (function () {
                var done = false, widths = [];
                window.__tmFitWidthsForTest = widths;
                Object.defineProperty(window, '__tmFitDone', {
                    get: function () { return done; },
                    set: function (value) { done = value; if (window.__tmDeviceWidth) widths.push(window.__tmDeviceWidth); }
                });
            })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: RenderContentWorld.isolated))
    }

    static func widths(_ webView: WKWebView) async -> [Int] {
        let list = await CanaryKit.eval(webView, "window.__tmFitWidthsForTest.join(',')", in: RenderContentWorld.isolated)
        return list.split(separator: ",").compactMap { Int($0) }
    }
}

/// Stands between the web view and the app's coordinator and hands the page's messages and the end
/// of the load over in an order the test chooses. Everything else goes straight to the coordinator.
@MainActor
private final class LoadOrder: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    /// Used on the main thread only, as WebKit's own calls are.
    private nonisolated(unsafe) let coordinator: any WKNavigationDelegate & WKScriptMessageHandler
    private let controller: WKUserContentController
    private let order: CardLoadOrder
    private weak var webView: WKWebView?
    private var held: [WKScriptMessage] = []
    private var heldGutter: WKScriptMessage?
    private var heldFit: WKScriptMessage?
    private var heldEnd: WKNavigation?
    private var endHandedOver = false
    private var ended = false
    private var handsOverAtOnce = false
    private(set) var widthAtFirstFit: CGFloat?
    private(set) var fitsBeforeTheFirst: [Int] = []

    init?(_ webView: WKWebView, _ order: CardLoadOrder) {
        guard let coordinator = webView.navigationDelegate as? any WKNavigationDelegate & WKScriptMessageHandler else { return nil }
        self.coordinator = coordinator
        self.controller = webView.configuration.userContentController
        self.order = order
        self.webView = webView
        super.init()
        for channel in ["heightChanged", "gutterAdjust"] {
            controller.removeScriptMessageHandler(forName: channel, contentWorld: RenderContentWorld.isolated)
            controller.add(self, contentWorld: RenderContentWorld.isolated, name: channel)
        }
        webView.navigationDelegate = self
    }

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || coordinator.responds(to: selector)
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        coordinator
    }

    private func fitFirst(_ webView: WKWebView) {
        guard let heldFit else { return }
        widthAtFirstFit = webView.bounds.width
        pass(heldFit)
    }

    private func pass(_ message: WKScriptMessage) { coordinator.userContentController(controller, didReceive: message) }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if handsOverAtOnce { return pass(message) }
        let asksForFit = (message.body as? [String: Any])?["requestFit"] as? Bool == true
        if asksForFit {
            heldFit = message
        } else if message.name == "gutterAdjust" {
            heldGutter = message
        } else {
            held.append(message)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // The next email in the same card is played by an order of its own, which hands its messages and its end over here.
        if handsOverAtOnce {
            coordinator.webView?(webView, didFinish: navigation)
            return
        }
        heldEnd = navigation
        ended = true
    }

    /// Hands over the first fit request only, as when the email is closed before the rest arrives.
    func playFirstFit() async throws {
        let webView = try #require(webView)
        let arrived = await CanaryKit.waitUntil(CanaryKit.loadTimeout) { heldGutter != nil && heldFit != nil && ended }
        try #require(arrived, "the page never sent its margin, its first fit request and the end of the load")
        pass(try #require(heldFit))
        _ = await CanaryKit.eval(webView, "1", in: RenderContentWorld.isolated)
    }

    /// Hands over the margin only: the next layout of a screen that is still open widens the card.
    func playMargin() throws { pass(try #require(heldGutter)) }

    /// Hands everything over in the chosen order; `wide` is the width the card must reach.
    func play(in window: UIWindow, wide: CGFloat) async throws {
        let webView = try #require(webView)
        func widen() async throws {
            let gutter = try #require(heldGutter)
            var watches: [NSKeyValueObservation] = []
            if order == .fittedAsItWidens {
                let beforeNewWidth: @Sendable () -> Void = { [weak self] in
                    MainActor.assumeIsolated { if let self, self.widthAtFirstFit == nil { self.fitFirst(webView) } }
                }
                watches = [webView.observe(\.frame, options: .prior) { _, change in if change.isPrior { beforeNewWidth() } },
                           webView.observe(\.bounds, options: .prior) { _, change in if change.isPrior { beforeNewWidth() } }]
            }
            defer { watches.forEach { $0.invalidate() } }
            pass(gutter)
            // SwiftUI looks at the card again in the turn after its layout, so a load that ends before that ends
            // in the turn of the layout. Never inside it: WebKit tells the app in a turn of its own.
            let endsWithIt = order == .endsBeforeNoticed || order == .fittedAsItWidens
            let widened = await CanaryKit.waitUntil {
                let before = webView.bounds.width
                window.layoutIfNeeded()
                guard webView.bounds.width == wide else { return false }
                if endsWithIt, before != wide {
                    endHandedOver = true
                    coordinator.webView?(webView, didFinish: heldEnd)
                }
                return true
            }
            try #require(widened, "the card stayed \(webView.bounds.width)pt wide")
        }
        func passHeld() {
            let messages = held
            held = []
            messages.forEach(pass)
        }
        func firstHeight() async throws {
            let fitted = await CanaryKit.waitUntil { held.contains { ($0.body as? [String: Any])?["h"] != nil } }
            try #require(fitted, "the first fit sent no height")
        }
        let arrived = await CanaryKit.waitUntil(CanaryKit.loadTimeout) { heldGutter != nil && heldFit != nil && ended }
        try #require(arrived, "the page never sent its margin, its first fit request and the end of the load")
        switch order {
        case .widensFirst:
            try await widen()
            fitsBeforeTheFirst = await FitLog.widths(webView)
            fitFirst(webView)
        case .fittedAsItWidens:
            try await widen()
            // A card that doesn't widen has no such layout.
            if widthAtFirstFit == nil { fitFirst(webView) }
        case .noticedBeforeTheEnd, .endsBeforeNoticed, .endsBeforeWidening:
            fitFirst(webView)
            // The fit's script has run once a later script answers.
            _ = await CanaryKit.eval(webView, "1", in: RenderContentWorld.isolated)
            if order != .endsBeforeWidening { try await widen() }
        }
        if order == .noticedBeforeTheEnd {
            // On the app without the fit in the layout, the first height is what makes it notice the wider card.
            try await firstHeight()
            passHeld()
            var noticed = false
            for _ in 0..<400 where !noticed {
                noticed = await FitLog.widths(webView).contains(Int(wide))
                if !noticed { try await Task.sleep(for: .milliseconds(25)) }
            }
            try #require(noticed, "the app didn't notice the wider card")
        }
        if (order == .endsBeforeNoticed || order == .fittedAsItWidens) && wide != widthAtFirstFit {
            try #require(endHandedOver, "the load didn't end in the turn of the layout that widened the card")
        } else {
            coordinator.webView?(webView, didFinish: heldEnd)
        }
        if order == .endsBeforeWidening { try await widen() }
        passHeld()
        // From here on everything arrives as it does in the app.
        handsOverAtOnce = true
    }
}

/// An email whose card can become wider while it loads, because its text has a margin of its own.
struct CardWidensCase: Sendable, CustomTestStringConvertible {
    let name: String
    let html: String
    /// The card's width once the app has taken the email's own margin off its gutter.
    let wide: Int
    /// The page is wider than a phone, so the fit scales it down.
    let scalesDown: Bool
    var dark = false
    var attachedName: String?
    var testDescription: String { name }
}

/// An email is first fitted as soon as its text is laid out, before its load ends. The app also takes
/// the email's own margin off the card's gutter then, which makes the card wider. Whatever comes
/// first, the email has to end up scaled to the card as it is, and no page is fitted more often than
/// that takes (ios#1715).
@Suite("An email is fitted to its card's final width", .serialized, .processGlobalState)
@MainActor
struct EmailFitAfterCardWidensTests {
    /// The card before the app knows the email's margin: the 390pt window without 16pt on each side.
    private nonisolated static let narrow = 358

    private nonisolated static let report = """
        <style>div.report div { position: absolute; }</style><div class="report">
        <div style="top:0px;left:0px;width:720px;height:130px;"><div style="top:20px;left:10px;width:300px;height:24px;">Placeholder report title</div>
        <div style="top:20px;left:600px;width:110px;height:24px;">Page 1</div></div>
        <div style="top:130px;left:0px;width:720px;height:900px;"><div id="last" style="top:860px;left:10px;width:300px;height:30px;">Placeholder last line</div></div></div>
        """

    private nonisolated static func text(margin: Int, table: Bool) -> String {
        let cells = (1...6).map { "<td style='white-space:nowrap'>Placeholder column \($0)</td>" }.joined()
        return "<div style='padding:0 \(margin)px'><p>Placeholder text that is long enough to run over the whole width of the card and on to a second line.</p>"
            + (table ? "<table>\(String(repeating: "<tr>\(cells)</tr>", count: 8))</table>" : "")
            + "<p id='last'>Placeholder last line, also long enough to be as wide as the column that holds it is.</p></div>"
    }

    private nonisolated static let attached = "<p>Placeholder text of the email that carries it.</p>"
        + EmlMarker.build(filename: "attached.eml", partSection: "2",
                          envelope: EmlMarker.Envelope(subject: "Placeholder", from: "Ana <ana@example.com>", to: ["Ben <ben@example.com>"]),
                          bodyHtml: text(margin: 10, table: true))

    nonisolated static let cases: [CardWidensCase] = [
        CardWidensCase(name: "a report laid out in fixed boxes", html: report, wide: 378, scalesDown: true),
        CardWidensCase(name: "a table wider than a phone", html: text(margin: 10, table: true), wide: 378, scalesDown: true),
        CardWidensCase(name: "a table wider than a phone, dark", html: text(margin: 10, table: true), wide: 378, scalesDown: true, dark: true),
        CardWidensCase(name: "an attached email in its sheet", html: attached, wide: 378, scalesDown: false, attachedName: "attached.eml"),
        CardWidensCase(name: "text only", html: text(margin: 12, table: false), wide: 382, scalesDown: false),
        CardWidensCase(name: "text only, dark", html: text(margin: 12, table: false), wide: 382, scalesDown: false, dark: true),
        CardWidensCase(name: "text without a margin of its own", html: text(margin: 0, table: false), wide: narrow, scalesDown: false),
        CardWidensCase(name: "a wide table without a margin of its own", html: text(margin: 0, table: true), wide: narrow, scalesDown: true),
    ]

    private struct Outcome {
        let zoom: Double
        let layoutWidth: Double
        let height: Double
        let lastLineEnds: Double
        let fits: [Int]
    }

    private func host(_ email: CardWidensCase, headerId: String) async throws -> HostedRenderView {
        let render = await HostedRenderView(html: email.html, headerId: headerId, previewFilename: email.attachedName,
                                            userInterfaceStyle: email.dark ? .dark : .light)
        let hosted = try #require(render)
        try #require(hosted.webView.url == nil && !hosted.webView.isLoading, "the load had already begun")
        FitLog.install(in: hosted.webView)
        return hosted
    }

    /// Opens `email` in `order` and leaves it open.
    private func openAndKeep(_ email: CardWidensCase, _ order: CardLoadOrder, headerId: String) async throws -> (HostedRenderView, Outcome) {
        let hosted = try await host(email, headerId: headerId)
        do {
            let outcome = try await load(email, order, in: hosted.window, hosted.webView)
            return (hosted, outcome)
        } catch {
            hosted.tearDown()
            throw error
        }
    }

    /// `start` is the card's width before the app takes this email's margin off its gutter.
    private func load(_ email: CardWidensCase, _ order: CardLoadOrder, from start: Int = narrow,
                      in window: UIWindow, _ webView: WKWebView) async throws -> Outcome {
        let loadOrder = LoadOrder(webView, order)
        let script = try #require(loadOrder)
        try await script.play(in: window, wide: CGFloat(email.wide))
        let firstWidth = Int(script.widthAtFirstFit ?? 0)
        #expect(firstWidth == (order == .widensFirst ? email.wide : start), "the order did not hold")
        #expect(script.fitsBeforeTheFirst.isEmpty, "the page was fitted before it asked for it")
        return try await atRest(window, webView)
    }

    /// The card, its scale and the end of its text once they have stopped changing.
    private func atRest(_ window: UIWindow, _ webView: WKWebView) async throws -> Outcome {
        var last: [Double] = []
        var steady = 0
        for _ in 0..<400 where steady < 20 {
            window.layoutIfNeeded()
            let now = await Self.measure(webView)
            steady = now == last ? steady + 1 : 0
            last = now
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(steady == 20, "the card never came to rest")
        return Outcome(zoom: last[0], layoutWidth: last[1], height: last[2], lastLineEnds: last[3] * last[0], fits: await FitLog.widths(webView))
    }

    /// Zoom, layout width, height and the end of the last line in the page.
    fileprivate static func measure(_ webView: WKWebView) async -> [Double] {
        let end = Double(await CanaryKit.eval(webView, "String(document.getElementById('last').getBoundingClientRect().bottom + scrollY)")) ?? 0
        let vp = Double(await CanaryKit.eval(webView, "String(window.__tmLayoutVp || 0)", in: RenderContentWorld.isolated)) ?? 0
        return [Double(webView.scrollView.zoomScale), vp, Double(webView.bounds.height), end]
    }

    private func open(_ email: CardWidensCase, _ order: CardLoadOrder, headerId: String = "card-widens-\(UUID().uuidString)") async throws -> Outcome {
        let (hosted, outcome) = try await openAndKeep(email, order, headerId: headerId)
        hosted.tearDown()
        return outcome
    }

    private func expectSame(_ one: Outcome, _ other: Outcome, _ what: String) {
        let both = "\(what): \(one) and \(other)"
        #expect(abs(one.zoom - other.zoom) < 0.004, "\(both)")
        #expect(abs(one.height - other.height) <= 1, "\(both)")
        #expect(abs(one.lastLineEnds - other.lastLineEnds) <= 1, "\(both)")
    }

    @Test("Whatever comes first, the email is scaled to the card's final width", arguments: cases, CardLoadOrder.allCases)
    func fitsTheFinalWidth(_ email: CardWidensCase, _ order: CardLoadOrder) async throws {
        // A card that doesn't widen gives the app nothing to notice.
        if email.wide == Self.narrow && (order == .noticedBeforeTheEnd || order == .endsBeforeWidening) { return }
        let outcome = try await open(email, order)
        let state = "\(outcome)"
        if email.scalesDown {
            #expect(outcome.layoutWidth > Double(email.wide), "the page was not laid out wider than the card. \(state)")
            #expect(abs(outcome.zoom - Double(email.wide) / outcome.layoutWidth) < 0.004, "the page isn't scaled to the card. \(state)")
        } else {
            #expect(outcome.layoutWidth == 0 && outcome.zoom == 1, "a page that fits was scaled. \(state)")
        }
        #expect(outcome.height >= outcome.lastLineEnds - 1, "the card cuts off the last line. \(state)")

        // A page that was scaled down is done with, unless it was fitted to another width. One that
        // fits as it is gets measured again whenever the app asks, which is not more often than before.
        expectFits(outcome, email, order)
    }

    private func expectFits(_ outcome: Outcome, _ email: CardWidensCase, _ order: CardLoadOrder, from start: Int = narrow) {
        if email.scalesDown {
            let once = order == .widensFirst || email.wide == start ? [email.wide] : [start, email.wide]
            #expect(outcome.fits == once, "\(outcome)")
        } else {
            #expect(outcome.fits.last == email.wide && outcome.fits.count <= 4, "\(outcome)")
        }
    }

    /// The card of an email opened before starts as tall as it was, so no new height makes `updateUIView` look
    /// at the card again.
    @Test("An email opened before is scaled to the card's final width too", arguments: cases, CardLoadOrder.allCases)
    func reopenedFitsTheFinalWidth(_ email: CardWidensCase, _ order: CardLoadOrder) async throws {
        if email.wide == Self.narrow && (order == .noticedBeforeTheEnd || order == .endsBeforeWidening) { return }
        let headerId = "card-widens-\(UUID().uuidString)"
        let first = try await open(email, .widensFirst, headerId: headerId)
        let again = try await open(email, order, headerId: headerId)
        expectSame(first, again, "first and again")
        expectFits(again, email, order)
    }

    @Test("The order of the load doesn't change how tall an email's card is", arguments: cases)
    func sameHeightInEveryOrder(_ email: CardWidensCase) async throws {
        let good = try await open(email, .widensFirst)
        let other = try await open(email, .endsBeforeNoticed)
        #expect(abs(good.height - other.height) <= 1, "\(good) and \(other)")
        #expect(abs(good.lastLineEnds - other.lastLineEnds) <= 1, "\(good) and \(other)")
    }

    /// A fit that changes the height lays the web view out again, so the layout must not fit the page
    /// a second time for the same width.
    @Test("Later layouts of the same width fit nothing", arguments: CardLoadOrder.allCases)
    func laterLayoutsFitNothing(_ order: CardLoadOrder) async throws {
        let (hosted, opened) = try await openAndKeep(Self.cases[0], order, headerId: "card-widens-\(UUID().uuidString)")
        defer { hosted.tearDown() }
        for height in [800, 844, 844] {
            hosted.window.frame.size.height = CGFloat(height)
            hosted.webView.setNeedsLayout()
            hosted.webView.layoutIfNeeded()
            let after = try await atRest(hosted.window, hosted.webView)
            #expect(after.fits == opened.fits, "\(after)")
            expectSame(opened, after, "window \(height)pt tall")
        }
    }

    /// The margin widens the card once, while the email loads. A later width, such as a turned phone's, is fitted
    /// by `updateUIView` if SwiftUI calls it, and never a second time by the layout.
    @Test("A width that changes after the load is fitted once at most", arguments: [cases[0], cases[7]], CardLoadOrder.allCases)
    func aLaterWidthIsFittedOnceAtMost(_ email: CardWidensCase, _ order: CardLoadOrder) async throws {
        let (hosted, opened) = try await openAndKeep(email, order, headerId: "card-widens-\(UUID().uuidString)")
        defer { hosted.tearDown() }
        var fits = opened.fits
        for window in [844, 390, 402] {
            hosted.window.frame.size.width = CGFloat(window)
            let card = email.wide + window - 390
            let laidOut = await CanaryKit.waitUntil { hosted.window.layoutIfNeeded(); return Int(hosted.webView.bounds.width) == card }
            try #require(laidOut, "the card is \(hosted.webView.bounds.width)pt wide")
            let after = try await atRest(hosted.window, hosted.webView)
            #expect(after.fits == fits || after.fits == fits + [card], "\(card)pt wide, before \(fits): \(after)")
            fits = after.fits
        }
    }

    /// `updateUIView` leaves a change of up to 10pt alone, and so does the layout. In this order only the layout
    /// can fit the page to the new width.
    @Test("A margin that widens the card by less than 10pt doesn't fit it again, one by more does", arguments: [4, 6])
    func aSmallMarginIsLeftAlone(_ margin: Int) async throws {
        let wide = Self.narrow + 2 * margin
        let email = CardWidensCase(name: "a wide table with a small margin", html: Self.text(margin: margin, table: true), wide: wide, scalesDown: true)
        let opened = try await open(email, .fittedAsItWidens)
        #expect(opened.fits == (margin == 4 ? [Self.narrow] : [Self.narrow, wide]), "\(opened)")
    }

    @Test("An email closed before its card widens is not fitted to a new width")
    func closedInTheMiddle() async throws {
        var hosted: HostedRenderView? = try await host(Self.cases[0], headerId: "card-widens-\(UUID().uuidString)")
        let webView = try #require(hosted?.webView)
        let loadOrder = LoadOrder(webView, .endsBeforeWidening)
        let script = try #require(loadOrder)
        do { try await script.playFirstFit() } catch { hosted?.tearDown(); throw error }
        let before = await FitLog.widths(webView)
        #expect(before == [Self.narrow], "control: the early fit has run")
        // Closing a screen lets go of it; the page's web view stays only for this test. The margin comes in the
        // same turn, so the closed card still waits for its new width.
        weak let screen = hosted?.controller
        do { try script.playMargin() } catch { hosted?.tearDown(); throw error }
        hosted?.tearDown()
        hosted = nil
        let gone = await CanaryKit.waitUntil { screen == nil && webView.superview == nil }
        try #require(gone, "control: the screen is gone")
        try #require(Int(webView.bounds.width) == Self.narrow, "control: the card never got its new width")
        for width in [378, 398] {
            webView.frame.size.width = CGFloat(width)
            webView.setNeedsLayout()
            webView.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        // `updateUIView` may have fitted the old width once more as the margin came.
        let after = await FitLog.widths(webView)
        #expect(after.allSatisfy { $0 == Self.narrow }, "\(after)")
    }

    @Observable @MainActor
    final class Shown {
        var html: String
        init(_ html: String) { self.html = html }
    }

    private struct ReusedCard: View {
        let shown: Shown
        var body: some View { VStack(spacing: 0) { AutoSizingHTMLView(html: shown.html, headerId: nil); Spacer() } }
    }

    /// Loads `email` in a card of its own and then `next` in the same card, `next` in the chosen order.
    private func loadBoth(_ email: CardWidensCase, _ next: CardWidensCase, _ order: CardLoadOrder) async throws {
        let shown = Shown(email.html)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = UIHostingController(rootView: ReusedCard(shown: shown))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let appeared = await CanaryKit.waitUntil(10) { window.layoutIfNeeded(); return (HostedRenderView.findWebView(window)?.bounds.width ?? 0) > 50 }
        try #require(appeared)
        let webView = try #require(HostedRenderView.findWebView(window))
        FitLog.install(in: webView)
        let first = try await load(email, .widensFirst, in: window, webView)
        #expect(first.fits.last == email.wide, "control: \(first)")
        try #require(Int(webView.bounds.width) == email.wide, "control: the first email's card")

        shown.html = next.html
        let second = try await load(next, order, from: email.wide, in: window, webView)
        #expect(HostedRenderView.findWebView(window) === webView, "control: the same card")
        #expect(abs(second.zoom - Double(next.wide) / second.layoutWidth) < 0.004, "\(second)")
        if order == .widensFirst {
            // The card has another width than it had for the first email: `updateUIView` fits for that too.
            #expect(second.fits.count <= 2 && second.fits.allSatisfy { $0 == next.wide }, "\(second)")
        } else {
            expectFits(second, next, order, from: email.wide)
        }
    }

    /// The first email never widened its card, so nothing of it may be left when the next one loads.
    @Test("Another email in the same card is fitted only once it asks for it", arguments: CardLoadOrder.allCases)
    func anotherEmailInTheSameCard(_ order: CardLoadOrder) async throws {
        try await loadBoth(Self.cases[7], Self.cases[1], order)
    }

    /// The card keeps the first email's gutter until the page of the next one is measured, so an email with a
    /// smaller margin makes it narrower.
    @Test("An email that makes the card narrower is scaled to the narrower card", arguments: CardLoadOrder.allCases)
    func aNarrowerEmailInTheSameCard(_ order: CardLoadOrder) async throws {
        try await loadBoth(Self.cases[1], Self.cases[7], order)
    }

    /// The app holds a picture from the web back from the first fits and asks for one more fit once it is there.
    /// This one waits for the test: the app sees that it is held back, and has no address to fetch it from.
    /// It sticks out of one of the report's two boxes, and both boxes keep their width with it.
    @Test("A picture that comes later is fitted once more, with the same card in every order", arguments: CardLoadOrder.allCases, [1, 2])
    func aPictureThatComesLater(_ order: CardLoadOrder, inBox box: Int) async throws {
        let picture = "<img id=\"late\" data-tmsrc=\"\" alt=\"\" style=\"position:absolute;top:60px;left:690px;width:300px;height:60px\">"
        let start = box == 1 ? "<div style=\"top:20px;left:10px;width:300px" : "<div id=\"last\""
        let html = Self.report.replacingOccurrences(of: start, with: picture + start)
        try #require(html != Self.report)
        let email = CardWidensCase(name: "a report with a picture", html: html, wide: 378, scalesDown: true)
        func openWithPicture(_ order: CardLoadOrder) async throws -> Outcome {
            let (hosted, before) = try await openAndKeep(email, order, headerId: "card-widens-\(UUID().uuidString)")
            defer { hosted.tearDown() }
            expectFits(before, email, order)
            try #require(before.layoutWidth > 700 && before.layoutWidth < 800, "control: the page is fitted without the picture. \(before)")
            _ = await CanaryKit.eval(hosted.webView, """
                (function () {
                    var late = document.getElementById('late');
                    late.removeAttribute('data-tmsrc');
                    late.setAttribute('src', 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');
                    return '';
                })()
                """)
            var fits = before.fits
            for _ in 0..<400 where fits.count == before.fits.count {
                try await Task.sleep(for: .milliseconds(25))
                fits = await FitLog.widths(hosted.webView)
            }
            let after = try await atRest(hosted.window, hosted.webView)
            #expect(after.fits == before.fits + [email.wide], "\(before) and \(after)")
            let widths = await CanaryKit.eval(hosted.webView, """
                Array.prototype.map.call(document.querySelectorAll('.report > div, #late'), function (el) {
                    return Math.round(el.getBoundingClientRect().width);
                }).join(' ')
                """)
            #expect(widths == (box == 1 ? "720 300 720" : "720 720 300"), "\(order): the boxes and the picture")
            return after
        }
        let good = try await openWithPicture(.widensFirst)
        let other = try await openWithPicture(order)
        #expect(good.layoutWidth > 900, "the picture makes the page wider. \(good)")
        #expect(abs(other.zoom - Double(email.wide) / other.layoutWidth) < 0.004, "\(other)")
        expectSame(good, other, "\(order)")
    }
}
