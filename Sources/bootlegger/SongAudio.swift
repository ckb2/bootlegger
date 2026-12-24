import Foundation

/// The slice of tape that makes up one song: one range normally, several when
/// playback was paused part way through and the silent stretch was spliced out.
struct SongAudio {
    var ranges: [Range<Int64>]
    var leadTrim: Int64 = 0
    var tailTrim: Int64 = 0

    /// Total frames before edge trimming — the figure the completeness check
    /// compares against Music's reported duration.
    var rawFrameCount: Int64 { ranges.reduce(0) { $0 + Int64($1.count) } }

    var frameCount: Int64 { max(0, rawFrameCount - leadTrim - tailTrim) }

    /// The ranges with the head and tail trims applied.
    var trimmedRanges: [Range<Int64>] {
        var remainingLead = leadTrim
        var remainingTail = tailTrim
        var result: [Range<Int64>] = []

        for range in ranges {
            var lower = range.lowerBound
            let take = min(remainingLead, Int64(range.count))
            lower += take
            remainingLead -= take
            if lower < range.upperBound { result.append(lower..<range.upperBound) }
        }
        for index in result.indices.reversed() where remainingTail > 0 {
            let take = min(remainingTail, Int64(result[index].count))
            result[index] = result[index].lowerBound..<(result[index].upperBound - take)
            remainingTail -= take
            if result[index].isEmpty { result.remove(at: index) }
        }
        return result
    }
}
