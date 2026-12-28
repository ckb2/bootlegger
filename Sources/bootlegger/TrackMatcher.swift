import Foundation

/// Pairs the clips of a recording session with the tracks of an album file.
///
/// Everything here is pure arithmetic on frame counts, so it can be tested
/// without audio. Three rules shape it:
///
/// - When lengths are known, silent gaps are *candidates*. The cuts are chosen
///   as the set that best fits the listed lengths in order, which joins clips a
///   quiet passage split apart and skips stray extra clips.
/// - A cut is only ever made at a recorded silence, or where the user said with
///   `--split`. Two songs that ran together produce a suggestion, never a cut.
/// - When the fit is poor or more than one fit works, nothing is tagged: the
///   result is a report with recorded vs. expected lengths and edits to try.
///
/// A listed length is compared with a range, not one number: from the track's
/// sound alone up to its sound plus the silence recorded after it. Track files
/// often end with seconds of silence that count towards the listed length but
/// not towards the trimmed sound.
///
/// A short final clip — under `unlistedTailSeconds` — is taken to be the start
/// of a song not on the list (recording was stopped during the next song) when
/// the other clips already account for every track. It is kept, not tagged.
enum TrackMatcher {
    static let unlistedTailSeconds = 30.0

    /// One stored clip, as described by the session file.
    struct Clip: Equatable, Sendable {
        /// 1-based, as shown to the user and used in `--join` etc.
        var number: Int
        /// Where the clip began on the recording's timeline.
        var startFrame: Int64
        /// Audible part: `0..<soundFrames` of the clip.
        var soundFrames: Int64
        /// Whole stored clip, trailing silence included.
        var storedFrames: Int64
        /// Quiet stretches inside the sound, as offsets into the clip.
        var quietRuns: [Range<Int64>] = []
    }

    /// Part of one clip.
    struct Slice: Equatable, Sendable {
        var clip: Int
        var range: Range<Int64>
    }

    struct TrackPlan: Equatable, Sendable {
        var track: Int
        var slices: [Slice]
        /// Audible length, silence between joined clips excluded.
        var recordedFrames: Int64
    }

    struct Plan: Equatable, Sendable {
        var tracks: [TrackPlan]
        /// Audio that matched no track. Kept in the session, not tagged.
        var extras: [Slice] = []
        /// A short last clip taken as the start of a song not on the list.
        var unlistedTail: Slice?
        /// Cuts made at a quiet passage inside a clip.
        var quietCuts = 0
        /// Clips joined to make one track.
        var joins = 0
    }

    /// A manual correction, given to `apply` on the command line.
    enum Edit: Equatable, Sendable, CustomStringConvertible {
        case join([Int])
        case skip(Int)
        /// Cut a clip this many seconds after its start.
        case split(Int, Double)

        var description: String {
            switch self {
            case let .join(clips): return "--join " + clips.map(String.init).joined(separator: "+")
            case let .skip(clip): return "--skip \(clip)"
            case let .split(clip, at): return "--split \(clip)@\(TimeText.format(at))"
            }
        }

        static func parseJoin(_ text: String) throws -> Edit {
            let numbers = text.split(separator: "+").map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard numbers.count >= 2, numbers.allSatisfy({ ($0 ?? 0) > 0 }) else {
                throw BootleggerError.invalidArgument("--join needs clip numbers like 3+4, got “\(text)”")
            }
            return .join(numbers.map { $0! })
        }

        static func parseSkip(_ text: String) throws -> Edit {
            guard let number = Int(text), number > 0 else {
                throw BootleggerError.invalidArgument("--skip needs a clip number, got “\(text)”")
            }
            return .skip(number)
        }

        static func parseSplit(_ text: String) throws -> Edit {
            let parts = text.split(separator: "@", maxSplits: 1).map(String.init)
            guard parts.count == 2, let number = Int(parts[0]), number > 0,
                let time = TimeText.parse(parts[1]), time > 0
            else {
                throw BootleggerError.invalidArgument("--split needs clip@m:ss, like 5@3:42, got “\(text)”")
            }
            return .split(number, time)
        }
    }

    struct Row: Equatable, Sendable {
        var clip: String?
        var recorded: Double?
        var track: Int?
        var title: String?
        var expected: Double?
        var fits: Bool?
    }

    struct Report: Equatable, Sendable {
        var reason: String
        var rows: [Row]
        var suggestions: [Edit] = []
        /// Whether applying `suggestions` was checked to make every length fit.
        var suggestionsFit = false
        var notes: [String] = []
    }

    enum Outcome: Equatable, Sendable {
        /// Safe to tag without asking: every track has a length and exactly one fit works.
        case matched(Plan)
        /// A plausible pairing, but some tracks have no length to check it against.
        case needsConfirmation(Plan)
        case mismatch(Report)
    }

    struct Settings: Equatable, Sendable {
        var sampleRate: Double
        /// Seconds a recording may differ from its listed length.
        var tolerance: Double = 3
        /// Also allow this fraction of the length, for slightly different versions.
        var relativeTolerance: Double = 0.02

        func allowed(_ length: Double) -> Double { max(tolerance, length * relativeTolerance) }
        func seconds(_ frames: Int64) -> Double { Double(frames) / sampleRate }
        func frames(_ seconds: Double) -> Int64 { Int64((seconds * sampleRate).rounded()) }
    }

    // MARK: - Entry point

    static func match(
        clips: [Clip], album: AlbumFile, edits: [Edit] = [], settings: Settings,
        refineSplit: ((_ clip: Int, _ approximately: Double) -> Double)? = nil
    ) throws -> Outcome {
        let lengths = album.tracks.map(\.length)
        guard !clips.isEmpty else {
            return .mismatch(Report(
                reason: "no clips were recorded",
                rows: rows(recorded: [], album: album, settings: settings)))
        }

        if !edits.isEmpty {
            let effective = try applyEdits(edits, to: clips, settings: settings)
            return strictMatch(effective, album: album, settings: settings, edits: edits)
        }

        // Stopped a few seconds into a song that is not listed? Try without it first.
        let tail = clips.count > 1 && settings.seconds(clips[clips.count - 1].soundFrames) < unlistedTailSeconds
            ? clips[clips.count - 1] : nil
        if let tail {
            var fitter = SplitFitter(clips: Array(clips.dropLast()), lengths: lengths, settings: settings)
            if var plan = fitter.uniqueFit() {
                plan.unlistedTail = Slice(clip: tail.number, range: 0..<tail.soundFrames)
                return album.hasAllLengths ? .matched(plan) : .needsConfirmation(plan)
            }
        }

        var fitter = SplitFitter(clips: clips, lengths: lengths, settings: settings)
        if let plan = fitter.uniqueFit() {
            return album.hasAllLengths ? .matched(plan) : .needsConfirmation(plan)
        }

        // No confident fit. Explain, at whole-clip level so every suggestion is
        // something `apply` can express.
        var report = Report(
            reason: fitter.lastFailure ?? "the recording does not fit the album",
            rows: rows(
                recorded: clips.map { ("\($0.number)", settings.seconds($0.soundFrames)) },
                album: album, settings: settings,
                ranges: clips.map { (settings.seconds($0.soundFrames), settings.seconds($0.storedFrames)) }))
        let suggested = tail.map {
            suggestEdits(clips: Array(clips.dropLast()), lengths: lengths, settings: settings) + [.skip($0.number)]
        } ?? suggestEdits(clips: clips, lengths: lengths, settings: settings)
        report.suggestions = suggested
            .map { edit in
                if case let .split(clip, at) = edit, let refineSplit { return .split(clip, refineSplit(clip, at)) }
                return edit
            }
        if !report.suggestions.isEmpty,
            let effective = try? applyEdits(report.suggestions, to: clips, settings: settings),
            case .matched = strictMatch(effective, album: album, settings: settings, edits: report.suggestions)
        {
            report.suggestionsFit = true
        }
        if !album.hasAllLengths {
            report.notes.append(
                "Some tracks have no length, so bootlegger cannot tell which clips belong together. "
                    + "Adding lengths to the album file lets it work that out.")
        }
        return .mismatch(report)
    }

    // MARK: - Manual edits

    struct Effective: Equatable {
        var label: String
        var slices: [Slice]
        /// Audible frames, silence between joined clips excluded.
        var minFrames: Int64
        /// Silence between joined clips.
        var joinSilence: Int64 = 0
        /// Silence recorded after the last sound.
        var trailingSilence: Int64 = 0
        /// Slices with the silence between joined clips kept.
        var slicesWithSilence: [Slice]

        var maxFrames: Int64 { minFrames + joinSilence + trailingSilence }
    }

    static func applyEdits(_ edits: [Edit], to clips: [Clip], settings: Settings) throws -> [Effective] {
        let byNumber = Dictionary(uniqueKeysWithValues: clips.map { ($0.number, $0) })
        var used: [Int: String] = [:]
        var joins: [[Int]] = []
        var skips = Set<Int>()
        var splits: [Int: [Double]] = [:]

        func claim(_ clip: Int, _ edit: Edit) throws {
            guard byNumber[clip] != nil else {
                throw BootleggerError.invalidArgument(
                    "\(edit): there is no clip \(clip) — clips are numbered 1 to \(clips.count)")
            }
            if let other = used[clip], !(other.hasPrefix("--split") && edit.description.hasPrefix("--split")) {
                throw BootleggerError.invalidArgument("clip \(clip) is used by both \(other) and \(edit)")
            }
            used[clip] = edit.description
        }

        for edit in edits {
            switch edit {
            case let .join(numbers):
                for number in numbers { try claim(number, edit) }
                guard zip(numbers, numbers.dropFirst()).allSatisfy({ $1 == $0 + 1 }) else {
                    throw BootleggerError.invalidArgument("\(edit): only neighbouring clips can be joined, in order")
                }
                joins.append(numbers)
            case let .skip(number):
                try claim(number, edit)
                skips.insert(number)
            case let .split(number, at):
                try claim(number, edit)
                let clip = byNumber[number]!
                guard at < settings.seconds(clip.soundFrames) else {
                    throw BootleggerError.invalidArgument(
                        "\(edit): clip \(number) is only \(TimeText.format(settings.seconds(clip.soundFrames))) long")
                }
                splits[number, default: []].append(at)
            }
        }

        var result: [Effective] = []
        var index = 0
        let ordered = clips.sorted { $0.number < $1.number }
        while index < ordered.count {
            let clip = ordered[index]
            if skips.contains(clip.number) {
                index += 1
                continue
            }
            if let group = joins.first(where: { $0.first == clip.number }) {
                let members = group.map { byNumber[$0]! }
                var slices: [Slice] = []
                var withSilence: [Slice] = []
                for (position, member) in members.enumerated() {
                    slices.append(Slice(clip: member.number, range: 0..<member.soundFrames))
                    let last = position == members.count - 1
                    withSilence.append(Slice(clip: member.number, range: 0..<(last ? member.soundFrames : member.storedFrames)))
                }
                let minFrames = members.reduce(0) { $0 + $1.soundFrames }
                let joinSilence = members.dropLast().reduce(0) { $0 + $1.storedFrames - $1.soundFrames }
                let lastMember = members[members.count - 1]
                result.append(Effective(
                    label: group.map(String.init).joined(separator: "+"), slices: slices,
                    minFrames: minFrames, joinSilence: joinSilence,
                    trailingSilence: lastMember.storedFrames - lastMember.soundFrames, slicesWithSilence: withSilence))
                index += group.count
                continue
            }
            if let cuts = splits[clip.number] {
                let points = [Int64(0)] + cuts.sorted().map { settings.frames($0) } + [clip.soundFrames]
                for part in 0..<(points.count - 1) {
                    let slice = Slice(clip: clip.number, range: points[part]..<points[part + 1])
                    let label = "\(clip.number)" + String(UnicodeScalar(UInt8(97 + min(part, 25))))
                    let frames = Int64(slice.range.count)
                    let trailing = part == points.count - 2 ? clip.storedFrames - clip.soundFrames : 0
                    result.append(Effective(
                        label: label, slices: [slice], minFrames: frames, trailingSilence: trailing,
                        slicesWithSilence: [slice]))
                }
                index += 1
                continue
            }
            let slice = Slice(clip: clip.number, range: 0..<clip.soundFrames)
            result.append(Effective(
                label: "\(clip.number)", slices: [slice], minFrames: clip.soundFrames,
                trailingSilence: clip.storedFrames - clip.soundFrames, slicesWithSilence: [slice]))
            index += 1
        }
        return result
    }

    /// One effective clip per track, in order, nothing inferred.
    static func strictMatch(_ effective: [Effective], album: AlbumFile, settings: Settings, edits: [Edit]) -> Outcome {
        let lengths = album.tracks.map(\.length)
        let rowList = rows(
            recorded: effective.map { ($0.label, settings.seconds($0.minFrames)) }, album: album, settings: settings,
            ranges: effective.map { (settings.seconds($0.minFrames), settings.seconds($0.maxFrames)) })
        guard effective.count == lengths.count else {
            return .mismatch(Report(
                reason: "after your edits there are \(effective.count) clip(s) for \(lengths.count) track(s)",
                rows: rowList))
        }
        var plans: [TrackPlan] = []
        for (index, clip) in effective.enumerated() {
            var slices = clip.slices
            if let length = lengths[index] {
                guard distance(length, settings.seconds(clip.minFrames), settings.seconds(clip.maxFrames))
                    <= settings.allowed(length)
                else {
                    return .mismatch(Report(
                        reason: "after your edits, some lengths still do not match the album file", rows: rowList))
                }
                if keepJoinSilence(
                    length: length, sound: settings.seconds(clip.minFrames),
                    join: settings.seconds(clip.joinSilence), trailing: settings.seconds(clip.trailingSilence))
                {
                    slices = clip.slicesWithSilence
                }
            }
            plans.append(TrackPlan(track: index, slices: slices, recordedFrames: clip.minFrames))
        }
        let plan = Plan(tracks: plans, joins: edits.filter { if case .join = $0 { true } else { false } }.count)
        return lengths.allSatisfy({ $0 != nil }) ? .matched(plan) : .needsConfirmation(plan)
    }

    // MARK: - Suggestions

    /// The edits that would line whole clips up with the tracks, from the
    /// cheapest alignment allowing joins, skips, splits and missing tracks.
    static func suggestEdits(clips: [Clip], lengths: [Double?], settings: Settings) -> [Edit] {
        let count = clips.count
        let trackCount = lengths.count
        let infinity = Double.infinity
        let seconds = clips.map { settings.seconds($0.soundFrames) }
        let silences = clips.map { settings.seconds($0.storedFrames - $0.soundFrames) }

        enum Step { case run(Int), skip, split, missing }
        var cost = Array(repeating: Array(repeating: infinity, count: trackCount + 1), count: count + 1)
        var step = Array(repeating: Array(repeating: Step?.none, count: trackCount + 1), count: count + 1)
        cost[0][0] = 0

        for i in 0...count {
            for t in 0...trackCount where cost[i][t] < infinity {
                let base = cost[i][t]
                func relax(_ ni: Int, _ nt: Int, _ extra: Double, _ how: Step) {
                    if base + extra < cost[ni][nt] {
                        cost[ni][nt] = base + extra
                        step[ni][nt] = how
                    }
                }
                if i < count { relax(i + 1, t, 1 + seconds[i] / 60, .skip) }
                if t < trackCount { relax(i, t + 1, 8, .missing) }
                guard i < count, t < trackCount else { continue }
                for k in 1...min(3, count - i) {
                    let low = seconds[i..<(i + k)].reduce(0, +)
                    let high = low + silences[i..<(i + k)].reduce(0, +)
                    if let length = lengths[t] {
                        let miss = distance(length, low, high) / settings.allowed(length)
                        relax(i + k, t + 1, (miss <= 1 ? miss : 10 + miss) + Double(k - 1) * 0.2, .run(k))
                    } else if k == 1 {
                        relax(i + 1, t + 1, 0.2, .run(1))
                    }
                }
                if t + 1 < trackCount, let first = lengths[t], let second = lengths[t + 1] {
                    let miss = distance(first + second, seconds[i], seconds[i] + silences[i])
                        / (settings.allowed(first) + settings.allowed(second))
                    if miss <= 1 { relax(i + 1, t + 2, 2 + miss, .split) }
                }
            }
        }

        var edits: [Edit] = []
        var i = count
        var t = trackCount
        while i > 0 || t > 0 {
            guard let how = step[i][t] else { break }
            switch how {
            case let .run(k):
                if k > 1 { edits.append(.join(clips[(i - k)..<i].map(\.number))) }
                i -= k
                t -= 1
            case .skip:
                edits.append(.skip(clips[i - 1].number))
                i -= 1
            case .split:
                edits.append(.split(clips[i - 1].number, lengths[t - 2]!))
                i -= 1
                t -= 2
            case .missing:
                t -= 1
            }
        }
        return edits.reversed()
    }

    // MARK: - Report rows

    static func rows(
        recorded: [(String, Double)], album: AlbumFile, settings: Settings,
        ranges: [(Double, Double)]? = nil
    ) -> [Row] {
        (0..<max(recorded.count, album.tracks.count)).map { index in
            var row = Row()
            if index < recorded.count {
                row.clip = recorded[index].0
                row.recorded = recorded[index].1
            }
            if index < album.tracks.count {
                row.track = index + 1
                row.title = album.tracks[index].title
                row.expected = album.tracks[index].length
            }
            if let recorded = row.recorded, let expected = row.expected {
                let range = ranges?[index] ?? (recorded, recorded)
                row.fits = distance(expected, range.0, range.1) <= settings.allowed(expected)
            }
            return row
        }
    }

    /// Whether a joined track keeps the silence between its clips (a quiet
    /// passage) or has it spliced out (a pause). Kept when that matches the
    /// listed length better, or when both match and the length has room for it.
    static func keepJoinSilence(length: Double, sound: Double, join: Double, trailing: Double) -> Bool {
        guard join > 0 else { return false }
        let with = distance(length, sound + join, sound + join + trailing)
        let without = distance(length, sound, sound + trailing)
        return with < without || (with == without && length >= sound + join)
    }

    /// How far `value` lies outside `low...high`.
    static func distance(_ value: Double, _ low: Double, _ high: Double) -> Double {
        value < low ? low - value : value > high ? value - high : 0
    }

    // MARK: - Text

    static func render(_ report: Report, session: String, albumPath: String?, existingEdits: [Edit] = []) -> String {
        var lines = ["Nothing was tagged: \(report.reason).", "All recorded audio is kept.", ""]
        lines.append("  clip  recorded    track  expected  title")
        for row in report.rows {
            let clip = (row.clip ?? "–").padding(toLength: 5, withPad: " ", startingAt: 0)
            let recorded = row.recorded.map { TimeText.format($0) } ?? "–"
            let track = row.track.map(String.init) ?? "–"
            let expected = row.expected.map { TimeText.format($0) } ?? (row.track == nil ? "–" : "?")
            let mark = row.fits == false ? "  ✗" : ""
            lines.append(
                "  " + String(repeating: " ", count: max(0, 4 - clip.trimmingCharacters(in: .whitespaces).count))
                    + clip.trimmingCharacters(in: .whitespaces)
                    + recorded.leftPadded(to: 10) + track.leftPadded(to: 9) + expected.leftPadded(to: 10)
                    + "  " + (row.title ?? "") + mark)
        }
        for note in report.notes { lines += ["", note] }

        let all = existingEdits + report.suggestions
        let command = (["bootlegger apply", shellQuoted(session)]
            + (albumPath.map { ["--album", shellQuoted($0)] } ?? [])
            + all.map(\.description)).joined(separator: " ")
        lines.append("")
        if !report.suggestions.isEmpty {
            lines.append(report.suggestionsFit ? "This should fix it:" : "These edits may help (they do not make every length fit):")
            for edit in report.suggestions { lines.append("  \(edit)   — \(explain(edit))") }
            lines.append("")
            lines.append("  \(command)")
        } else {
            lines.append("To fix it, edit the album file or pick clips by hand, then run:")
            lines.append("  \(command) [--join A+B] [--skip N] [--split N@m:ss]")
        }
        lines.append("")
        lines.append("Pausing playback shows up as a gap and splits a song in two: --join puts it back.")
        lines.append("Listen to the clips in \(session)/clips to check.")
        return lines.joined(separator: "\n")
    }

    static func explain(_ edit: Edit) -> String {
        switch edit {
        case let .join(clips):
            return "clips \(clips.map(String.init).joined(separator: " and ")) add up to one track"
        case let .skip(clip):
            return "clip \(clip) matches no track"
        case let .split(clip, at):
            return "clip \(clip) holds two songs; listen around \(TimeText.format(at)) for the change"
        }
    }

    static func shellQuoted(_ text: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-~+@:,"))
        if text.unicodeScalars.allSatisfy({ safe.contains($0) }) { return text }
        return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? " " + self : String(repeating: " ", count: width - count) + self
    }
}

/// Chooses cuts among the recorded silences to fit the listed track lengths.
struct SplitFitter {
    typealias Clip = TrackMatcher.Clip

    /// A stretch of sound between two candidate cuts.
    struct Piece {
        var clipIndex: Int
        var range: Range<Int64>
        var startsClip: Bool
        var endsClip: Bool
    }

    let clips: [Clip]
    let lengths: [Double?]
    let settings: TrackMatcher.Settings
    let pieces: [Piece]
    private(set) var lastFailure: String?

    init(clips: [Clip], lengths: [Double?], settings: TrackMatcher.Settings) {
        self.clips = clips
        self.lengths = lengths
        self.settings = settings
        var pieces: [Piece] = []
        for (index, clip) in clips.enumerated() {
            var start: Int64 = 0
            var clipPieces: [Piece] = []
            for run in clip.quietRuns.sorted(by: { $0.lowerBound < $1.lowerBound })
            where run.lowerBound > start && run.upperBound < clip.soundFrames {
                clipPieces.append(Piece(clipIndex: index, range: start..<run.lowerBound, startsClip: false, endsClip: false))
                start = run.upperBound
            }
            clipPieces.append(Piece(clipIndex: index, range: start..<clip.soundFrames, startsClip: false, endsClip: false))
            clipPieces[0].startsClip = true
            clipPieces[clipPieces.count - 1].endsClip = true
            pieces += clipPieces
        }
        self.pieces = pieces
    }

    struct Run {
        /// Sound only.
        var low: Double
        /// Silence between the clips joined.
        var join: Double
        /// Silence recorded after the last sound.
        var trailing: Double
        var start: Int64
        var end: Int64

        var high: Double { low + join + trailing }
    }

    /// Lengths and timeline position of pieces `i...j` taken as one track.
    func run(_ i: Int, _ j: Int) -> Run {
        var low: Int64 = 0
        var silence: Int64 = 0
        var index = i
        while index <= j {
            let clipIndex = pieces[index].clipIndex
            var last = index
            while last + 1 <= j, pieces[last + 1].clipIndex == clipIndex { last += 1 }
            low += pieces[last].range.upperBound - pieces[index].range.lowerBound
            if last < j { silence += clips[clipIndex].storedFrames - clips[clipIndex].soundFrames }
            index = last + 1
        }
        let first = pieces[i]
        let final = pieces[j]
        let trailing = final.endsClip
            ? clips[final.clipIndex].storedFrames - clips[final.clipIndex].soundFrames
            : pieces[j + 1].range.lowerBound - final.range.upperBound
        return Run(
            low: settings.seconds(low), join: settings.seconds(silence), trailing: settings.seconds(trailing),
            start: clips[first.clipIndex].startFrame + first.range.lowerBound,
            end: clips[final.clipIndex].startFrame + final.range.upperBound)
    }

    private typealias Allow = (_ track: Int, _ run: Run) -> Bool

    private struct Solution {
        var cost: Double
        /// Per track: piece range taken.
        var runs: [ClosedRange<Int>]
        var skipped: [Int]
    }

    /// The cheapest assignment where every track fits, or nil.
    private func best(allow: Allow = { _, _ in true }) -> Solution? {
        let count = pieces.count
        let trackCount = lengths.count
        let infinity = Double.infinity
        var cost = Array(repeating: Array(repeating: infinity, count: trackCount + 1), count: count + 1)
        var back = Array(repeating: Array(repeating: (Int, Int, Bool)?.none, count: trackCount + 1), count: count + 1)
        cost[0][0] = 0

        for i in 0..<count {
            for t in 0...trackCount where cost[i][t] < infinity {
                let base = cost[i][t]
                let piece = pieces[i]
                // Skip a piece as extra audio. Long pieces are costly to discard.
                let skipCost = 0.3 + settings.seconds(Int64(piece.range.count)) / 60
                if base + skipCost < cost[i + 1][t] {
                    cost[i + 1][t] = base + skipCost
                    back[i + 1][t] = (i, t, true)
                }
                guard t < trackCount else { continue }

                for j in i..<count {
                    let run = run(i, j)
                    let edgePenalty = (pieces[i].startsClip ? 0 : 0.2) + (pieces[j].endsClip ? 0 : 0.2)
                    var extra: Double
                    if let length = lengths[t] {
                        if run.low > length + settings.allowed(length) { break }
                        let miss = TrackMatcher.distance(length, run.low, run.high)
                        guard miss <= settings.allowed(length) else { continue }
                        let clipsJoined = Set(pieces[i...j].map(\.clipIndex)).count - 1
                        extra = miss / settings.allowed(length) + edgePenalty + Double(clipsJoined) * 0.1
                    } else {
                        // Without a length, only a whole single clip is a safe track.
                        guard pieces[i].startsClip, pieces[j].endsClip,
                            pieces[i].clipIndex == pieces[j].clipIndex
                        else {
                            if pieces[j].clipIndex != pieces[i].clipIndex { break }
                            continue
                        }
                        extra = 0.2
                    }
                    guard allow(t, run) else { continue }
                    if base + extra < cost[j + 1][t + 1] {
                        cost[j + 1][t + 1] = base + extra
                        back[j + 1][t + 1] = (i, t, false)
                    }
                }
            }
        }
        guard cost[count][trackCount] < infinity else { return nil }

        var runs: [ClosedRange<Int>] = []
        var skipped: [Int] = []
        var i = count
        var t = trackCount
        while i > 0 {
            guard let (pi, pt, isSkip) = back[i][t] else { return nil }
            if isSkip { skipped.append(pi) } else { runs.append(pi...(i - 1)) }
            i = pi
            t = pt
        }
        return Solution(cost: cost[count][trackCount], runs: runs.reversed(), skipped: skipped.reversed())
    }

    /// The fit, if there is exactly one that works.
    mutating func uniqueFit() -> TrackMatcher.Plan? {
        guard !lengths.isEmpty else {
            lastFailure = "the album file lists no tracks"
            return nil
        }
        guard let solution = best() else {
            lastFailure = lengths.allSatisfy({ $0 != nil })
                ? "no way of cutting the recording fits the listed lengths"
                : "the clips do not line up with the tracks"
            return nil
        }

        // Is there another fit that puts some track somewhere clearly different?
        let chosen = solution.runs.map { run($0.lowerBound, $0.upperBound) }
        for track in lengths.indices {
            let margin = settings.frames(max(2, lengths[track].map(settings.allowed) ?? 2))
            let elsewhere: Allow = { t, candidate in
                t != track || abs(candidate.start - chosen[track].start) > margin
                    || abs(candidate.end - chosen[track].end) > margin
            }
            if best(allow: elsewhere) != nil {
                let title = "track \(track + 1)"
                lastFailure = "more than one way of cutting the recording fits (\(title) could start or end in more than one place)"
                return nil
            }
        }
        return makePlan(solution)
    }

    private func makePlan(_ solution: Solution) -> TrackMatcher.Plan {
        var plan = TrackMatcher.Plan(tracks: [])
        for (track, pieceRange) in solution.runs.enumerated() {
            let measured = run(pieceRange.lowerBound, pieceRange.upperBound)
            var keepSilence = false
            if let length = lengths[track] {
                keepSilence = TrackMatcher.keepJoinSilence(
                    length: length, sound: measured.low, join: measured.join, trailing: measured.trailing)
            }
            var slices: [TrackMatcher.Slice] = []
            var index = pieceRange.lowerBound
            while index <= pieceRange.upperBound {
                let clipIndex = pieces[index].clipIndex
                var last = index
                while last + 1 <= pieceRange.upperBound, pieces[last + 1].clipIndex == clipIndex { last += 1 }
                let clip = clips[clipIndex]
                let isLastClip = last == pieceRange.upperBound
                let end = keepSilence && !isLastClip ? clip.storedFrames : pieces[last].range.upperBound
                slices.append(TrackMatcher.Slice(clip: clip.number, range: pieces[index].range.lowerBound..<end))
                index = last + 1
            }
            if !pieces[pieceRange.lowerBound].startsClip { plan.quietCuts += 1 }
            plan.joins += slices.count - 1
            plan.tracks.append(TrackMatcher.TrackPlan(
                track: track, slices: slices, recordedFrames: settings.frames(measured.low)))
        }
        plan.extras = solution.skipped.map {
            TrackMatcher.Slice(clip: clips[pieces[$0].clipIndex].number, range: pieces[$0].range)
        }
        return plan
    }
}
