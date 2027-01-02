import XCTest

extension ConversationUITests {
    @MainActor func testNativeAttachmentPickersKeepDraftWhenCancelled() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        defer { app.terminate() }
        let messageField = app.descendants(matching: .any).matching(identifier: "message").firstMatch
        messageField.tap(); messageField.typeText("Keep this draft while I choose a file.")
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        let attach = app.buttons["attachFiles"]
        XCTAssertTrue(attach.waitForExistence(timeout: 5))
        attach.tap(); app.buttons["Photos"].tap()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        shot("attachment-import-01-photos-picker")
        cancel.tap()
        XCTAssertTrue(attach.waitForExistence(timeout: 5))
        XCTAssertEqual(messageField.value as? String, "Keep this draft while I choose a file.")
        attach.tap(); app.buttons["Choose files"].tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        shot("attachment-import-02-files-picker")
        cancel.tap()
        XCTAssertTrue(attach.waitForExistence(timeout: 5))
        XCTAssertEqual(messageField.value as? String, "Keep this draft while I choose a file.")
        shot("attachment-import-03-draft-retained")
    }

    @MainActor func testMessageShareLinkOpensSystemShareSheet() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        defer { app.terminate() }
        let messageField = app.descendants(matching: .any).matching(identifier: "message").firstMatch
        let text = "Share this conversation message."
        messageField.tap(); messageField.typeText(text)
        app.buttons["Send message"].tap()
        let message = app.staticTexts[text].firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        message.press(forDuration: 1)
        let share = app.buttons["Share message"]
        XCTAssertTrue(share.waitForExistence(timeout: 5))
        share.tap()
        let sheet = app.otherElements["ActivityListView"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        XCTAssertTrue(sheet.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Copy")).firstMatch.waitForExistence(timeout: 5))
        shot("attachment-share-01-message-system-sheet")
    }

    @MainActor func testAttachmentShareLinkOpensSystemShareSheet() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        defer { app.terminate() }
        try control(["attachmentContent": true])
        let attachment = app.buttons["attachment-77777777-7777-4777-8777-777777777777"]
        XCTAssertTrue(attachment.waitForExistence(timeout: 10))
        attachment.press(forDuration: 1)
        let share = app.buttons["Share file"]
        XCTAssertTrue(share.waitForExistence(timeout: 5))
        share.tap()
        let sheet = app.otherElements["ActivityListView"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        XCTAssertTrue(sheet.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Copy")).firstMatch.waitForExistence(timeout: 5))
        shot("attachment-share-02-file-system-sheet")
    }
}
