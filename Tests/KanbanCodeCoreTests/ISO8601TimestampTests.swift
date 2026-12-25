import Testing
import Foundation
@testable import KanbanCodeCore

@Suite("ISO 8601 timestamps")
struct ISO8601TimestampTests {
    @Test("the digits read as the system formatter reads them", arguments: [
        "2026-11-07T07:00:00Z", "2026-12-25T18:04:34.188Z", "2024-02-29T23:59:59Z", "2000-03-01T00:00:00+02:00",
        "1970-01-01T00:00:00Z", "1969-12-31T23:59:59Z", "2027-01-01T00:00:00-03:30", "2100-02-28T12:00:00.500Z",
    ])
    func matchesFormatter(text: String) throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = text.contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        let expected = try #require(formatter.date(from: text))
        let read = try #require(ISO8601Timestamp.parseDigits(text))
        #expect(abs(read.timeIntervalSince(expected)) < 0.0005)
    }

    @Test("nanoseconds are kept to the millisecond")
    func nanoseconds() throws {
        let read = try #require(ISO8601Timestamp.parse("1970-01-01T00:00:01.188934676Z"))
        #expect(abs(read.timeIntervalSince1970 - 1.188) < 0.000001)
    }

    @Test("anything else is not read", arguments: ["", "yesterday", "2026-13-01T00:00:00Z", "2026-11-07T07:00:00", "2026-11-07T07:00:00.Z", "2026-11-07T07:00:00Zx"])
    func rejects(text: String) { #expect(ISO8601Timestamp.parseDigits(text) == nil) }
}
