import XCTest
@testable import KanbanCodeMobile

final class PushTapTests: XCTestCase {
    @MainActor func testARequestOfACardOpensTheRequestNotTheCard() {
        let payload = PushPayload(["kanbancode": ["attention": "vault_1", "card": "card_1", "machine": "mac"]])
        XCTAssertEqual(PushTap.target(of: payload), .attention("vault_1"))
    }

    @MainActor func testACardOnlyPushOpensTheCard() {
        XCTAssertEqual(PushTap.target(of: PushPayload(["kanbancode": ["card": "card_1"]])), .card("card_1"))
    }

    @MainActor func testATapBeforeTheBoardIsUpWaitsUntilTakenOnce() {
        let tap = PushTap.shared
        _ = tap.take()
        tap.open(PushPayload(["kanbancode": ["attention": "vault_2"]]))
        XCTAssertEqual(tap.take(), .attention("vault_2"))
        XCTAssertNil(tap.take())
    }
}
