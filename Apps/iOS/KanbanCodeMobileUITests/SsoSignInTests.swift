import XCTest

/// A vault approval held on the AWS sign-in the Mac started: the request
/// shows the code and a Sign in to AWS button. Needs a demo master that
/// lists such a request (`kanban-code-remote-demo --attention <file>`, with
/// a request whose `ssoSignIn` is waiting), paired through
/// TEST_RUNNER_KC_SSO_PAIR_LINK; skipped without it.
final class SsoSignInTests: KanbanUITestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["KC_SSO_PAIR_LINK"] != nil else {
            throw XCTSkip("Set TEST_RUNNER_KC_SSO_PAIR_LINK to a demo started with --attention")
        }
        try launch(linkKey: "KC_SSO_PAIR_LINK")
    }

    func testHeldApprovalShowsTheCodeAndTheSignInButton() throws {
        let banner = app.buttons["attentionBanner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 15))
        banner.tap()
        // The list row's identifier covers its children, so match by text.
        let signIn = app.buttons["Sign in to AWS"]
        if !signIn.waitForExistence(timeout: 10) { dump("sso-signin") }
        XCTAssertTrue(signIn.exists)
        let code = app.staticTexts.matching(NSPredicate(format: "label MATCHES '[A-Z0-9]{4}-[A-Z0-9]{4}'")).firstMatch
        XCTAssertTrue(code.exists)
        shot("sso-signin-needs-you")
        // The button opens the sign-in page in Safari, on the phone.
        signIn.tap()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 15))
    }
}
