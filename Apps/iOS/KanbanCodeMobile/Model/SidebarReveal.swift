import Foundation

/// Where the sidebar scrolls to show the open card or conversation, and
/// which section has to show all its cards first so the row exists.
enum SidebarReveal {
    /// A section of the sidebar as the reveal sees it: its cards in order,
    /// with the conversations nested under each.
    struct Section: Equatable {
        let id: String
        let cards: [Card]
    }

    struct Card: Equatable {
        let id: String
        let conversationIds: [String]

        init(id: String, conversationIds: [String] = []) {
            self.id = id
            self.conversationIds = conversationIds
        }
    }

    struct Plan: Equatable {
        /// The id given to the row with `.id(_:)`, to scroll to.
        let rowId: String
        /// The section to expand before scrolling, when the row sits past
        /// its "Show all" limit.
        let expand: String?
    }

    static func cardRowId(_ cardId: String) -> String { "card-\(cardId)" }

    static func conversationRowId(cardId: String, conversationId: String) -> String {
        "conversation-\(cardId)-\(conversationId)"
    }

    static func foundConversationRowId(cardId: String, conversationId: String) -> String {
        "found-conversation-\(cardId)-\(conversationId)"
    }

    static func olderRowId(_ cardId: String) -> String { "older-\(cardId)" }

    /// The row to scroll to for `route`, or nil when the sidebar does not
    /// list it (an archived card outside a search, a filtered out project).
    ///
    /// - Parameters:
    ///   - collapses: sections cut at `previewCount` cards unless expanded;
    ///     false while searching, where every match shows.
    ///   - foundConversations: conversation search hits, as (card, conversation).
    ///   - olderCardIds: the "Archived and older" search rows. They are only
    ///     scrolled to, never opened: archived cards stay out of the board.
    static func plan(for route: BoardRoute,
                     sections: [Section],
                     expanded: Set<String>,
                     previewCount: Int,
                     collapses: Bool,
                     foundConversations: [(cardId: String, conversationId: String)] = [],
                     olderCardIds: [String] = []) -> Plan? {
        let cardId: String
        let conversationId: String?
        switch route {
        case .card(let id):
            cardId = id
            conversationId = nil
        case .conversation(let conversation):
            cardId = conversation.cardId
            conversationId = conversation.id
        }
        for section in sections {
            guard let index = section.cards.firstIndex(where: { $0.id == cardId }) else { continue }
            let card = section.cards[index]
            let hidden = collapses && section.cards.count > previewCount
                && !expanded.contains(section.id) && index >= previewCount
            let rowId: String
            if let conversationId, card.conversationIds.contains(conversationId) {
                rowId = conversationRowId(cardId: cardId, conversationId: conversationId)
            } else {
                rowId = cardRowId(cardId)
            }
            return Plan(rowId: rowId, expand: hidden ? section.id : nil)
        }
        if let conversationId,
           foundConversations.contains(where: { $0.cardId == cardId && $0.conversationId == conversationId }) {
            return Plan(rowId: foundConversationRowId(cardId: cardId, conversationId: conversationId), expand: nil)
        }
        if olderCardIds.contains(cardId) {
            return Plan(rowId: olderRowId(cardId), expand: nil)
        }
        return nil
    }
}
