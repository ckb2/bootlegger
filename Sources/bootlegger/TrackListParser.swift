import Foundation

/// Turns a track list pasted from anywhere — a record shop page, a video
/// description, a liner-notes scan — into titles and times.
///
/// Handles a number, title and time on one line in most common punctuations
/// (`1. Title 3:45`, `01 - Title (3:45)`, `Title<tab>3:45`, `A1 Title`,
/// `0:00 Title`), and number, title and time split over separate lines. Every
/// line that does not become part of a track or a recognised `field: value`
/// header is reported back, never dropped.
enum TrackListParser {
    struct Track: Equatable {
        var title: String
        /// The time written next to it: a length or a start time, see `TimeKind`.
        var time: Double?
        /// Source lines (1-based) that made up this track.
        var lines: [Int]
    }

    enum TimeKind: String, Equatable {
        /// Each time is that track's length.
        case lengths
        /// Each time is where that track starts, counted from the start of the album.
        case startTimes

        var toggled: TimeKind { self == .lengths ? .startTimes : .lengths }
        var label: String { self == .lengths ? "track lengths" : "start times" }
    }

    struct Unreadable: Equatable {
        var line: Int
        var text: String
        var reason: String
    }

    struct Result: Equatable {
        var tracks: [Track] = []
        var unreadable: [Unreadable] = []
        /// `artist:`, `album:`, `year:`, `genre:`, `cover:` and `total:` lines.
        var fields: [String: String] = [:]
        var timeKind: TimeKind = .lengths
        /// From a `total:` line, if present.
        var total: Double?
    }

    static let headerKeys: Set<String> = ["artist", "album", "year", "genre", "cover", "total"]

    // MARK: - Line classification

    private enum Item {
        case blank
        case header(String, String)
        case number
        case time(Double)
        case text(title: String, time: Double?, timeFirst: Bool)
        case unreadable(String)
    }

    private struct Line {
        var number: Int
        var raw: String
        var item: Item
        /// For text lines: a leading track number that might be part of the title.
        var bareNumber: (prefix: String, rest: String)?
    }

    private static let timePattern = #"(?:\d{1,2}:)?\d{1,3}:\d{2}"#
    private static let pureTime = regex(#"^[\[(]?\s*("# + timePattern + #")\s*[\])]?$"#)
    private static let leadingTime = regex(#"^[\[(]?("# + timePattern + #")[\])]?\s*(?:[-–—|:.]\s*)?(.*\S.*)$"#)
    private static let trailingTime = regex(#"^(.*?\S)\s*(?:[-–—|]\s*)?[\[(]?("# + timePattern + #")[\])]?$"#)
    /// Track numbers with punctuation, a leading zero or a side letter: always numbers.
    private static let markedNumber = regex(
        #"^(?:(?:[A-Za-z]?\d{1,3})\s*[.):]|\d{1,3}\s+[-–—]|0\d{1,2}\b|[A-Za-z]\d{1,2}\b|\d{1,3}/\d{1,3}\b)\s*[-–—.]?\s*(.*\S.*)$"#)
    /// A bare number then a space: might be "7 Seconds" the title.
    private static let bareNumber = regex(#"^(\d{1,3})\s+(.*\S.*)$"#)
    private static let pureNumber = regex(#"^(?:[A-Za-z]?\d{1,3}|\d{1,3}/\d{1,3})[.):]?$"#)
    private static let header = regex(#"^([A-Za-z]+)\s*[:=]\s*(.*)$"#)

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    private static func groups(_ regex: NSRegularExpression, _ text: String) -> [String]? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }

    private static func classify(_ raw: String, number: Int) -> Line {
        var text = raw.replacingOccurrences(of: "\t", with: "  ").trimmingCharacters(in: .whitespaces)
        // Bullets and list markers people paste along with the titles.
        while let first = text.first, "•·*–—-".contains(first), text.count > 1,
            text.dropFirst().first == " " || text.dropFirst().first == "\t"
        {
            text = text.dropFirst().trimmingCharacters(in: .whitespaces)
        }
        if text.isEmpty { return Line(number: number, raw: raw, item: .blank) }

        if let parts = groups(header, text), headerKeys.contains(parts[0].lowercased()) {
            return Line(number: number, raw: raw, item: .header(parts[0].lowercased(), parts[1].trimmingCharacters(in: .whitespaces)))
        }
        if let parts = groups(pureTime, text), let time = TimeText.parse(parts[0]) {
            return Line(number: number, raw: raw, item: .time(time))
        }
        if groups(pureNumber, text) != nil {
            return Line(number: number, raw: raw, item: .number)
        }

        var rest = text
        var time: Double?
        var timeFirst = false
        if let parts = groups(leadingTime, rest), let value = TimeText.parse(parts[0]) {
            time = value
            timeFirst = true
            rest = parts[1]
        } else if let parts = groups(trailingTime, rest), let value = TimeText.parse(parts[1]) {
            time = value
            rest = parts[0]
        }

        var bare: (String, String)?
        if let parts = groups(markedNumber, rest) {
            rest = parts[0]
        } else if let parts = groups(bareNumber, rest) {
            bare = (parts[0], parts[1])
        }
        // A time after the number: "1. 0:00 First" or "01 (3:45) Title".
        if time == nil, let parts = groups(leadingTime, rest), let value = TimeText.parse(parts[0]) {
            time = value
            timeFirst = true
            rest = parts[1]
        }

        rest = rest.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-–—|")))
        guard rest.contains(where: { $0.isLetter || $0.isNumber }) else {
            return Line(number: number, raw: raw, item: .unreadable("no title found"))
        }
        return Line(
            number: number, raw: raw, item: .text(title: rest, time: time, timeFirst: timeFirst),
            bareNumber: bare)
    }

    // MARK: - Parsing

    static func parse(_ input: String) -> Result {
        var lines = input.components(separatedBy: .newlines).enumerated().map {
            classify($0.element, number: $0.offset + 1)
        }
        stripBareNumbersIfSequential(&lines)

        var result = Result()

        // Times come before titles when the first time seen does: on its own line
        // ahead of any title, or at the head of most title lines.
        var timesFirst = false
        var textWithTime = 0
        var textWithLeadingTime = 0
        for line in lines {
            switch line.item {
            case .time where textWithTime == 0:
                let seenText = lines.prefix { $0.number < line.number }.contains {
                    if case .text = $0.item { return true } else { return false }
                }
                if !seenText { timesFirst = true }
            case let .text(_, time, first) where time != nil:
                textWithTime += 1
                if first { textWithLeadingTime += 1 }
            default: break
            }
        }
        if textWithTime > 0 { timesFirst = textWithLeadingTime * 2 > textWithTime }

        var current: Track?

        func finish() {
            guard let track = current else { return }
            if track.title.isEmpty {
                for number in track.lines {
                    let raw = lines[number - 1].raw.trimmingCharacters(in: .whitespaces)
                    result.unreadable.append(Unreadable(line: number, text: raw, reason: "a number or time with no title"))
                }
            } else {
                result.tracks.append(track)
            }
            current = nil
        }

        for line in lines {
            switch line.item {
            case .blank:
                continue
            case let .header(key, value):
                finish()
                if key == "total" {
                    if let total = TimeText.parse(value) {
                        result.total = total
                    } else {
                        result.unreadable.append(Unreadable(line: line.number, text: line.raw, reason: "total is not a time"))
                    }
                } else {
                    result.fields[key] = value
                }
            case .number:
                finish()
                current = Track(title: "", time: nil, lines: [line.number])
            case let .time(value):
                if timesFirst {
                    if let track = current, track.title.isEmpty, track.time == nil {
                        current?.time = value
                        current?.lines.append(line.number)
                    } else {
                        finish()
                        current = Track(title: "", time: value, lines: [line.number])
                    }
                } else if let track = current, !track.title.isEmpty, track.time == nil {
                    current?.time = value
                    current?.lines.append(line.number)
                } else {
                    finish()
                    result.unreadable.append(Unreadable(
                        line: line.number, text: line.raw.trimmingCharacters(in: .whitespaces),
                        reason: "a time with no title before it"))
                }
            case let .text(title, time, _):
                if let track = current, track.title.isEmpty, track.time == nil || time == nil {
                    current?.title = title
                    if time != nil { current?.time = time }
                    current?.lines.append(line.number)
                } else {
                    finish()
                    current = Track(title: title, time: time, lines: [line.number])
                }
            case let .unreadable(reason):
                finish()
                result.unreadable.append(Unreadable(
                    line: line.number, text: line.raw.trimmingCharacters(in: .whitespaces), reason: reason))
            }
        }
        finish()

        result.unreadable.sort { $0.line < $1.line }
        result.timeKind = detectTimeKind(result.tracks.map(\.time))
        return result
    }

    /// Lines like "7 Seconds" are ambiguous. The leading number is taken as a
    /// track number only if such numbers run in sequence down the list.
    private static func stripBareNumbersIfSequential(_ lines: inout [Line]) {
        let candidates = lines.indices.filter { lines[$0].bareNumber != nil }
        guard candidates.count >= 2 else { return }
        let numbers = candidates.compactMap { Int(lines[$0].bareNumber!.prefix) }
        let ascending = zip(numbers, numbers.dropFirst()).filter { $1 == $0 + 1 }.count
        guard ascending * 3 >= (numbers.count - 1) * 2 else { return }
        for index in candidates {
            guard case let .text(_, time, first) = lines[index].item else { continue }
            let rest = lines[index].bareNumber!.rest
            if time == nil, let parts = groups(leadingTime, rest), let value = TimeText.parse(parts[0]) {
                lines[index].item = .text(title: parts[1], time: value, timeFirst: true)
            } else {
                lines[index].item = .text(title: rest, time: time, timeFirst: first)
            }
        }
    }

    /// Start times begin near zero and only ever go up. Anything else is lengths.
    static func detectTimeKind(_ times: [Double?]) -> TimeKind {
        let known = times.compactMap { $0 }
        guard known.count >= 2, let first = known.first, first < 10 else { return .lengths }
        let increasing = zip(known, known.dropFirst()).allSatisfy { $1 > $0 }
        return increasing ? .startTimes : .lengths
    }

    /// Track lengths, given what the times mean. With start times the last
    /// track's length is known only from `total`.
    static func lengths(of tracks: [Track], kind: TimeKind, total: Double?) -> [Double?] {
        switch kind {
        case .lengths:
            return tracks.map(\.time)
        case .startTimes:
            return tracks.indices.map { index in
                guard let start = tracks[index].time else { return nil }
                let next = index + 1 < tracks.count ? tracks[index + 1].time : total
                guard let next, next > start else { return nil }
                return next - start
            }
        }
    }
}
