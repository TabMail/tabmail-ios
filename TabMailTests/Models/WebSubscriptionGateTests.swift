/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
import Foundation
import SwiftUI
import UIKit
@testable import TabMail

/// A subscription bought on the website is managed only there: while it has
/// not ended, the plan picker offers no purchase and shows one plain sentence
/// instead (ADR-IOS-105).
///
/// Every case is a `/whoami` body decoded through the real `AccountInfo`
/// parser. The server sends `subscription_provider` and `subscription_status`
/// while the subscription grants access; the no-access cases (unpaid,
/// incomplete, paused) are written in the shape the server sends once it also
/// sends those two fields without access, which needs no app change. Times are
/// relative to now.
@Suite("Plan picker: no purchase while a web subscription is live")
struct WebSubscriptionGateTests {

    struct Body: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let json: [String: String]
        let live: Bool
    }

    private static let inAMonth = Int(Date().addingTimeInterval(30 * 86_400).timeIntervalSince1970)

    /// The fields an active subscription's body carries, as JSON literals.
    private static func withAccess(provider: String, status: String?, tier: String = "Basic",
                                   pendingCancellation: String = "null") -> [String: String] {
        var json = [
            "logged_in": "true",
            "has_subscription": "true",
            "plan_tier": "\"\(tier)\"",
            "subscription_provider": "\"\(provider)\"",
            "trial": "null",
            "pending_cancellation": pendingCancellation,
            "pending_downgrade": "null",
        ]
        json["subscription_status"] = status.map { "\"\($0)\"" } ?? "null"
        return json
    }

    /// A body without access that still names the web subscription.
    private static func withoutAccess(status: String) -> [String: String] {
        [
            "logged_in": "true",
            "has_subscription": "false",
            "subscription_provider": "\"stripe\"",
            "subscription_status": "\"\(status)\"",
        ]
    }

    static let bodies: [Body] = [
        Body(testDescription: "web, active", json: withAccess(provider: "stripe", status: "active"), live: true),
        Body(testDescription: "web, trialing", json: withAccess(provider: "stripe", status: "trialing"), live: true),
        Body(testDescription: "web, past due (still has access)", json: withAccess(provider: "stripe", status: "past_due"), live: true),
        Body(testDescription: "web, cancelled but not yet ended",
             json: withAccess(provider: "stripe", status: "active",
                              pendingCancellation: #"{"cancel_at":\#(inAMonth)}"#),
             live: true),
        Body(testDescription: "web, unpaid (no access)", json: withoutAccess(status: "unpaid"), live: true),
        Body(testDescription: "web, incomplete (no access)", json: withoutAccess(status: "incomplete"), live: true),
        Body(testDescription: "web, paused (no access)", json: withoutAccess(status: "paused"), live: true),
        Body(testDescription: "web, status null", json: withAccess(provider: "stripe", status: nil), live: true),
        Body(testDescription: "web, status key absent",
             json: withAccess(provider: "stripe", status: "active").filter { $0.key != "subscription_status" },
             live: true),
        Body(testDescription: "web, status the app does not know",
             json: withoutAccess(status: "some_future_status"), live: true),
        // The server sends an ended subscription as a plain no-subscription
        // body (the row below); these two pin the ended set if a status is
        // ever sent with it.
        Body(testDescription: "web, ended, status sent anyway", json: withoutAccess(status: "canceled"), live: false),
        Body(testDescription: "web, never completed, status sent anyway",
             json: withoutAccess(status: "incomplete_expired"), live: false),
        Body(testDescription: "Apple, active", json: withAccess(provider: "apple", status: "active"), live: false),
        Body(testDescription: "signup trial",
             json: withAccess(provider: "signup", status: "trialing", tier: "Trial")
                .merging(["trial": #"{"is_trial":true,"trial_end":\#(inAMonth)}"#]) { $1 },
             live: false),
        Body(testDescription: "no subscription",
             json: ["logged_in": "true", "has_subscription": "false"], live: false),
        Body(testDescription: "signup trial ended",
             json: ["logged_in": "true", "has_subscription": "false", "trial": "null"], live: false),
    ]

    private static func decode(_ json: [String: String]) throws -> AccountInfo {
        let text = "{" + json.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",") + "}"
        return try JSONDecoder().decode(AccountInfo.self, from: Data(text.utf8))
    }

    @Test("A web subscription is live until it has ended, whatever its access", arguments: bodies)
    func liveness(_ body: Body) throws {
        let info = try Self.decode(body.json)
        #expect(info.hasLiveWebSubscription == body.live)
    }

    @Test("The plan picker replaces its purchase options with one plain sentence exactly when it is live",
          arguments: bodies)
    func pickerNote(_ body: Body) throws {
        let note = PlanPickerView.webManagedNote(for: try Self.decode(body.json))
        if body.live {
            #expect(note == "Your subscription is managed on tabmail.ai, so it can't be changed in this app. For help, contact support.")
        } else {
            #expect(note == nil, "the plans must stay on sale")
        }
    }

    @Test("An account that has not loaded is not taken for a web subscriber")
    func notLoadedYet() {
        #expect(PlanPickerView.webManagedNote(for: nil) == nil)
    }

    /// The hosted cases (`PlanPickerFirstLookTests`) have no products to show. So this reads the
    /// view's source and pins what they do not reach: every purchase option sits in the last
    /// `else`, after the sentence and the account check, Restore Purchases sits inside its own
    /// gate, and Cancel / Manage Subscription sits outside both.
    @Test("The plan picker hides every purchase option and Restore behind the gate")
    func viewHidesEveryPurchaseOptionBehindTheGate() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let text = try String(
            contentsOf: projectRoot.appendingPathComponent("TabMail/Views/Account/PlanPickerView.swift"),
            encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let count = { (needle: String) in text.components(separatedBy: needle).count - 1 }

        let purchaseGate = "if let webManagedNote = Self.webManagedNote(for: accountInfo) { Text(verbatim: webManagedNote)"
        let checkingGate = "} else if isCheckingAccount { // Alone on the page, it also gives the page and its background their width. ProgressView() .frame(maxWidth: .infinity)"
        let purchaseBranch = #"} else { // Billing interval toggle Picker("Billing", selection: $billingInterval)"#
        let restoreGate = #"if Self.webManagedNote(for: accountInfo) == nil { // Restore purchases Button(isRestoring ? "Restoring..." : "Restore Purchases")"#
        let manage = #"if storeKit.isAppleSubscriber || accountInfo?.subscriptionProvider == "apple" {"#
        let purchaseOptions = [
            "await purchaseProduct(",
            #"Text("* After using your priority quota"#,
            #"Text("Payment will be charged to your Apple ID account"#,
        ]
        let restore = "storeKit.restorePurchases()"
        for needle in [purchaseGate, checkingGate, purchaseBranch, restoreGate, manage, restore] + purchaseOptions {
            #expect(count(needle) == 1, "\(needle)")
        }
        let belowGate = "if !isCheckingAccount { Divider()"
        #expect(count(belowGate) == 1, "no divider under the spinner")
        #expect(count("Divider()") == 1)
        #expect(count("webManagedNote(for: ") == 2, "the two gates are the only call sites in the view")
        // The hosted cases give the page their own check; the app gives none, so it runs this one.
        #expect(count("checkAccount: @escaping @MainActor () async throws -> AccountInfo = { try await BackendClient().fetchAccountInfo() }") == 1,
                "the app's own check reads the account from the server")
        #expect(count("accountInfo = try await checkAccount()") == 1, "and the page keeps what it answers")

        let gate = try #require(text.range(of: purchaseGate))
        let gateBlock = try #require(Self.block(in: text, from: gate.lowerBound))
        let branch = try #require(text.range(of: purchaseBranch))
        let checking = try #require(text.range(of: checkingGate))
        #expect(text.index(before: gateBlock.upperBound) == checking.lowerBound, "the check's branch belongs to the sentence's gate")
        let checkingBlock = try #require(Self.block(in: text, from: text.index(after: checking.lowerBound)))
        #expect(text.index(before: checkingBlock.upperBound) == branch.lowerBound, "the else belongs to the same chain")
        let elseBlock = try #require(Self.block(in: text, from: text.index(after: branch.lowerBound)))
        for needle in purchaseOptions {
            let found = try #require(text.range(of: needle))
            #expect(elseBlock.contains(found.lowerBound), "\(needle) must be hidden from a web subscriber")
        }

        let restoreStart = try #require(text.range(of: restoreGate))
        let restoreBlock = try #require(Self.block(in: text, from: restoreStart.lowerBound))
        let restoreCall = try #require(text.range(of: restore))
        #expect(restoreBlock.contains(restoreCall.lowerBound), "Restore must be hidden from a web subscriber")

        let manageStart = try #require(text.range(of: manage))
        #expect(manageStart.lowerBound >= elseBlock.upperBound && manageStart.lowerBound < restoreStart.lowerBound,
                "Cancel / Manage Subscription stays outside the website gates")
        let belowStart = try #require(text.range(of: belowGate))
        let belowBlock = try #require(Self.block(in: text, from: belowStart.lowerBound))
        #expect(belowBlock.contains(manageStart.lowerBound) && belowBlock.contains(restoreStart.lowerBound),
                "nothing shows below the spinner while the account is checked")
    }

    /// The braces-included range of the block whose `{` is the first one at or
    /// after `start`, or nil when the braces do not balance.
    private static func block(in text: String, from start: String.Index) -> Range<String.Index>? {
        guard let open = text[start...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < text.endIndex {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" {
                depth -= 1
                if depth == 0 { return open..<text.index(after: index) }
            }
            index = text.index(after: index)
        }
        return nil
    }
}

/// What the plan picker shows while its first account check runs, and once it ends (ADR-IOS-105):
/// never the plans and then the website-subscription sentence, unless the check outlasts its limit.
@MainActor
@Suite("Plan picker: the first look waits for the account check", .serialized, .processGlobalState)
struct PlanPickerFirstLookTests {

    /// The account check a test holds, then answers or fails.
    @MainActor
    private final class HeldCheck {
        private var waiting: CheckedContinuation<AccountInfo, any Error>?
        private(set) var isWaiting = false

        func run() async throws -> AccountInfo {
            isWaiting = true
            return try await withCheckedThrowingContinuation { waiting = $0 }
        }

        func end(_ result: Result<AccountInfo, any Error>) {
            waiting?.resume(with: result)
            waiting = nil
        }
    }

    private enum Shows: Equatable { case checking, plans, note, both }

    private static func account(_ json: String) throws -> AccountInfo {
        try JSONDecoder().decode(AccountInfo.self, from: Data(json.utf8))
    }

    private static func webSubscriber() throws -> AccountInfo {
        try account(#"{"logged_in":true,"has_subscription":true,"plan_tier":"Basic","subscription_provider":"stripe","subscription_status":"active"}"#)
    }

    private static func shows(in view: UIView) -> Shows {
        let labels = HostedAccessibility.labels(in: view)
        let plans = labels.contains("Restore Purchases") || labels.contains("Monthly")
        let note = labels.contains { $0.hasPrefix("Your subscription is managed on tabmail.ai") }
        return plans ? (note ? .both : .plans) : (note ? .note : .checking)
    }

    /// Every state the page shows, in order, until `end` shows or `limit` passes.
    private static func states(in view: UIView, until end: Shows, limit: Duration = .seconds(10)) async throws -> [Shows] {
        var seen = [shows(in: view)]
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while seen.last != end, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            let now = shows(in: view)
            if now != seen.last { seen.append(now) }
        }
        return seen
    }

    /// The width of the page's scroll view, which its background fills.
    private static func pageWidth(in view: UIView) throws -> CGFloat {
        func find(_ view: UIView) -> UIScrollView? {
            view as? UIScrollView ?? view.subviews.lazy.compactMap(find).first
        }
        return try #require(find(view), "control: the page scrolls").bounds.width
    }

    private func withPicker(storeKit: StoreKitManager = StoreKitManager(), _ body: (HeldCheck, UIView) async throws -> Void) async throws {
        #expect(HostedAccessibility.isAvailable, "control: accessibility automation is available")
        try await HostedAccessibility.withAutomation {
            let check = HeldCheck()
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            let controller = UIHostingController(rootView: NavigationStack { PlanPickerView(checkAccount: { try await check.run() }) }
                .environment(storeKit))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                check.end(.failure(CancellationError()))
                window.isHidden = true
                window.rootViewController = nil
            }
            for _ in 0..<100 where !check.isWaiting { try await Task.sleep(for: .milliseconds(20)) }
            try #require(check.isWaiting, "control: the page asked for the account")
            #expect(Self.shows(in: controller.view) == .checking, "neither the plans nor the sentence while the check runs")
            try await body(check, controller.view)
        }
    }

    @Test("The page is as wide as the window while the check runs, and after it")
    func fillsTheWindow() async throws {
        try await withPicker { check, view in
            let window = try #require(view.window)
            view.layoutIfNeeded()
            #expect(try Self.pageWidth(in: view) == window.bounds.width, "the spinner alone does not shrink it")
            check.end(.failure(URLError(.notConnectedToInternet)))
            #expect(try await Self.states(in: view, until: .plans).last == .plans)
            #expect(try Self.pageWidth(in: view) == window.bounds.width)
        }
    }

    @Test("An Apple subscriber's Cancel / Manage button waits for the check too")
    func manageButtonWaitsForTheCheck() async throws {
        let storeKit = StoreKitManager()
        storeKit.isAppleSubscriber = true
        let manage = "Cancel / Manage Subscription"
        try await withPicker(storeKit: storeKit) { check, view in
            #expect(!HostedAccessibility.labels(in: view).contains(manage), "only the title and the spinner")
            check.end(.failure(URLError(.notConnectedToInternet)))
            let seen = try await Self.states(in: view, until: .plans)
            #expect(seen.last == .plans)
            #expect(HostedAccessibility.labels(in: view).contains(manage))
        }
    }

    @Test("A website subscriber sees the sentence and never the plans")
    func webSubscriberNeverSeesThePlans() async throws {
        let info = try Self.webSubscriber()
        try await withPicker { check, view in
            try await Task.sleep(for: .milliseconds(300))
            #expect(Self.shows(in: view) == .checking, "still neither")
            check.end(.success(info))
            let seen = try await Self.states(in: view, until: .note)
            #expect(seen.last == .note && !seen.contains(.plans) && !seen.contains(.both), "\(seen)")
            try await Task.sleep(for: AccountPlanConfig.planPickerCheckLimit + .milliseconds(300))
            #expect(Self.shows(in: view) == .note, "the limit passing changes nothing")
        }
    }

    @Test("Anyone else sees the plans as soon as the check answers or fails, before its limit", arguments: [true, false])
    func plansOnceTheCheckEnds(answers: Bool) async throws {
        let info = try Self.account(#"{"logged_in":true,"has_subscription":false}"#)
        try await withPicker { check, view in
            check.end(answers ? .success(info) : .failure(URLError(.notConnectedToInternet)))
            let seen = try await Self.states(in: view, until: .plans, limit: AccountPlanConfig.planPickerCheckLimit / 2)
            #expect(seen.last == .plans, "\(seen)")
        }
    }

    @Test("A check that does not answer holds the plans back only to its limit; a late answer still brings the sentence")
    func theLimitShowsThePlans() async throws {
        #expect(AccountPlanConfig.planPickerCheckLimit <= .seconds(2), "a buyer never waits long for a slow server")
        let info = try Self.webSubscriber()
        try await withPicker { check, view in
            let seen = try await Self.states(in: view, until: .plans, limit: AccountPlanConfig.planPickerCheckLimit + .seconds(3))
            #expect(seen == [.checking, .plans], "a buyer gets the plans: \(seen)")
            check.end(.success(info))
            let late = try await Self.states(in: view, until: .note)
            #expect(late.last == .note, "\(late)")
        }
    }
}
