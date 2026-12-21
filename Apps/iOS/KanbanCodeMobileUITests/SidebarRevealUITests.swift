import XCTest

/// The board lands on the open card or conversation: showing all of a
/// column when the card sits past "Show all", and scrolling to it. Runs on
/// the demo master (KC_PAIR_LINK) with two cards per column before "Show
/// all", so card_wait (third in Live) starts hidden.
final class SidebarRevealUITests: KanbanUITestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        try launch(linkKey: "KC_PAIR_LINK", extraEnv: ["KANBANCODE_COLUMN_PREVIEW": "2"])
    }

    func testTheBoardLandsOnTheCardOpenedFromASearchAndOnItsConversation() throws {
        XCUIDevice.shared.orientation = .portrait
        if !app.buttons["card-card_busy"].waitForExistence(timeout: 40) { dump("reveal-no-board") }
        XCTAssertTrue(app.buttons["card-card_busy"].exists)
        XCTAssertFalse(app.buttons["card-card_wait"].exists, "card_wait shows before Show all")
        shot("reveal-01-collapsed")

        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        field.tap()
        field.typeText("dark mode")
        let found = app.buttons["card-card_wait"]
        XCTAssertTrue(found.waitForExistence(timeout: 15))
        found.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 15))
        shot("reveal-02-card-open")

        // Back on the board (a single stack) and out of the search.
        if !app.searchFields.firstMatch.isHittable { goBack() }
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        let clear = search.buttons["Clear text"]
        if clear.exists { clear.tap() }
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.waitForExistence(timeout: 2) { cancel.tap() }

        // card_wait only exists once Live shows all its cards.
        let row = app.buttons["card-card_wait"]
        XCTAssertTrue(waitFor(10) { row.exists && row.isHittable }, "the board did not land on the card opened")
        shot("reveal-03-landed-on-card")

        // A conversation of the card: back on the board lands on its row.
        let conversation = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation-card_wait-'")).firstMatch
        XCTAssertTrue(conversation.waitForExistence(timeout: 10), "card_wait lists no conversation")
        let conversationId = conversation.identifier
        conversation.tap()
        sleep(2)
        if !app.buttons[conversationId].isHittable { goBack() }
        let conversationRow = app.buttons[conversationId]
        XCTAssertTrue(waitFor(10) { conversationRow.exists && conversationRow.isHittable },
                      "the board did not land on the conversation opened")
        shot("reveal-04-landed-on-conversation")
    }

    /// Beside the open card (an iPad, an unfolded Duo): Back in the bar
    /// opens a card hidden behind "Show all" again, and the sidebar shows
    /// all of its column and lands on it.
    func testBackInTheBarLandsTheSidebarOnACardPastShowAll() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(app.buttons["card-card_busy"].waitForExistence(timeout: 40))
        guard app.descendants(matching: .any)["noCardOpen"].waitForExistence(timeout: 5) else {
            throw XCTSkip("compact width: the board is a single stack here")
        }
        let showAll = app.buttons["showAll-live"]
        XCTAssertTrue(showAll.waitForExistence(timeout: 5))
        showAll.tap()
        let wait = app.buttons["card-card_wait"]
        XCTAssertTrue(wait.waitForExistence(timeout: 5))
        wait.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 15))
        app.buttons["card-card_busy"].tap()
        XCTAssertTrue(app.otherElements["cardHeader"].staticTexts["Fix the flaky checkout test"].waitForExistence(timeout: 10))
        showAll.tap()
        XCTAssertTrue(waitFor(5) { !wait.exists }, "Show fewer kept card_wait")
        shot("reveal-05-regular-collapsed")

        app.buttons["historyBack"].tap()
        XCTAssertTrue(app.otherElements["cardHeader"].staticTexts["Add dark mode to settings"].waitForExistence(timeout: 10))
        XCTAssertTrue(waitFor(10) { wait.exists && wait.isHittable }, "the sidebar did not land on the card Back opened")
        XCTAssertEqual(showAll.label, "Show fewer")
        shot("reveal-06-regular-back-landed")
    }
}
