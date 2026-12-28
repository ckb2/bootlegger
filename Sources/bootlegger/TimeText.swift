import Foundation

/// Reading and writing track times as people type them: `3:45`, `03:45`,
/// `1:02:03`.
enum TimeText {
    /// Parses `m:ss` or `h:mm:ss`. Seconds (and minutes, when hours are given)
    /// must be two digits below 60, so `3:5` or `3:75` are rejected rather than
    /// guessed at.
    static func parse(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(
            separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        guard parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) })
        else { return nil }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == parts.count else { return nil }

        let seconds = numbers[numbers.count - 1]
        guard parts[parts.count - 1].count == 2, seconds < 60 else { return nil }
        if numbers.count == 2 {
            guard parts[0].count <= 3 else { return nil }
            return Double(numbers[0] * 60 + seconds)
        }
        let minutes = numbers[1]
        guard parts[1].count == 2, minutes < 60, parts[0].count <= 2 else { return nil }
        return Double(numbers[0] * 3600 + minutes * 60 + seconds)
    }

    /// `3:45`, or `1:02:03` past an hour.
    static func format(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// `+0:03` / `-1:10`, for showing how far a recording is from a listed length.
    static func formatDifference(_ seconds: Double) -> String {
        (seconds < 0 ? "-" : "+") + format(abs(seconds))
    }
}
