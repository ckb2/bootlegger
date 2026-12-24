import Foundation

/// Locates quiet stretches in captured audio so cuts land in the gap between
/// songs rather than a few milliseconds into one of them.
struct SilenceFinder {
    /// RMS below this counts as silence. -60 dBFS is quiet enough to exclude
    /// fade-outs and room tone on live tracks but generous enough to catch the
    /// dithered near-silence between tracks on a CD rip.
    var thresholdDecibels: Double = -60
    /// Analysis hop. Short enough to place a cut tightly, long enough that a
    /// single zero-crossing does not read as a gap.
    var windowSeconds: Double = 0.010
    /// How far either side of the anchor to look for a gap.
    var searchRadiusSeconds: Double = 0.400
    /// A gap must last at least this long to be treated as a track boundary.
    var minimumGapSeconds: Double = 0.020

    private var threshold: Float { Float(pow(10, thresholdDecibels / 20)) }

    /// A refined boundary: where the outgoing song should stop and the incoming
    /// one should start. They differ when a real gap was found — the silence
    /// belongs to neither song.
    struct Boundary {
        var endOfPrevious: Int64
        var startOfNext: Int64
    }

    /// Snaps a position-anchored boundary onto the nearest real gap.
    ///
    /// If no gap is found — gapless albums, crossfades, DJ mixes — the anchor is
    /// returned untouched, which is the best estimate available.
    func refine(boundary anchor: Int64, in tape: ScratchTape) -> Boundary {
        let radius = Int64(searchRadiusSeconds * tape.sampleRate)
        let lower = max(tape.baseFrame, anchor - radius)
        let upper = min(tape.framesWritten, anchor + radius)
        guard upper > lower else {
            return Boundary(endOfPrevious: anchor, startOfNext: anchor)
        }

        guard let gap = longestQuietRun(in: lower..<upper, tape: tape),
            Double(gap.count) / tape.sampleRate >= minimumGapSeconds
        else {
            return Boundary(endOfPrevious: anchor, startOfNext: anchor)
        }
        return Boundary(endOfPrevious: gap.lowerBound, startOfNext: gap.upperBound)
    }

    /// How much silence to shave off the head and tail of a finished song.
    /// Bounded so a genuinely quiet intro is never mistaken for dead air.
    func edgeTrim(
        of ranges: [Range<Int64>], tape: ScratchTape, budgetSeconds: Double = 3.0
    ) -> (lead: Int64, tail: Int64) {
        guard let first = ranges.first, let last = ranges.last else { return (0, 0) }
        let budget = Int64(budgetSeconds * tape.sampleRate)

        let headWindow = first.lowerBound..<min(first.upperBound, first.lowerBound + budget)
        let tailWindow = max(last.lowerBound, last.upperBound - budget)..<last.upperBound

        let lead = firstLoudFrame(in: headWindow, tape: tape).map { $0 - first.lowerBound } ?? 0
        let tail = lastLoudFrame(in: tailWindow, tape: tape).map { last.upperBound - $0 } ?? 0
        return (max(0, lead), max(0, tail))
    }

    // MARK: - Scanning

    private func longestQuietRun(in range: Range<Int64>, tape: ScratchTape) -> Range<Int64>? {
        var best: Range<Int64>?
        var runStart: Int64?

        forEachWindow(in: range, tape: tape) { start, end, isQuiet in
            if isQuiet {
                if runStart == nil { runStart = start }
            } else if let begin = runStart {
                let run = begin..<start
                if run.count > (best?.count ?? 0) { best = run }
                runStart = nil
            }
            _ = end
        }
        if let begin = runStart {
            let run = begin..<range.upperBound
            if run.count > (best?.count ?? 0) { best = run }
        }
        return best
    }

    private func firstLoudFrame(in range: Range<Int64>, tape: ScratchTape) -> Int64? {
        var found: Int64?
        forEachWindow(in: range, tape: tape) { start, _, isQuiet in
            if !isQuiet, found == nil { found = start }
        }
        return found
    }

    private func lastLoudFrame(in range: Range<Int64>, tape: ScratchTape) -> Int64? {
        var found: Int64?
        forEachWindow(in: range, tape: tape) { _, end, isQuiet in
            if !isQuiet { found = end }
        }
        return found
    }

    /// Walks `range` in analysis windows, reporting each window's loudness.
    private func forEachWindow(
        in range: Range<Int64>, tape: ScratchTape,
        _ body: (_ start: Int64, _ end: Int64, _ isQuiet: Bool) -> Void
    ) {
        let windowFrames = max(1, Int64(windowSeconds * tape.sampleRate))
        let chunkFrames = windowFrames * 256
        let threshold = self.threshold
        var cursor = range.lowerBound

        while cursor < range.upperBound {
            let chunkEnd = min(cursor + chunkFrames, range.upperBound)
            guard let samples = try? tape.read(frames: cursor..<chunkEnd) else { return }

            var offset: Int64 = 0
            while cursor + offset < chunkEnd {
                let windowEnd = min(offset + windowFrames, chunkEnd - cursor)
                let start = Int(offset) * tape.channels
                let count = Int(windowEnd - offset) * tape.channels

                var sum: Float = 0
                for index in start..<(start + count) {
                    let sample = samples[index]
                    sum += sample * sample
                }
                let rms = (sum / Float(max(1, count))).squareRoot()
                body(cursor + offset, cursor + windowEnd, rms < threshold)
                offset = windowEnd
            }
            cursor = chunkEnd
        }
    }
}
