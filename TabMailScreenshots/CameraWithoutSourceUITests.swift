/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import XCTest

/// Without a camera, as on every simulator, no attachment menu offers Camera: UIKit's camera picker ends the app
/// there (#1216).
@MainActor
final class CameraWithoutSourceUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws { continueAfterFailure = false }

    func testCompose() {
        launch(["--draft-close-ui-test", "--draft-open-detail-ready"])
        tap(app.buttons["Open detail"], "the draft's button")
        XCTAssertTrue(app.textFields["recipientInput-to"].firstMatch.waitForExistence(timeout: 20), "control: compose is open")
        // On a new simulator iOS asks for Contacts here, over the whole screen.
        let refuse = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Don\u{2019}t Allow"].firstMatch
        if refuse.waitForExistence(timeout: 8) { refuse.tap() }
        // Compose's paperclip has no label of its own: this is its symbol's.
        tap(app.buttons["Attachments"].firstMatch, "the paperclip")
        checkChoices(photos: app.buttons["Photos"], files: app.buttons["Files"], camera: app.buttons["Camera"])
    }

    func testThreadChat() {
        launch(["--chat-swipe-ui-test"])
        tap(app.buttons["Open chat"], "the chat's button")
        checkChatChoices()
    }

    func testNewEmailChat() {
        launch(["--chat-swipe-ui-test", "--chat-swipe-new-email"])
        tap(app.buttons["Open new email"], "the new email's button")
        checkChatChoices()
    }

    private func launch(_ arguments: [String]) {
        app.launchArguments = ["--screenshot-splash"] + arguments
        app.launch()
    }

    private func checkChatChoices() {
        tap(app.buttons["chatPaperclip"], "the field's paperclip")
        checkChoices(
            photos: app.buttons["chatAttachChoice.Photos"], files: app.buttons["chatAttachChoice.Files"],
            camera: app.buttons["chatAttachChoice.Camera"])
    }

    private func checkChoices(photos: XCUIElement, files: XCUIElement, camera: XCUIElement) {
        XCTAssertTrue(photos.waitForExistence(timeout: 10), "control: the menu is open")
        XCTAssertTrue(files.exists)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "\(name) menu"
        shot.lifetime = .keepAlways
        add(shot)
        let offersCamera = camera.exists
        if offersCamera {
            camera.tap()
            let ended = app.wait(for: .notRunning, timeout: 15)
            XCTAssertFalse(ended, "Camera ended the app")
        }
        XCTAssertFalse(offersCamera, "no Camera without a camera")
    }

    private func tap(_ element: XCUIElement, _ what: String) {
        if !element.waitForExistence(timeout: 20) {
            XCTFail("control: \(what)\n\(app.debugDescription.prefix(6000))")
        }
        element.tap()
    }
}
