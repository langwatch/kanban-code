import Foundation

/// Reads the timestamps rush, the vault and the transcripts write
/// (`2026-11-07T07:00:00.188934676Z`). An `ISO8601DateFormatter` costs a
/// calendar and a locale each time one is made, which is most of the work of
/// decoding a list of hundreds of hosts; this reads the digits. A spelling
/// it does not know goes to the formatter.
public enum ISO8601Timestamp {
    public static func parse(_ text: String) -> Date? {
        if let date = parseDigits(text) { return date }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    /// `YYYY-MM-DDTHH:MM:SS[.fraction](Z|+HH:MM|-HH:MM)`, to the
    /// millisecond, or nil for anything else.
    static func parseDigits(_ text: String) -> Date? {
        var text = text
        return text.withUTF8 { bytes -> Date? in
            var at = 0
            func number(_ count: Int) -> Int? {
                guard at + count <= bytes.count else { return nil }
                var value = 0
                for byte in bytes[at..<(at + count)] {
                    guard byte >= 0x30, byte <= 0x39 else { return nil }
                    value = value * 10 + Int(byte - 0x30)
                }
                at += count
                return value
            }
            func skip(_ character: Unicode.Scalar) -> Bool {
                guard at < bytes.count, bytes[at] == UInt8(ascii: character) else { return false }
                at += 1
                return true
            }
            guard let year = number(4), skip("-"), let month = number(2), skip("-"), let day = number(2), skip("T"),
                  let hour = number(2), skip(":"), let minute = number(2), skip(":"), let second = number(2),
                  (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 60, year >= 1600
            else { return nil }
            var milliseconds = 0
            if skip(".") {
                let start = at
                var scale = 100
                while at < bytes.count, bytes[at] >= 0x30, bytes[at] <= 0x39 {
                    milliseconds += Int(bytes[at] - 0x30) * scale
                    scale /= 10
                    at += 1
                }
                guard at > start else { return nil }
            }
            var offset = 0
            if !skip("Z") {
                let sign: Int
                if skip("+") { sign = 1 } else if skip("-") { sign = -1 } else { return nil }
                guard let hours = number(2), skip(":"), let minutes = number(2) else { return nil }
                offset = sign * (hours * 3600 + minutes * 60)
            }
            guard at == bytes.count else { return nil }
            let seconds = days(year: year, month: month, day: day) * 86400 + hour * 3600 + minute * 60 + second - offset
            return Date(timeIntervalSince1970: Double(seconds) + Double(milliseconds) / 1000)
        }
    }

    /// Days from 1970-01-01 to a day of the Gregorian calendar. The year is
    /// counted from March, so a leap day is its last.
    private static func days(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = y / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146097 + dayOfEra - 719468
    }
}

extension JSONDecoder.DateDecodingStrategy {
    /// ISO 8601 with or without fractional seconds. The CLI writes
    /// milliseconds, which Foundation's own `.iso8601` rejects before macOS 26.
    static var iso8601Tolerant: Self {
        .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = ISO8601Timestamp.parse(text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "bad date \(text)")
            }
            return date
        }
    }
}
