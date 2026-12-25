import Foundation

/// Picks the cached terminals to close: the ones no window has shown for a
/// while. Each keeps a process on the machine of its card, and a `rush open`
/// draws and asks GitHub about its repositories the whole time. The session
/// keeps its own state, so opening the card again starts the terminal anew.
struct UnshownTerminals {
    static let limit: Duration = .seconds(600)

    private var since: [String: ContinuousClock.Instant] = [:]

    /// The terminals to close now, given every cached one and whether a
    /// window has it.
    mutating func due(_ terminals: [String: Bool], now: ContinuousClock.Instant = .now) -> [String] {
        since = since.filter { terminals[$0.key] == false }
        var due: [String] = []
        for (name, isShown) in terminals where !isShown {
            guard let start = since[name] else {
                since[name] = now
                continue
            }
            if start.duration(to: now) >= Self.limit {
                due.append(name)
                since[name] = nil
            }
        }
        return due.sorted()
    }
}
