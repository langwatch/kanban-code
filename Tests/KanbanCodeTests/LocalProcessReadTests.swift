#if os(macOS)
import Foundation
import Testing
import SwiftTerm

/// A child that writes in many small bursts must not pile up pty reads.
/// Before the fix every partial chunk queued another 128 KB read behind the
/// open one, so a terminal showing a ticking status line leaked about one
/// read (plus a dispatch queue) a second.
final class LocalProcessReadTests {
    private final class Sink: LocalProcessDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = 0
        var received: Int { lock.lock(); defer { lock.unlock() }; return bytes }
        func processTerminated(_ source: LocalProcess, exitCode: Int32?) {}
        func dataReceived(slice: ArraySlice<UInt8>) {
            lock.lock(); bytes += slice.count; lock.unlock()
        }
        func getWindowSize() -> winsize { winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0) }
    }

    @Test func burstsOfOutputKeepOneReadInFlight() async throws {
        let sink = Sink()
        let process = LocalProcess(delegate: sink, dispatchQueue: DispatchQueue(label: "LocalProcessReadTests"))
        // 30 one-byte bursts, far apart enough to arrive as separate chunks,
        // then stay alive so the read chain is still open when we look.
        process.startProcess(
            executable: "/bin/sh",
            args: ["-c", "i=0; while [ $i -lt 30 ]; do printf x; sleep 0.02; i=$((i+1)); done; sleep 5"])
        defer { process.terminate() }

        let deadline = Date().addingTimeInterval(10)
        while sink.received < 30, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(sink.received == 30)
        #expect(process.readsInFlight == 1)
    }
}
#endif
