import XCTest
@testable import KanbanCodeMobile

final class SidebarRevealTests: XCTestCase {
    @MainActor private func cards(_ prefix: String, _ count: Int) -> [SidebarReveal.Card] {
        (0..<count).map { SidebarReveal.Card(id: "\(prefix)\($0)") }
    }

    @MainActor func testACardInSightScrollsWithoutExpanding() {
        let sections = [SidebarReveal.Section(id: "pinned", cards: cards("p", 2)),
                        SidebarReveal.Section(id: "inProgress", cards: cards("c", 20))]
        let plan = SidebarReveal.plan(for: .card("c3"), sections: sections, expanded: [],
                                      previewCount: 15, collapses: true)
        XCTAssertEqual(plan, .init(rowId: "card-c3", expand: nil))
    }

    @MainActor func testACardPastShowAllExpandsItsSection() {
        let sections = [SidebarReveal.Section(id: "pinned", cards: cards("p", 2)),
                        SidebarReveal.Section(id: "inProgress", cards: cards("c", 20))]
        let plan = SidebarReveal.plan(for: .card("c15"), sections: sections, expanded: [],
                                      previewCount: 15, collapses: true)
        XCTAssertEqual(plan, .init(rowId: "card-c15", expand: "inProgress"))
    }

    @MainActor func testAnExpandedSectionOrASearchNeedsNoExpanding() {
        let sections = [SidebarReveal.Section(id: "done", cards: cards("d", 30))]
        XCTAssertEqual(SidebarReveal.plan(for: .card("d29"), sections: sections, expanded: ["done"],
                                          previewCount: 15, collapses: true)?.expand, nil)
        XCTAssertEqual(SidebarReveal.plan(for: .card("d29"), sections: sections, expanded: [],
                                          previewCount: 15, collapses: false)?.expand, nil)
    }

    @MainActor func testAConversationLandsOnItsRowAndExpandsItsCardsSection() {
        var list = cards("c", 20)
        list[18] = SidebarReveal.Card(id: "c18", conversationIds: ["conv1", "conv2"])
        let sections = [SidebarReveal.Section(id: "backlog", cards: list)]
        let route = BoardRoute.conversation(ConversationRoute(cardId: "c18", id: "conv2"))
        let plan = SidebarReveal.plan(for: route, sections: sections, expanded: [],
                                      previewCount: 15, collapses: true)
        XCTAssertEqual(plan, .init(rowId: "conversation-c18-conv2", expand: "backlog"))
    }

    @MainActor func testAConversationNotListedUnderItsCardFallsBackToTheCard() {
        let sections = [SidebarReveal.Section(id: "live", cards: [SidebarReveal.Card(id: "c1")])]
        let route = BoardRoute.conversation(ConversationRoute(cardId: "c1", id: "gone"))
        XCTAssertEqual(SidebarReveal.plan(for: route, sections: sections, expanded: [],
                                          previewCount: 15, collapses: true),
                       .init(rowId: "card-c1", expand: nil))
    }

    @MainActor func testASearchHitConversationScrollsToTheFoundRow() {
        let route = BoardRoute.conversation(ConversationRoute(cardId: "x", id: "conv"))
        let plan = SidebarReveal.plan(for: route, sections: [], expanded: [], previewCount: 15,
                                      collapses: false, foundConversations: [(cardId: "x", conversationId: "conv")])
        XCTAssertEqual(plan, .init(rowId: "found-conversation-x-conv", expand: nil))
    }

    @MainActor func testAnArchivedCardOnlyShowsInASearchAndExpandsNothing() {
        let sections = [SidebarReveal.Section(id: "done", cards: cards("d", 30))]
        XCTAssertNil(SidebarReveal.plan(for: .card("archived"), sections: sections, expanded: [],
                                        previewCount: 15, collapses: true))
        XCTAssertEqual(SidebarReveal.plan(for: .card("archived"), sections: sections, expanded: [],
                                          previewCount: 15, collapses: false, olderCardIds: ["archived"]),
                       .init(rowId: "older-archived", expand: nil))
    }
}
