import Foundation
import Testing
@testable import KanbanCodeCore

@Suite("Remote terminal pty")
struct RemotePTYTests {
    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func add(_ d: Data) { lock.withLock { data.append(d) } }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    }

    private func waitFor(_ text: String, in output: Output) async -> Bool {
        for _ in 0..<100 {
            if output.text.contains(text) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    @Test("A resize reaches the program, spawned from a concurrency thread as the server does")
    func resizeReachesTheProgram() async throws {
        let output = Output()
        let process = try await Task.detached {
            try RemotePTYProcess.spawn(
                argv: ["/bin/sh", "-c", "trap 'stty size' WINCH; echo ready; while :; do sleep 0.1; done"],
                cols: 50, rows: 33)
        }.value
        defer { process.terminate() }
        process.startReading(onData: { output.add($0) }, onExit: {})
        #expect(await waitFor("ready", in: output))
        process.resize(cols: 51, rows: 19)
        #expect(await waitFor("19 51", in: output), "the program saw \(output.text.debugDescription)")
    }
}
