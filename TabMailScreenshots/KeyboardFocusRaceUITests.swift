/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import XCTest

/// The window's keyboard-dismiss tap runs alongside every recognizer (`KeyboardDismissView`), so a
/// tap on a control whose action focuses a text field must still end with that field focused and the
/// keyboard up: the dismiss tap's `endEditing` must never land after the control's focus change.
/// The controls: a reply template's plus button, a rejected recipient chip, a bullet list's Add,
/// search opened from its button, and chat's "Fork and re-send" (`KeyboardFocusTestScene`). Chat's
/// Send and mic sit outside the input's box, so their taps close the keyboard. A tap
/// inside a field that already has the keyboard (to move the caret) must also leave the keyboard up,
/// as must selecting a word and choosing Copy, then Paste, from the edit menu.
@MainActor
final class KeyboardFocusRaceUITests: XCTestCase {
    private let waitSeconds: TimeInterval = 15
    private let focusSeconds: TimeInterval = 5
    /// Long enough for a late `endEditing` to have landed.
    private let holdSeconds: TimeInterval = 1
    /// Enough drags to reach the end of a Settings page from its top.
    private let endDrags = 12
    /// Where inside a field a caret-moving tap lands, as a fraction of its frame (near the top left).
    private let caretTapOffset: CGFloat = 0.2
    /// Where a word-selecting double tap lands horizontally: on the one typed word, near the start.
    private let wordTapOffset: CGFloat = 0.1
    /// Where the Paste taps land horizontally: past the end of the text, so the caret goes to the end.
    private let endTapOffset: CGFloat = 0.9
    /// The word typed for select, Copy and Paste; spelled correctly so a double tap offers Copy.
    private let selectWord = "Keyboard"
    /// A single-line field's text sits at its vertical middle.
    private let singleLineOffset: CGFloat = 0.5

    func testPlusOnATemplateKeepsTheInstructionFieldFocused() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--screenshot-splash", "--keyboard-focus-ui-test"]
        app.launch()
        defer { app.terminate() }

        let field = app.textFields["Add instruction..."].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: waitSeconds), "control: the template opened")
        let plus = app.buttons["Add"].firstMatch
        XCTAssertTrue(plus.exists, "control: the plus button shows")

        // The instruction field already has the keyboard; the plus tap must leave it there.
        let first = "First rule \(UUID().uuidString.prefix(6))"
        field.tap()
        field.typeText(first)
        XCTAssertTrue(waitForFocus(field, timeout: focusSeconds), "control: the instruction field has the keyboard")
        plus.tap()
        XCTAssertTrue(app.staticTexts[first].waitForExistence(timeout: focusSeconds), "control: the plus button added the instruction")
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertTrue(waitForFocus(field, timeout: focusSeconds), "the field kept the keyboard after the plus tap")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up")

        // Another field has the keyboard; the plus tap moves it to the instruction field.
        let second = "Second rule \(UUID().uuidString.prefix(6))"
        field.typeText(second)
        let name = app.textFields["Template name"].firstMatch
        name.tap()
        XCTAssertTrue(waitForFocus(name, timeout: focusSeconds), "control: the name field has the keyboard")
        plus.tap()
        XCTAssertTrue(app.staticTexts[second].waitForExistence(timeout: focusSeconds), "control: the plus button added the second instruction")
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertTrue(waitForFocus(field, timeout: focusSeconds), "the plus tap gave the instruction field the keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up")
    }

    func testRejectedChipTapPutsItsTextInTheFocusedInput() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-chip")
        defer { app.terminate() }

        let other = app.textFields["Other field"].firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        let chip = app.descendants(matching: .any)["notanaddress, not an email address"].firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: waitSeconds), "control: the rejected chip shows")
        other.tap()
        XCTAssertTrue(waitForFocus(other, timeout: focusSeconds), "control: the other field has the keyboard")
        chip.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        let input = app.textFields["recipientInput-to"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: focusSeconds), "control: the recipient input shows")
        XCTAssertEqual(input.value as? String, "notanaddress", "the chip's text is back in the input")
        XCTAssertTrue(waitForFocus(input, timeout: focusSeconds), "the chip tap gave the recipient input the keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up")
    }

    /// A token's remove is drawn inside the recipient field's own box, so it counts as a tap on the
    /// field: the keyboard stays and the chip is gone.
    func testRecipientChipRemoveInsideTheFieldKeepsTheKeyboard() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-chip")
        defer { app.terminate() }

        let input = app.textFields["recipientInput-to"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        let remove = app.buttons["Remove person@example.com"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: waitSeconds), "control: the address chip shows its remove")
        input.tap()
        XCTAssertTrue(waitForFocus(input, timeout: focusSeconds), "control: the recipient input has the keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: focusSeconds), "control: the keyboard is up")
        remove.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: remove)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: focusSeconds), .completed, "the chip is gone")
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertTrue(waitForFocus(input, timeout: focusSeconds), "the input kept the keyboard after the chip's remove")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up")
    }

    /// The suggestion list belongs to the recipient field's box: picking a suggestion adds its chip
    /// and keeps the keyboard. Once the list hides, the box ends at the input line, so a tap on the
    /// empty space where the list was closes the keyboard.
    func testPickingASuggestionKeepsTheKeyboardAndTheSpaceBelowStillCloses() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-chip")
        defer { app.terminate() }

        let input = app.textFields["recipientInput-to"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        input.tap()
        XCTAssertTrue(waitForFocus(input, timeout: focusSeconds), "control: the To input has the keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: focusSeconds), "control: the keyboard is up")
        let suggestion = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "suggested@example.com")).firstMatch
        XCTAssertTrue(suggestion.waitForExistence(timeout: focusSeconds), "control: the suggestion shows")
        suggestion.tap()
        // The chip shows the picked contact's name.
        let chipRemove = app.buttons["Remove Suggested Person"].firstMatch
        XCTAssertTrue(chipRemove.waitForExistence(timeout: focusSeconds), "the pick added the chip")
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: suggestion)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: focusSeconds), .completed, "control: the list hid")
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertTrue(waitForFocus(input, timeout: focusSeconds), "the input kept the keyboard after the pick")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up")

        let empty = app.descendants(matching: .any)["keyboardFocusChipEmptyArea"].firstMatch
        XCTAssertTrue(empty.exists, "control: the empty area below the field shows")
        empty.tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: focusSeconds), .completed, "a tap below the field closed the keyboard")
    }

    /// A new email's "Add recipient" sheet: a contact listed for what was typed counts as the field
    /// it completes, so the first tap on it adds the person with the keyboard kept, never only
    /// closing the keyboard. A tap on the sheet outside the field and its results still closes it.
    func testPickingAContactInAddRecipientAddsItOnTheFirstTap() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-add-recipient")
        defer { app.terminate() }

        let open = app.buttons["Add recipient"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        open.tap()
        let input = app.textFields["Name or email"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: focusSeconds), "control: the sheet opened")
        input.tap()
        XCTAssertTrue(waitForFocus(input, timeout: focusSeconds), "control: the search field has the keyboard")
        input.typeText("Sugg")
        let contact = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "suggested@example.com")).firstMatch
        XCTAssertTrue(contact.waitForExistence(timeout: focusSeconds), "control: the contact is listed")
        let shown = XCTAttachment(screenshot: app.screenshot())
        shown.name = "contact result row"
        shown.lifetime = .keepAlways
        add(shown)
        // The tap lands near the row's top-leading corner, in the list's row inset and away from
        // the words: the whole row is the result, not only its words.
        let row = app.cells.containing(NSPredicate(format: "label CONTAINS %@", "suggested@example.com")).firstMatch
        XCTAssertTrue(row.exists, "control: the contact's row is listed")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.1)).tap()
        let added = app.buttons.matching(identifier: "chatReplyToPerson")
            .containing(NSPredicate(format: "label CONTAINS %@", "Suggested Person")).firstMatch
        XCTAssertTrue(added.waitForExistence(timeout: focusSeconds), "the first tap added the contact to the list")
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the pick kept the keyboard")

        app.staticTexts["Add someone"].firstMatch.tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: focusSeconds), .completed, "a tap outside the field closed the keyboard")
        app.buttons["Done"].firstMatch.tap()
        let picked = app.staticTexts["keyboardFocusPicked"].firstMatch
        let done = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "suggested@example.com"), object: picked)
        XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: focusSeconds), .completed, "Done handed back the contact")
    }

    /// A rejected chip's own remove is drawn inside the recipient field's box: pressing it keeps the
    /// keyboard and removes the chip.
    func testRejectedChipRemoveInsideTheFieldKeepsTheKeyboard() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-chip")
        defer { app.terminate() }

        let input = app.textFields["recipientInput-to"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        let remove = app.buttons["Remove notanaddress"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: waitSeconds), "control: the rejected chip shows its remove")
        input.tap()
        XCTAssertTrue(waitForFocus(input, timeout: focusSeconds), "control: the recipient input has the keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: focusSeconds), "control: the keyboard is up")
        remove.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: remove)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: focusSeconds), .completed, "the rejected chip is gone")
        XCTAssertNotEqual(input.value as? String, "notanaddress", "control: removing is not editing")
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertTrue(waitForFocus(input, timeout: focusSeconds), "the input kept the keyboard after the rejected chip's remove")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up")
    }

    /// A view drawn over part of a marked recipient field is not the field: a tap on it closes the keyboard.
    func testTapOnAViewOverAFieldClosesTheKeyboard() {
        tapClosesTheKeyboard(on: "keyboardFocusCover")
    }

    /// The part of a marked recipient field scrolled out of its scroll view is not drawn: a tap on
    /// the empty area where it would be closes the keyboard.
    func testTapOverTheClippedPartOfAFieldClosesTheKeyboard() {
        tapClosesTheKeyboard(on: "keyboardFocusClippedArea")
    }

    /// With "Other field" holding the keyboard on the covered fixture, a tap on `identifier` closes it.
    private func tapClosesTheKeyboard(on identifier: String) {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-covered")
        defer { app.terminate() }

        let other = app.textFields["Other field"].firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        let target = app.descendants(matching: .any)[identifier].firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: waitSeconds), "control: the tap target shows")
        other.tap()
        other.typeText("Cover text")
        XCTAssertTrue(waitForFocus(other, timeout: focusSeconds), "control: the other field has the keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: focusSeconds), "control: the keyboard is up")
        // Near the top of the target: over the field the cover lies on, or just below the scroll view.
        target.coordinate(withNormalizedOffset: CGVector(dx: singleLineOffset, dy: caretTapOffset)).tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: focusSeconds), .completed, "the tap closed the keyboard")
    }

    /// An attachment's remove sits outside every field's box, so its tap closes the keyboard.
    func testAttachmentRemoveOutsideTheFieldClosesTheKeyboard() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-chip")
        defer { app.terminate() }

        let input = app.textFields["recipientInput-to"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        let remove = app.buttons["Remove attachment"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: waitSeconds), "control: the attachment row shows its remove")
        input.tap()
        XCTAssertTrue(waitForFocus(input, timeout: focusSeconds), "control: the recipient input has the keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: focusSeconds), "control: the keyboard is up")
        remove.tap()
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: remove)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: focusSeconds), .completed, "control: the attachment row is gone")
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: focusSeconds), .completed, "the tap outside the field closed the keyboard")
    }

    /// Search's clear button is drawn inside the search box, so it counts as a tap on the field: the
    /// text is cleared and the keyboard stays.
    func testSearchClearInsideTheFieldKeepsTheKeyboard() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-search")
        defer { app.terminate() }

        XCTAssertTrue(app.buttons["Open search"].firstMatch.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        app.buttons["Open search"].firstMatch.tap()
        let search = app.textFields["Search emails..."].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: waitSeconds), "control: the search sheet opened")
        XCTAssertTrue(waitForFocus(search, timeout: focusSeconds), "control: the search field has the keyboard")
        search.typeText("Clear text")
        let clear = app.buttons["Clear search"].firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: focusSeconds), "control: the clear button shows")
        clear.tap()
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: clear)
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: focusSeconds), .completed, "control: the clear button went with the text")
        XCTAssertNotEqual(search.value as? String, "Clear text", "the text is cleared")
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertTrue(waitForFocus(search, timeout: focusSeconds), "the search field kept the keyboard after clear")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up")
    }

    func testBulletListAddKeepsTheInputFocused() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-bullet")
        defer { app.terminate() }

        let field = app.textFields["Add item..."].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: waitSeconds), "control: the list opened")
        let item = "Bullet rule \(UUID().uuidString.prefix(6))"
        field.tap()
        field.typeText(item)
        XCTAssertTrue(waitForFocus(field, timeout: focusSeconds), "control: the input has the keyboard")
        app.buttons["Add"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts[item].waitForExistence(timeout: focusSeconds), "control: Add added the row")
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertNotEqual(field.value as? String, item, "the input was cleared")
        XCTAssertTrue(waitForFocus(field, timeout: focusSeconds), "the input kept the keyboard after Add")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up")
    }

    func testSearchOpenedFromItsButtonHasTheKeyboard() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-search")
        defer { app.terminate() }

        let other = app.textFields["Other field"].firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        other.tap()
        XCTAssertTrue(waitForFocus(other, timeout: focusSeconds), "control: the other field has the keyboard")
        app.buttons["Open search"].firstMatch.tap()
        let search = app.textFields["Search emails..."].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: waitSeconds), "control: the search sheet opened")
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertTrue(waitForFocus(search, timeout: focusSeconds), "the search field has the keyboard once the sheet settles")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up")
    }

    func testForkAndResendKeepsTheFilledInputFocused() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-fork")
        defer { app.terminate() }

        let pill = app.descendants(matching: .any)["chatPill"].firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: waitSeconds), "control: the chat pill shows")
        pill.tap()
        // The first open asks once whether to auto-start dictation.
        let noThanks = app.alerts["Auto-Enable Dictation"].buttons["No Thanks"]
        if noThanks.waitForExistence(timeout: focusSeconds) { noThanks.tap() }
        let pages = app.collectionViews.firstMatch
        XCTAssertTrue(pages.waitForExistence(timeout: focusSeconds), "control: the chat pages show")
        let question = "Keyboard focus fixture question"
        let bubble = app.staticTexts[question].firstMatch
        for _ in 0..<3 where !bubble.exists {
            pages.swipeRight()
            _ = bubble.waitForExistence(timeout: focusSeconds)
        }
        XCTAssertTrue(bubble.exists, "control: the past session shows its question")
        bubble.press(forDuration: 1.0)
        let fork = app.buttons["Fork and re-send"].firstMatch
        XCTAssertTrue(fork.waitForExistence(timeout: focusSeconds), "control: the menu offers Fork and re-send")
        fork.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        let input = app.descendants(matching: .any).matching(NSPredicate(
            format: "(elementType == %d OR elementType == %d) AND value == %@",
            XCUIElement.ElementType.textField.rawValue, XCUIElement.ElementType.textView.rawValue, question)).firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: focusSeconds), "the input holds the question")
        let marker = app.descendants(matching: .any)["chatReplyFieldFocus"].firstMatch
        XCTAssertTrue(marker.waitForExistence(timeout: focusSeconds), "control: the focus marker shows")
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'focused'"), object: marker)
        XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: focusSeconds), .completed, "the input kept the keyboard after the menu closed")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up")
    }

    /// Send sits outside the chat input's box: with text typed and the keyboard up, its tap sends
    /// the text (it leaves the input) and closes the keyboard.
    func testChatSendClosesTheKeyboard() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-fork")
        defer { app.terminate() }

        let text = "Send fixture \(UUID().uuidString.prefix(6))"
        let input = openChatInputWithText(text, in: app)
        let send = app.buttons["chatSend"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: focusSeconds), "control: Send shows")
        XCTAssertTrue(send.isEnabled, "control: Send is enabled with text typed")
        send.tap()
        let sent = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", text), object: input)
        XCTAssertEqual(XCTWaiter.wait(for: [sent], timeout: focusSeconds), .completed, "Send acted: the text left the input")
        assertChatKeyboardClosed(in: app, after: "Send")
    }

    /// The mic sits outside the chat input's box: with text typed and the keyboard up, its tap closes
    /// the keyboard, and the mic acted (it no longer offers Dictate) or was disabled offline.
    func testChatMicClosesTheKeyboard() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-fork")
        defer { app.terminate() }

        _ = openChatInputWithText("Mic fixture \(UUID().uuidString.prefix(6))", in: app)
        // The keyboard's own dictation key is also labelled Dictate (identifier "dictation"); the chat's mic is the other one.
        let mic = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", "Dictate", "dictation")).firstMatch
        XCTAssertTrue(mic.waitForExistence(timeout: focusSeconds), "control: the mic shows")
        let micEnabled = mic.isEnabled
        mic.tap()
        assertChatKeyboardClosed(in: app, after: "the mic")
        if micEnabled {
            let acted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: mic)
            XCTAssertEqual(XCTWaiter.wait(for: [acted], timeout: focusSeconds), .completed, "the mic acted: it no longer offers Dictate")
        }
    }

    /// Opens the fork fixture's chat, types `text` into its input and returns the input once it has
    /// the keyboard.
    private func openChatInputWithText(_ text: String, in app: XCUIApplication) -> XCUIElement {
        let pill = app.descendants(matching: .any)["chatPill"].firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: waitSeconds), "control: the chat pill shows")
        pill.tap()
        // The first open asks once whether to auto-start dictation.
        let noThanks = app.alerts["Auto-Enable Dictation"].buttons["No Thanks"]
        if noThanks.waitForExistence(timeout: focusSeconds) { noThanks.tap() }
        let input = app.descendants(matching: .any).matching(NSPredicate(
            format: "(elementType == %d OR elementType == %d) AND placeholderValue != %@",
            XCUIElement.ElementType.textField.rawValue, XCUIElement.ElementType.textView.rawValue,
            "Other field")).firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: focusSeconds), "control: the chat input shows")
        input.tap()
        input.typeText(text)
        let marker = app.descendants(matching: .any)["chatReplyFieldFocus"].firstMatch
        XCTAssertTrue(marker.waitForExistence(timeout: focusSeconds), "control: the focus marker shows")
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'focused'"), object: marker)
        XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: focusSeconds), .completed, "control: the chat input has the keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: focusSeconds), "control: the keyboard is up")
        return input
    }

    private func assertChatKeyboardClosed(in app: XCUIApplication, after control: String) {
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: focusSeconds), .completed, "\(control) closed the keyboard")
        let marker = app.descendants(matching: .any)["chatReplyFieldFocus"].firstMatch
        let unfocused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'unfocused'"), object: marker)
        XCTAssertEqual(XCTWaiter.wait(for: [unfocused], timeout: focusSeconds), .completed, "and the chat input lost focus")
    }

    func testTapInsideAFocusedSingleLineFieldKeepsTheKeyboard() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-caret")
        defer { app.terminate() }

        let field = app.textFields["Other field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        tapInsideKeepsTheKeyboard(field, in: app)
    }

    func testTapInsideAFocusedMultiLineFieldKeepsTheKeyboard() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-caret")
        defer { app.terminate() }

        let field = multiLineField(in: app)
        XCTAssertTrue(field.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        tapInsideKeepsTheKeyboard(field, in: app)
    }

    /// The dismiss rule itself: a tap on empty space outside every input closes the keyboard.
    func testTapOnEmptySpaceDismissesTheKeyboard() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-caret")
        defer { app.terminate() }

        let field = app.textFields["Other field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        let empty = app.descendants(matching: .any)["keyboardFocusEmptyArea"].firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: waitSeconds), "control: the empty area shows")
        field.tap()
        field.typeText("Dismiss text")
        XCTAssertTrue(waitForFocus(field, timeout: focusSeconds), "control: the field has the keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: focusSeconds), "control: the keyboard is up")
        empty.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: focusSeconds), .completed, "the tap outside closed the keyboard")
        let unfocused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == false"), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [unfocused], timeout: focusSeconds), .completed, "and the field lost focus")
    }

    func testSelectCopyPasteInAFocusedSingleLineFieldKeepsTheKeyboard() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-caret")
        defer { app.terminate() }

        let field = app.textFields["Other field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        selectCopyPasteKeepsTheKeyboard(field, lineOffset: singleLineOffset, in: app)
    }

    func testSelectCopyPasteInAFocusedMultiLineFieldKeepsTheKeyboard() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-caret")
        defer { app.terminate() }

        let field = multiLineField(in: app)
        XCTAssertTrue(field.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        selectCopyPasteKeepsTheKeyboard(field, lineOffset: caretTapOffset, in: app)
    }

    func testSelectCopyPasteInAFocusedTextEditorKeepsTheKeyboard() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-caret")
        defer { app.terminate() }

        let editor = app.textViews["keyboardFocusTextEditor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: waitSeconds), "control: the fixture opened")
        selectCopyPasteKeepsTheKeyboard(editor, lineOffset: caretTapOffset, in: app)
    }

    /// Focuses `field` and types one word; double taps the word to select it, chooses Copy from the edit
    /// menu, taps at the end of the text, taps the caret and chooses Paste. The selection (Copy offered) and the
    /// pasted word (now there twice) are the controls; the field must keep the keyboard after each step.
    /// `lineOffset` is the vertical fraction of the field's frame where its first line sits.
    /// XCUITest has no API for a selection handle, so a handle drag is not exercised here.
    private func selectCopyPasteKeepsTheKeyboard(_ field: XCUIElement, lineOffset: CGFloat, in app: XCUIApplication) {
        // A dictionary word: a double tap on a misspelled word opens the spelling-replacements
        // menu (no Copy) instead of the edit menu. The field starts empty, so the word is the only
        // text and the Paste count below stays exact.
        let word = selectWord
        field.tap()
        field.typeText(word)
        XCTAssertTrue(waitForFocus(field, timeout: focusSeconds), "control: the field has the keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: focusSeconds), "control: the keyboard is up")

        field.coordinate(withNormalizedOffset: CGVector(dx: wordTapOffset, dy: lineOffset)).doubleTap()
        let copy = editMenuItem("Copy", in: app)
        XCTAssertTrue(copy.waitForExistence(timeout: focusSeconds), "control: the double tap selected the word (Copy offered)")
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertTrue(waitForFocus(field, timeout: focusSeconds), "the field kept focus after selecting a word")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up after selecting")

        copy.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertTrue(waitForFocus(field, timeout: focusSeconds), "the field kept focus after Copy")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up after Copy")

        // On iOS 26 a long press only moves the caret (no edit menu). A tap places the caret at the
        // end; a second, separate tap on the caret opens the edit menu with Paste.
        let end = field.coordinate(withNormalizedOffset: CGVector(dx: endTapOffset, dy: lineOffset))
        end.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up after the caret tap")
        end.tap()
        let paste = editMenuItem("Paste", in: app)
        XCTAssertTrue(paste.waitForExistence(timeout: focusSeconds), "control: the tap on the caret offered Paste")
        paste.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        let value = field.value as? String ?? ""
        XCTAssertEqual(value.components(separatedBy: word).count - 1, 2, "control: Paste put the copied word in again")
        XCTAssertTrue(waitForFocus(field, timeout: focusSeconds), "the field kept focus after Paste")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up after Paste")
    }

    /// The fixture's multi-line field, by identifier: once it holds text its placeholder is no
    /// longer exposed, so a placeholder query stops resolving after typing.
    private func multiLineField(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "(elementType == %d OR elementType == %d) AND identifier == %@",
            XCUIElement.ElementType.textField.rawValue, XCUIElement.ElementType.textView.rawValue,
            "keyboardFocusMultiLineField")).firstMatch
    }

    /// An edit-menu command by its visible title; the menu shows it as a menu item or a button.
    private func editMenuItem(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "(elementType == %d OR elementType == %d) AND label == %@",
            XCUIElement.ElementType.menuItem.rawValue, XCUIElement.ElementType.button.rawValue, title)).firstMatch
    }

    /// Focuses `field`, types into it, then taps inside it away from the caret, as a user moving the
    /// caret does; the field must keep the keyboard.
    private func tapInsideKeepsTheKeyboard(_ field: XCUIElement, in app: XCUIApplication) {
        field.tap()
        field.typeText("Caret text \(UUID().uuidString.prefix(6))")
        XCTAssertTrue(waitForFocus(field, timeout: focusSeconds), "control: the field has the keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: focusSeconds), "control: the keyboard is up")
        // Near the start of the text, away from the caret at its end.
        field.coordinate(withNormalizedOffset: CGVector(dx: caretTapOffset, dy: caretTapOffset)).tap()
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertTrue(waitForFocus(field, timeout: focusSeconds), "the field kept focus after a tap inside it")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up")
    }

    // MARK: - Whole screens: the keyboard goes away

    func testSignInKeyboardGoesAway() {
        let app = launch("--keyboard-focus-screen=signIn")
        defer { app.terminate() }
        app.buttons["Sign in with Email"].firstMatch.tap()
        let field = app.textFields["email@example.com"].firstMatch
        keyboardGoesAway(from: field, tapping: app.staticTexts["Enter your email"].firstMatch, in: app)

        // With the keyboard up, a button does its job on the first tap.
        raiseKeyboard(on: field, in: app)
        app.buttons["Back to sign in options"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Sign in with Email"].firstMatch.waitForExistence(timeout: focusSeconds), "one tap went back")
    }

    func testAddAccountKeyboardGoesAway() {
        let app = launch("--keyboard-focus-screen=addAccount")
        defer { app.terminate() }
        app.buttons["Other (IMAP)"].firstMatch.tap()
        let name = app.textFields["Name"].firstMatch
        keyboardGoesAway(from: name, tapping: app.staticTexts["Choose your email provider"].firstMatch, in: app)
        raiseKeyboard(on: name, in: app)
        oneTapMovesTheKeyboard(to: app.textFields["Email"].firstMatch, in: app)
        let calendarToo = app.switches["Also connect iCloud Calendar"].firstMatch
        oneTapWorks(on: app.buttons["iCloud"].firstMatch, in: app, before: !calendarToo.exists) {
            calendarToo.waitForExistence(timeout: focusSeconds)
        }
    }

    func testAddICloudKeyboardGoesAway() {
        let app = launch("--keyboard-focus-screen=addICloud")
        defer { app.terminate() }
        let email = app.textFields["Apple ID Email"].firstMatch
        keyboardGoesAway(from: email, tapping: app.staticTexts["Connect your iCloud"].firstMatch, in: app)
        raiseKeyboard(on: email, in: app)
        oneTapMovesTheKeyboard(to: app.secureTextFields["App-Specific Password"].firstMatch, in: app)
        let calendarOnly = app.buttons["Calendar Only"].firstMatch
        oneTapWorks(on: calendarOnly, in: app, before: !calendarOnly.isSelected) {
            let chosen = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isSelected == true"), object: calendarOnly)
            return XCTWaiter.wait(for: [chosen], timeout: focusSeconds) == .completed
        }
    }

    func testAddCalendarKeyboardGoesAway() {
        let app = launch("--keyboard-focus-screen=addCalendar")
        defer { app.terminate() }
        app.buttons["Other CalDAV"].firstMatch.tap()
        let server = app.textFields["CalDAV Server URL"].firstMatch
        keyboardGoesAway(from: server, tapping: app.staticTexts["Choose your calendar provider"].firstMatch, in: app)
        raiseKeyboard(on: server, in: app)
        oneTapMovesTheKeyboard(to: app.textFields["Username"].firstMatch, in: app)
        let appleId = app.textFields["Apple ID Email"].firstMatch
        oneTapWorks(on: app.buttons["iCloud Calendar"].firstMatch, in: app, before: !appleId.exists) {
            appleId.waitForExistence(timeout: focusSeconds)
        }
    }

    func testActionRulesKeyboardGoesAway() {
        listKeyboardGoesAway("actionRules")
    }

    func testCompositionKeyboardGoesAway() {
        listKeyboardGoesAway("composition")
    }

    func testKnowledgeBaseKeyboardGoesAway() {
        listKeyboardGoesAway("knowledgeBase")
    }

    // At its end, a page moves down when the keyboard closes under it. A button there still does its job
    // on the first tap: the tap must not be lost to what moved under the finger.

    func testAddAtTheEndOfAListWorksOnTheFirstTap() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-screen=actionRules")
        defer { app.terminate() }
        let reset = app.buttons["Reset to Defaults"].firstMatch
        closingTheKeyboardMovesTheEnd(reset, in: app)
        raiseKeyboardAtTheEnd(reset, in: app)
        let line = "Line \(UUID().uuidString.prefix(6))"
        app.typeText(line)
        scrollToTheEnd(reset, in: app)
        lowest(app.buttons.matching(identifier: "Add"))?.tap()
        XCTAssertTrue(app.staticTexts[line].waitForExistence(timeout: focusSeconds), "one tap on Add added the line")
        addedOnce(line, in: app)
    }

    func testTheLastButtonOfAListWorksOnTheFirstTap() {
        continueAfterFailure = false
        let app = launch("--keyboard-focus-screen=actionRules")
        defer { app.terminate() }
        let reset = app.buttons["Reset to Defaults"].firstMatch
        closingTheKeyboardMovesTheEnd(reset, in: app)
        raiseKeyboardAtTheEnd(reset, in: app)
        reset.tap()
        XCTAssertTrue(app.buttons["Reset"].firstMatch.waitForExistence(timeout: focusSeconds), "one tap on Reset to Defaults asked")
    }

    /// The space the list leaves around a row's content is its button too, with the keyboard down (the control) and up.
    func testTheEdgeOfTheLastRowWorksOnTheFirstTap() {
        continueAfterFailure = false
        for keyboardUp in [false, true] {
            let app = launch("--keyboard-focus-screen=actionRules")
            defer { app.terminate() }
            let reset = app.buttons["Reset to Defaults"].firstMatch
            XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: waitSeconds), "control: the page opened")
            if keyboardUp { raiseKeyboardAtTheEnd(reset, in: app) } else { scrollToTheEnd(reset, in: app) }
            let row = lowest(app.cells.containing(.button, identifier: "Reset to Defaults"))
            XCTAssertNotNil(row, "control: the row is listed")
            row?.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
            XCTAssertTrue(app.buttons["Reset"].firstMatch.waitForExistence(timeout: focusSeconds), "one tap on the row's edge asked, keyboard up: \(keyboardUp)")
        }
    }

    func testTheEdgeOfAddWorksOnTheFirstTap() {
        continueAfterFailure = false
        for keyboardUp in [false, true] {
            let app = launch("--keyboard-focus-screen=actionRules")
            defer { app.terminate() }
            let reset = app.buttons["Reset to Defaults"].firstMatch
            XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: waitSeconds), "control: the page opened")
            raiseKeyboardAtTheEnd(reset, in: app)
            let line = "Line \(UUID().uuidString.prefix(6))"
            app.typeText(line)
            if !keyboardUp {
                app.navigationBars.firstMatch.tap()
                XCTAssertTrue(keyboardIsGone(in: app), "control: the keyboard closed")
            }
            scrollToTheEnd(reset, in: app)
            XCTAssertEqual(app.keyboards.firstMatch.exists, keyboardUp, "control: the scroll left the keyboard as it was")
            let row = lowest(app.cells.containing(.button, identifier: "Add"))
            XCTAssertNotNil(row, "control: the row is listed")
            row?.coordinate(withNormalizedOffset: CGVector(dx: 0.975, dy: 0.5)).tap()
            XCTAssertTrue(app.staticTexts[line].waitForExistence(timeout: focusSeconds), "one tap beside Add added the line, keyboard up: \(keyboardUp)")
            addedOnce(line, in: app)
        }
    }

    func testTheLastButtonOfTheSignInPageWorksOnTheFirstTap() {
        continueAfterFailure = false
        // Large text: the page is longer than the space above the keyboard.
        let app = launch("--keyboard-focus-screen=signIn", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL")
        defer { app.terminate() }
        let withEmail = app.buttons["Sign in with Email"].firstMatch
        XCTAssertTrue(withEmail.waitForExistence(timeout: waitSeconds), "control: the page opened")
        withEmail.tap()
        let back = app.buttons["Back to sign in options"].firstMatch
        closingTheKeyboardMovesTheEnd(back, in: app)
        raiseKeyboardAtTheEnd(back, in: app)
        back.tap()
        XCTAssertTrue(withEmail.waitForExistence(timeout: focusSeconds), "one tap went back")
    }

    /// Control: with the page at its end, closing the keyboard moves `last` away from the finger.
    private func closingTheKeyboardMovesTheEnd(_ last: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: waitSeconds), "control: the page opened")
        raiseKeyboardAtTheEnd(last, in: app)
        let before = last.frame.minY
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.3)).tap()
        XCTAssertTrue(keyboardIsGone(in: app), "control: the keyboard closed")
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertGreaterThan(last.frame.minY - before, last.frame.height, "control: the page moved by more than the button")
    }

    /// The keyboard up in the page's last field, and the page scrolled to its end above it.
    private func raiseKeyboardAtTheEnd(_ last: XCUIElement, in app: XCUIApplication) {
        scrollToTheEnd(last, in: app)
        guard let field = lowest(app.textFields) else { return XCTFail("control: a field shows") }
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: focusSeconds), "control: the keyboard is up")
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        scrollToTheEnd(last, in: app)
        XCTAssertTrue(app.keyboards.firstMatch.exists, "control: scrolling to the end kept the keyboard")
    }

    /// Drags the page up, beside its rows' content, until `last` is wholly above the keyboard.
    private func scrollToTheEnd(_ last: XCUIElement, in app: XCUIApplication) {
        let page = app.windows.firstMatch
        for _ in 0..<endDrags where !isAboveTheKeyboard(last, in: app) {
            page.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.5))
                .press(forDuration: 0.05, thenDragTo: page.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.2)))
        }
        XCTAssertTrue(isAboveTheKeyboard(last, in: app), "control: the page is at its end")
    }

    private func isAboveTheKeyboard(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        guard element.exists, element.isHittable else { return false }
        let keyboard = app.keyboards.firstMatch
        let bottom = keyboard.exists ? keyboard.frame.minY : app.windows.firstMatch.frame.maxY
        return element.frame.maxY <= bottom
    }

    private func lowest(_ query: XCUIElementQuery) -> XCUIElement? {
        query.allElementsBoundByIndex.filter(\.isHittable).max { $0.frame.maxY < $1.frame.maxY }
    }

    /// A Settings list: its navigation bar is outside every field, and Add keeps the keyboard in its field.
    private func listKeyboardGoesAway(_ screen: String) {
        let app = launch("--keyboard-focus-screen=\(screen)")
        defer { app.terminate() }
        let field = app.textFields.firstMatch
        keyboardGoesAway(from: field, tapping: app.navigationBars.firstMatch, in: app)
        let line = "Line \(UUID().uuidString.prefix(6))"
        raiseKeyboard(on: field, in: app)
        field.typeText(line)
        app.buttons["Add"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts[line].waitForExistence(timeout: focusSeconds), "one tap added the line")
        addedOnce(line, in: app)
        // Only Add's own row keeps the keyboard, not the lines above it.
        XCTAssertTrue(app.keyboards.firstMatch.exists, "control: Add kept the keyboard")
        app.staticTexts[line].firstMatch.tap()
        XCTAssertTrue(keyboardIsGone(in: app), "a tap on the line above Add put the keyboard away")
    }

    private func addedOnce(_ line: String, in app: XCUIApplication) {
        // Long enough for a second add to have landed.
        RunLoop.current.run(until: Date().addingTimeInterval(holdSeconds))
        XCTAssertEqual(app.staticTexts.matching(identifier: line).count, 1, "one tap added the line once")
    }

    /// The keyboard `field` raised goes away on a tap outside every field, and on a drag down the page.
    private func keyboardGoesAway(from field: XCUIElement, tapping outside: XCUIElement, in app: XCUIApplication) {
        raiseKeyboard(on: field, in: app)
        outside.tap()
        XCTAssertTrue(keyboardIsGone(in: app), "a tap outside put the keyboard away")
        raiseKeyboard(on: field, in: app)
        let page = app.windows.firstMatch
        page.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.4))
            .press(forDuration: 0.05, thenDragTo: page.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.98)))
        XCTAssertTrue(keyboardIsGone(in: app), "a drag down the page put the keyboard away")
    }

    private func raiseKeyboard(on field: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(field.waitForExistence(timeout: waitSeconds), "control: the field shows")
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: focusSeconds), "control: the keyboard is up")
    }

    private func oneTapMovesTheKeyboard(to other: XCUIElement, in app: XCUIApplication) {
        other.tap()
        XCTAssertTrue(waitForFocus(other, timeout: focusSeconds), "one tap moved the keyboard to the other field")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and the keyboard is up")
    }

    /// With the keyboard up, one tap on `button` does its job at once instead of only putting the keyboard away.
    private func oneTapWorks(on button: XCUIElement, in app: XCUIApplication, before: Bool, does job: () -> Bool) {
        XCTAssertTrue(app.keyboards.firstMatch.exists, "control: the keyboard is up")
        XCTAssertTrue(isAboveTheKeyboard(button, in: app), "control: the button shows above the keyboard")
        XCTAssertTrue(before, "control: the button's job isn't done yet")
        button.tap()
        XCTAssertTrue(job(), "one tap on the button did its job")
    }

    private func keyboardIsGone(in app: XCUIApplication) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        return XCTWaiter.wait(for: [gone], timeout: focusSeconds) == .completed
    }

    private func launch(_ mode: String...) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--screenshot-splash", "--keyboard-focus-ui-test"] + mode
        app.launch()
        return app
    }

    private func waitForFocus(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
