import Testing
import Foundation
@testable import KanbanCode

@Suite("Unshown terminals")
struct UnshownTerminalsTests {
    @Test("a terminal no window shows is closed after ten minutes, one that was looked at in between is not")
    func closesAfterLimit() {
        var unshown = UnshownTerminals()
        let start = ContinuousClock.now
        #expect(unshown.due(["a": false, "b": false, "c": true], now: start).isEmpty)
        #expect(unshown.due(["a": false, "b": true, "c": true], now: start + .seconds(300)).isEmpty)
        #expect(unshown.due(["a": false, "b": false, "c": true], now: start + .seconds(600)) == ["a"])
        #expect(unshown.due(["b": false, "c": true], now: start + .seconds(1200)) == ["b"])
    }
}
