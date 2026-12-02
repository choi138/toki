import Foundation

public enum DateParser {
    private static let formatters: [ISO8601DateFormatter] = {
        let withFractionalSeconds = ISO8601DateFormatter()
        withFractionalSeconds.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return [withFractionalSeconds, plain]
    }()

    public static func parse(_ string: String) -> Date? {
        if let date = string.utf8.withContiguousStorageIfAvailable(parseRFC3339) ?? nil {
            return date
        }
        return formatters.lazy.compactMap { $0.date(from: string) }.first
    }

    private static func parseRFC3339(_ bytes: UnsafeBufferPointer<UInt8>) -> Date? {
        guard bytes.count >= 20,
              bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"),
              bytes[10] == UInt8(ascii: "T"), bytes[13] == UInt8(ascii: ":"), bytes[16] == UInt8(ascii: ":"),
              let year = decimal(bytes, at: 0, count: 4), year >= 1583,
              let month = decimal(bytes, at: 5, count: 2), (1...12).contains(month),
              let day = decimal(bytes, at: 8, count: 2), (1...daysInMonth(month, year: year)).contains(day),
              let hour = decimal(bytes, at: 11, count: 2), hour < 24,
              let minute = decimal(bytes, at: 14, count: 2), minute < 60,
              let second = decimal(bytes, at: 17, count: 2), second < 60,
              let zone = timeZone(in: bytes),
              let milliseconds = milliseconds(in: bytes, endingAt: zone.start) else {
            return nil
        }

        // Use Unix milliseconds before converting to Date, matching Foundation's rounding order.
        let seconds = daysSinceUnixEpoch(year: year, month: month, day: day) * 86400
            + hour * 3600 + minute * 60 + second - zone.offset
        return Date(timeIntervalSince1970: Double(seconds * 1000 + milliseconds) / 1000)
    }

    private static func timeZone(in bytes: UnsafeBufferPointer<UInt8>) -> (start: Int, offset: Int)? {
        let end = bytes.endIndex
        let last = bytes[end - 1]
        if last == UInt8(ascii: "Z") || last == UInt8(ascii: "z") {
            return (end - 1, 0)
        }

        let start = end - 6
        guard start >= 19,
              bytes[start] == UInt8(ascii: "+") || bytes[start] == UInt8(ascii: "-"),
              bytes[start + 3] == UInt8(ascii: ":"),
              let hour = decimal(bytes, at: start + 1, count: 2), hour < 24,
              let minute = decimal(bytes, at: start + 4, count: 2), minute < 60 else {
            return nil
        }
        let magnitude = hour * 3600 + minute * 60
        return (start, bytes[start] == UInt8(ascii: "+") ? magnitude : -magnitude)
    }

    private static func milliseconds(in bytes: UnsafeBufferPointer<UInt8>, endingAt end: Int) -> Int? {
        let separator = 19
        if end == separator { return 0 }
        // Foundation truncates to milliseconds, but its integer scan can overflow beyond nine digits.
        let digitCount = end - separator - 1
        guard bytes[separator] == UInt8(ascii: "."), (1...9).contains(digitCount) else { return nil }
        var value = 0
        for offset in 0..<digitCount {
            let digit = bytes[separator + 1 + offset] &- UInt8(ascii: "0")
            guard digit < 10 else { return nil }
            if offset < 3 { value = value * 10 + Int(digit) }
        }
        for _ in min(digitCount, 3)..<3 {
            value *= 10
        }
        return value
    }

    private static func decimal(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int, count: Int) -> Int? {
        var value = 0
        for index in start..<(start + count) {
            let digit = bytes[index] &- UInt8(ascii: "0")
            guard digit < 10 else { return nil }
            value = value * 10 + Int(digit)
        }
        return value
    }

    private static func daysInMonth(_ month: Int, year: Int) -> Int {
        switch month {
        case 2:
            let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
            return leap ? 29 : 28
        case 4, 6, 9, 11:
            return 30
        default:
            return 31
        }
    }

    /// March-based Gregorian calendar; earlier years use Foundation's historical calendar cutover.
    private static func daysSinceUnixEpoch(year: Int, month: Int, day: Int) -> Int {
        let marchYear = month <= 2 ? year - 1 : year
        let era = marchYear / 400
        let yearOfEra = marchYear % 400
        let marchMonth = month + (month > 2 ? -3 : 9)
        let dayOfYear = (153 * marchMonth + 2) / 5 + day - 1
        return era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
    }
}
