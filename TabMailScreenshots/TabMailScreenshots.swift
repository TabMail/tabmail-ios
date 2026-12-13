/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import XCTest

@MainActor
final class TabMailScreenshots: XCTestCase {

    var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        // A scene whose screen or seeded content is missing fails the run: a skipped scene once
        // passed silently and left the App Store set without it.
        continueAfterFailure = false
    }

    /// Launch the app with given arguments.
    /// SnapshotHelper's `setupSnapshot` appends Fastlane's `launch_arguments`
    /// (e.g. `--screenshot-dark`) from the snapshot-launch_arguments.txt cache file.
    private func launchApp(arguments: [String]) {
        app = XCUIApplication()
        app.launchArguments = arguments
        setupSnapshot(app)
        app.launch()
    }

    // MARK: - Helpers

    /// Fails the test unless `element` appears within `timeout`: what a scene needs on screen.
    private func require(_ element: XCUIElement, timeout: TimeInterval, _ what: String,
                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: timeout), "missing: \(what)", file: file, line: line)
    }

    /// Any element whose accessibility label contains `words`: seeded text on screen.
    private func showing(_ words: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
    }

    /// Poll until an element is hittable (visible and interactable), up to `timeout` seconds.
    private func waitForHittable(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.exists && element.isHittable { return true }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return element.exists && element.isHittable
    }

    /// Navigate from sidebar to inbox by tapping the first mailbox cell.
    private func navigateToInbox() {
        let mailboxesTitle = app.staticTexts["Mailboxes"]
        if mailboxesTitle.waitForExistence(timeout: 10) {
            let firstCell = app.cells.element(boundBy: 0)
            if firstCell.waitForExistence(timeout: 5) {
                firstCell.tap()
            }
        }
        Thread.sleep(forTimeInterval: 3)
    }

    /// Navigate back to the sidebar from wherever we are.
    private func navigateToSidebar() {
        // Tap back buttons until we see "Mailboxes" or run out of nav buttons
        for _ in 0..<5 {
            let mailboxes = app.staticTexts["Mailboxes"]
            if mailboxes.waitForExistence(timeout: 1) {
                return // We're at the sidebar
            }
            let backBtn = app.navigationBars.buttons.firstMatch
            if backBtn.waitForExistence(timeout: 1) {
                backBtn.tap()
                Thread.sleep(forTimeInterval: 0.5)
            } else {
                break
            }
        }
        Thread.sleep(forTimeInterval: 0.5)
    }

    /// Scroll the plan picker all the way down so the full Apple disclosure +
    /// Terms/Privacy links are visible. One fixed swipe is not enough since the
    /// Zero card + cost-note footnote lengthened the page; anchor on the
    /// "Restore Purchases" button — the last element in the scroll content.
    private func scrollPlanPickerToBottom() {
        let restoreButton = app.buttons["Restore Purchases"]
        for _ in 0..<8 {
            if restoreButton.exists && restoreButton.isHittable { break }
            app.scrollViews.firstMatch.swipeUp()
            Thread.sleep(forTimeInterval: 0.5)
        }
        Thread.sleep(forTimeInterval: 1)
    }

    /// Scroll the plan picker back to the top (Monthly/Yearly toggle visible).
    private func scrollPlanPickerToTop() {
        let monthlyTab = app.buttons["Monthly"]
        for _ in 0..<8 {
            if monthlyTab.exists && monthlyTab.isHittable { break }
            app.scrollViews.firstMatch.swipeDown()
            Thread.sleep(forTimeInterval: 0.5)
        }
        Thread.sleep(forTimeInterval: 1)
    }

    // MARK: - 01. Splash / Login Screen
    // Named test00 so it runs BEFORE other tests (alphabetical order).
    // Erase simulator ensures no persisted data.

    func test00_SplashScreenshot() {
        launchApp(arguments: ["--screenshot-splash"])

        Thread.sleep(forTimeInterval: 3)
        snapshot("01_Splash")
    }

    // MARK: - 02–07. Main App Flow (inbox → the email's chat → compose)

    func test01_MainFlow() {
        launchApp(arguments: ["--screenshot-mode"])

        navigateToInbox()

        // 02. Inbox — hero screenshot showing triage tags + chat pill
        let firstMessage = app.cells.firstMatch
        require(firstMessage, timeout: 10, "the inbox list")
        snapshot("02_Inbox")

        // 03. Agent Chat (inbox) — the seeded calendar scheduling conversation
        let chatPill = app.buttons["chatPill"]
        require(chatPill, timeout: 5, "the inbox's Chat pill")
        chatPill.tap()
        let closeBtn = app.buttons["chatClose"]
        require(closeBtn, timeout: 5, "the inbox chat panel")
        require(showing("Done — updated to 45 minutes"), timeout: 5, "the seeded inbox conversation")
        Thread.sleep(forTimeInterval: 3)
        snapshot("03_AgentChat")
        closeBtn.tap()
        XCTAssertTrue(closeBtn.waitForNonExistence(timeout: 5), "the inbox chat panel closed")
        Thread.sleep(forTimeInterval: 2)

        // 04. The email's chat — Sarah's email as its summary's text message, the AI Suggestion below
        firstMessage.tap()
        require(showing("Sarah Chen said: Can you confirm the Q1 budget"), timeout: 10, "the summary bubble")
        // The email is the last of a thread: the chat shows the conversation, from more than one person.
        require(showing("Sarah Chen said: The Q1 budget draft is in the shared folder"), timeout: 10, "the thread's first email")
        require(showing("Mike Johnson said: Engineering looks right"), timeout: 10, "the teammate's reply")
        require(app.descendants(matching: .any)["chat.aiSuggestion"], timeout: 10, "the AI Suggestion")
        // The chat's people are Sarah and Mike, never the user (with the user's own address among
        // the recipients it read "Sarah Chen, alex"); the reply from scene 06 goes to the two of them.
        let names = app.buttons["chatHeaderNames"]
        require(names, timeout: 5, "the chat header's names")
        XCTAssertTrue(names.label.contains("Sarah Chen") && names.label.contains("Mike Johnson")
                      && !names.label.lowercased().contains("alex"),
                      "the header names Sarah and Mike, not the user: \(names.label)")
        // The first-open AI summaries notice would cover the chat.
        XCTAssertFalse(app.buttons["Report a concern"].exists, "the AI summaries notice is not up")
        Thread.sleep(forTimeInterval: 3)
        snapshot("04_MessageDetail")

        // 04b. The full email the bubble sums up: a tap on the bubble opens it as a card
        // (the artwork's callout shows part of it beside the chat)
        let bubble = app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", "Sarah Chen said: Can you confirm the Q1 budget")).firstMatch
        bubble.tap()
        let fullEmail = showing("Please review the attached Q1 budget")
        require(fullEmail, timeout: 10, "the full email in its card")
        Thread.sleep(forTimeInterval: 3)
        snapshot("04b_MessageFull")
        // The card's grabber, under the chat's header: a drag down from it closes the card.
        let cardTop = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.135))
        cardTop.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
        XCTAssertTrue(fullEmail.waitForNonExistence(timeout: 5), "the email's card closed")
        Thread.sleep(forTimeInterval: 2)

        // 05. Ask about the email — drag the reply field up to open the TabMail chat panel
        let field = app.descendants(matching: .any)["chatReplyPill"]
        require(field, timeout: 5, "the chat's reply field")
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: field.frame.midY / app.frame.height))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -200)))
        let detailClose = app.buttons["chatClose"]
        require(detailClose, timeout: 5, "the email's TabMail chat panel")
        require(showing("Is the 15% marketing overspend normal"), timeout: 5, "the seeded chat about the email")
        Thread.sleep(forTimeInterval: 3)
        snapshot("05_ChatFromDetail")
        detailClose.tap()
        XCTAssertTrue(detailClose.waitForNonExistence(timeout: 5), "the email's chat panel closed")
        Thread.sleep(forTimeInterval: 2)

        // 06. Compose Reply — a tap on the AI Suggestion opens the reply with it written out
        let suggestion = app.descendants(matching: .any)["chat.aiSuggestion"]
        require(suggestion, timeout: 5, "the AI Suggestion")
        suggestion.tap()
        let editPill = app.buttons.matching(identifier: "chatPill").matching(NSPredicate(format: "label == 'Edit'")).firstMatch
        require(editPill, timeout: 10, "the reply compose and its Edit pill")
        Thread.sleep(forTimeInterval: 3)
        snapshot("06_ComposeReply")

        // 07. Compose Edit Chat — the seeded edit conversation on the reply
        editPill.tap()
        require(app.buttons["chatClose"], timeout: 5, "the compose edit chat panel")
        require(showing("thanks Sarah's team"), timeout: 5, "the seeded edit conversation")
        Thread.sleep(forTimeInterval: 3)
        snapshot("07_ComposeEditChat")
    }

    // MARK: - 08. Search

    func test02_Search() {
        launchApp(arguments: ["--screenshot-mode"])

        navigateToInbox()

        let searchButton = app.buttons["magnifyingglass"]
        require(searchButton, timeout: 5, "the search button")
        searchButton.tap()
        Thread.sleep(forTimeInterval: 2)
        snapshot("08_Search")
    }

    // MARK: - 11. Triage View

    func test04_Triage() {
        launchApp(arguments: ["--screenshot-mode"])

        navigateToInbox()

        // Tap the triage mode toggle (rectangle.stack icon in toolbar)
        let triageButton = app.buttons["Switch to triage"]
        require(triageButton, timeout: 5, "the triage switch")
        triageButton.tap()
        Thread.sleep(forTimeInterval: 2)
        snapshot("11_Triage")
    }

    // MARK: - 12–13. Plan Picker (IAP review screenshots)

    func test05_PlanPicker() {
        launchApp(arguments: ["--screenshot-mode"])

        // Navigate to sidebar
        Thread.sleep(forTimeInterval: 3)
        navigateToSidebar()

        // Tap "TabMail Account"
        let tabMailAccount = app.staticTexts["TabMail Account"]
        require(tabMailAccount, timeout: 5, "TabMail Account in the sidebar")
        tabMailAccount.tap()
        Thread.sleep(forTimeInterval: 2)

        // Tap "Subscribe" or "Change Plan" to open PlanPickerView
        let subscribe = app.staticTexts["Subscribe"]
        let changePlan = app.staticTexts["Change Plan"]
        if subscribe.waitForExistence(timeout: 3) {
            subscribe.tap()
        } else {
            require(changePlan, timeout: 3, "Subscribe or Change Plan")
            changePlan.tap()
        }
        // Wait for StoreKit products to load — the "Most Popular" badge only
        // renders once the plan cards exist. (The old probe was the intro-offer
        // "2 weeks free" badge, deleted with the ASC offers — issue #55.)
        require(app.staticTexts["Most Popular"], timeout: 10, "the plan cards")
        Thread.sleep(forTimeInterval: 1)

        // 12. Monthly plans (default view)
        snapshot("12_PlanMonthly")

        // 14. Scroll to bottom to show Apple disclosure + links (monthly)
        scrollPlanPickerToBottom()
        snapshot("14_PlanMonthlyDisclosure")

        // Scroll back to top for yearly tab
        scrollPlanPickerToTop()

        // 13. Switch to Yearly and capture
        let yearlyTab = app.buttons["Yearly"]
        require(yearlyTab, timeout: 3, "the Yearly tab")
        yearlyTab.tap()
        Thread.sleep(forTimeInterval: 1)
        snapshot("13_PlanYearly")

        // 15. Scroll to bottom to show Apple disclosure + links (yearly)
        scrollPlanPickerToBottom()
        snapshot("15_PlanYearlyDisclosure")
    }

    // MARK: - 09–10. Settings Screenshots

    // MARK: - The inbox holds a thread's newest email only (no screenshot)

    /// The budget thread's two earlier emails sit in Archive, so the inbox (scenes 02 and 11)
    /// shows the thread once, by its newest email. Scrolled to its end, past its oldest email
    /// (the positive control: the list did load its last rows), it has neither earlier email.
    func test06_InboxHoldsTheThreadOnce() {
        launchApp(arguments: ["--screenshot-mode"])

        navigateToInbox()
        require(app.cells.firstMatch, timeout: 10, "the inbox")
        for _ in 0..<4 { app.swipeUp() }
        require(showing("5 people viewed your profile"), timeout: 5, "the inbox's oldest email")
        for words in ["The Q1 budget draft is in the shared folder", "Engineering looks right", "Re: Q1 Budget Review"] {
            XCTAssertFalse(showing(words).exists, "an archived email of the budget thread is in the inbox: \(words)")
        }
    }

    func test03_Settings() {
        launchApp(arguments: ["--screenshot-mode"])

        // App auto-navigates to inbox on iPhone. Go back to sidebar.
        Thread.sleep(forTimeInterval: 3)
        navigateToSidebar()

        // 09. Email Accounts Settings — shows multiple providers
        let emailAccounts = app.staticTexts["Email Accounts"]
        require(emailAccounts, timeout: 5, "Email Accounts in the sidebar")
        emailAccounts.tap()
        Thread.sleep(forTimeInterval: 1)
        snapshot("09_EmailAccounts")

        navigateToSidebar()

        // 10. TabMail Settings — personalization, prompts, local storage
        let tabMailSettings = app.staticTexts["TabMail Settings"]
        require(tabMailSettings, timeout: 3, "TabMail Settings in the sidebar")
        tabMailSettings.tap()
        Thread.sleep(forTimeInterval: 1)
        snapshot("10_TabMailSettings")
    }
}
