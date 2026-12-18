import Testing
import KanbanCodeCore
@testable import KanbanCode

@Suite("PRToolbarLayout")
struct PRToolbarLayoutTests {
    private func pr(_ number: Int, _ status: PRStatus?) -> PRLink {
        PRLink(number: number, status: status)
    }

    @Test("Few pull requests all show as pills, open ones first")
    func fewPRs() {
        let layout = PRToolbarLayout(prLinks: [pr(1, .merged), pr(2, .reviewNeeded), pr(3, .failing)])
        #expect(layout.pills.map(\.number) == [3, 2, 1])
        #expect(layout.overflow.isEmpty)
    }

    @Test("Many pull requests are capped, the rest go to the menu")
    func manyPRsCapped() {
        let merged = (100..<190).map { pr($0, .merged) }
        let layout = PRToolbarLayout(prLinks: merged + [pr(5, .failing), pr(6, .approved)])
        #expect(layout.pills.map(\.number) == [5, 6, 189])
        #expect(layout.overflow.count == 89)
        #expect(layout.overflow.first?.number == 188)
        #expect(Set((layout.pills + layout.overflow).map(\.number)).count == 92)
    }

    @Test("Merged and closed pull requests show newest first")
    func doneNewestFirst() {
        let layout = PRToolbarLayout(prLinks: [pr(10, .closed), pr(11, .merged), pr(12, .merged)])
        #expect(layout.pills.map(\.number) == [12, 11, 10])
    }

    @Test("One extra pull request shows as a pill instead of a +1 menu")
    func noPlusOne() {
        let layout = PRToolbarLayout(prLinks: (1...4).map { pr($0, .reviewNeeded) })
        #expect(layout.pills.count == 4)
        #expect(layout.overflow.isEmpty)

        let five = PRToolbarLayout(prLinks: (1...5).map { pr($0, .reviewNeeded) })
        #expect(five.pills.count == 3)
        #expect(five.overflow.count == 2)
    }

    @Test("The split is the same whatever order the links come in")
    func stableSplit() {
        let links = (1...30).map { pr($0, $0 % 3 == 0 ? .failing : .merged) }
        #expect(PRToolbarLayout(prLinks: links) == PRToolbarLayout(prLinks: links.reversed()))
    }
}
