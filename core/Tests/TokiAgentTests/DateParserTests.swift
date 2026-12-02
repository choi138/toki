import Foundation
import TokiUsageCore
import XCTest

final class DateParserTests: XCTestCase {
    func testMatchesFoundationAcrossCalendarAndFractionBoundaries() throws {
        let reference = makeReferenceParser()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let zones = ["Z", "z", "+09:00", "-03:30", "+00:00", "-00:00", "+23:59", "-23:59"]
        for year in 1970...2100 {
            for month in 1...12 {
                let first = try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: 1)))
                let days = try XCTUnwrap(calendar.range(of: .day, in: .month, for: first))
                for precision in 0...9 {
                    let sample = (year * 12 + month) * 10 + precision
                    let day = precision.isMultiple(of: 2) ? days.upperBound - 1 : 1
                    let hour = sample * 17 % 24
                    let minute = sample * 43 % 60
                    let second = (sample * 31 + sample / 10) % 60
                    let base = String(format: "%04d-%02d-%02dT%02d:%02d:%02d", year, month, day, hour, minute, second)
                    let digits = String(format: "%09d", sample * 524_287 % 1_000_000_000)
                    let fraction = precision == 0 ? "" : "." + digits.prefix(precision)
                    let input = base + fraction + zones[sample % zones.count]
                    assertMatchesReference(input, reference: reference)
                }
            }
        }
    }

    func testMatchesFoundationOnRoundingAndFallbackInputs() {
        let reference = makeReferenceParser()
        let inputs = [
            "0000-01-01T00:00:00Z",
            "1500-02-29T00:00:00Z",
            "1582-10-04T00:00:00Z",
            "1582-10-10T00:00:00Z",
            "1582-10-15T00:00:00+09:00",
            "1583-01-01T00:00:00.123+23:59",
            "1969-12-31T23:59:59.9999Z",
            "1970-01-01T00:00:00.1239Z",
            "2000-02-29T00:00:00.123456789Z",
            "2000-12-31T23:59:59.9999Z",
            "2001-01-01T00:00:00.1239Z",
            "9999-12-31T23:59:59.123-23:59",
            "2026-02-03T04:05:06.9999999999Z",
            "2026-02-03T04:05:06.012345678901234567890123456789Z",
            "2026-02-03t04:05:06Z",
            "2026-02-03t04:05:06.123z",
            "2026-02-03T04:05:06+0930",
            "2026-02-03T04:05:06+24:00",
            "2026-02-03T04:05:06-23:60",
            "2026-02-03T04:05:06",
            "2026-02-03T04:05:06Ztrailing",
            "2026-02-03T04:05:06.Z",
            "2026-02-03T04:05:06.123xZ",
            "2026-02-03T04:05:06.éZ",
            "2026-02-03 04:05:06Z",
            "2026-02-03T24:00:00Z",
            "2026-02-03T04:60:00Z",
            "2016-12-31T23:59:60Z",
            "2001-02-29T04:05:06Z",
            "2100-02-29T04:05:06Z",
            "2026-02-30T04:05:06Z",
            "2026-04-31T04:05:06Z",
            "2026-02-00T04:05:06Z",
            "2026-00-03T04:05:06Z",
            "2026-13-03T04:05:06Z",
            "not a date",
            "",
        ]
        for input in inputs {
            assertMatchesReference(input, reference: reference)
        }
    }

    private func assertMatchesReference(
        _ input: String,
        reference: (String) -> Date?,
        file: StaticString = #filePath,
        line: UInt = #line) {
        XCTAssertEqual(
            DateParser.parse(input)?.timeIntervalSinceReferenceDate.bitPattern,
            reference(input)?.timeIntervalSinceReferenceDate.bitPattern,
            input,
            file: file,
            line: line)
    }

    private func makeReferenceParser() -> (String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return { fractional.date(from: $0) ?? plain.date(from: $0) }
    }
}
