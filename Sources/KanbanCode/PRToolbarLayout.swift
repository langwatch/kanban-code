import KanbanCodeCore

/// Which pull requests the card toolbar shows as pills and which go into the
/// "+N" menu. A card can link dozens of pull requests, and the toolbar has
/// room for a few: past that, macOS squeezes every pill down to an empty
/// capsule and keeps moving items in and out of its overflow menu.
///
/// The split depends only on the pull requests, never on a measured width, so
/// the toolbar content stays the same from one layout pass to the next.
struct PRToolbarLayout: Equatable {
    static let defaultMaxPills = 3

    /// Shown as pills: open pull requests first (most urgent status first),
    /// then the newest merged or closed ones.
    let pills: [PRLink]
    /// Everything else, in the same order, listed in the "+N" menu.
    let overflow: [PRLink]

    init(prLinks: [PRLink], maxPills: Int = PRToolbarLayout.defaultMaxPills) {
        let ordered = PRToolbarLayout.ordered(prLinks)
        let count = max(0, maxPills)
        // A "+1" menu takes the room of the pill it hides: show the pill.
        if ordered.count <= count + 1 {
            pills = ordered
            overflow = []
        } else {
            pills = Array(ordered.prefix(count))
            overflow = Array(ordered.dropFirst(count))
        }
    }

    static func ordered(_ prLinks: [PRLink]) -> [PRLink] {
        let open = prLinks.filter { !isDone($0) }.sortedByPRDisplayPriority
        let done = prLinks.filter(isDone).sorted {
            let leftRank = prStatusDisplayRank($0.status)
            let rightRank = prStatusDisplayRank($1.status)
            if leftRank != rightRank { return leftRank < rightRank }
            return $0.number > $1.number
        }
        return open + done
    }

    static func isDone(_ pr: PRLink) -> Bool {
        pr.status == .merged || pr.status == .closed
    }
}
