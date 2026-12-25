import Foundation
import Testing

@testable import bootlegger

private let rate = 1000.0  // one frame per millisecond keeps the arithmetic readable
private func f(_ seconds: Double) -> Int64 { Int64(seconds * rate) }

@Suite struct GapDetectorTests {
    private func run(
        _ pattern: [(Double, Float)], gap: Double = 1.5, maxSilence: Double = 10, finish: Bool = true
    ) -> [GapDetector.Event] {
        var settings = GapDetector.Settings()
        settings.gapSeconds = gap
        settings.maximumStoredSilence = maxSilence
        var detector = GapDetector(settings: settings, sampleRate: rate, channels: 2)
        var events: [GapDetector.Event] = []
        for (seconds, level) in pattern {
            // Odd slice sizes so windows straddle calls.
            var samples = [Float](repeating: level, count: Int(f(seconds)) * 2)[...]
            while !samples.isEmpty {
                let take = min(samples.count, 137)
                events += detector.process(samples.prefix(take))
                samples = samples.dropFirst(take)
            }
        }
        if finish { events += detector.finish() }
        return events
    }

    private func clips(_ events: [GapDetector.Event]) -> [GapDetector.Clip] {
        events.compactMap { if case let .clipClosed(clip) = $0 { clip } else { nil } }
    }

    @Test func leadingSilenceIsIgnored() {
        let result = clips(run([(5, 0), (3, 0.5)]))
        #expect(result == [.init(start: f(5), soundEnd: f(8), end: f(8), quietRuns: [])])
    }

    @Test func splitsAtGapsAndKeepsTrailingSilence() {
        let result = clips(run([(3, 0.5), (2, 0), (4, 0.5)]))
        #expect(result.count == 2)
        #expect(result[0] == .init(start: 0, soundEnd: f(3), end: f(5), quietRuns: []))
        #expect(result[1].start == f(5))
        #expect(result[1].soundEnd == f(9))
    }

    @Test func shortQuietPassagesAreCandidatesNotSplits() {
        let result = clips(run([(3, 0.5), (0.5, 0), (3, 0.5), (0.1, 0), (1, 0.5)]))
        #expect(result.count == 1)
        #expect(result[0].quietRuns == [f(3)..<f(3.5)])
    }

    @Test func longSilenceIsCappedInTheStoredClip() {
        let events = run([(2, 0.5), (60, 0), (2, 0.5)], maxSilence: 10)
        let result = clips(events)
        #expect(result.count == 2)
        #expect(result[0].end == f(12))
        #expect(result[1].start == f(62))
        // The first clip is closed as soon as the cap is reached, not when sound returns.
        let firstClose = events.firstIndex { if case .clipClosed = $0 { true } else { false } }!
        let secondStart = events.lastIndex(of: .soundStarted(f(62)))!
        #expect(firstClose < secondStart)
    }

    @Test func stoppingMidSongKeepsTheLastClip() {
        let result = clips(run([(2, 0.5), (2, 0), (3, 0.5)]))
        #expect(result.last == .init(start: f(4), soundEnd: f(7), end: f(7), quietRuns: []))
    }

    @Test func stoppingDuringAShortQuietTailTrimsIt() {
        let result = clips(run([(2, 0.5), (1, 0)]))
        #expect(result == [.init(start: 0, soundEnd: f(2), end: f(3), quietRuns: [])])
    }

    @Test func onlySilenceMeansNothingHeard() {
        var detector = GapDetector(sampleRate: rate, channels: 2)
        _ = detector.process([Float](repeating: 0, count: 20_000))
        #expect(!detector.heardSound)
        #expect(detector.finish().isEmpty)
    }

    @Test func aStalledSourceEndsTheClip() {
        var detector = GapDetector(sampleRate: rate, channels: 1)
        _ = detector.process([Float](repeating: 0.5, count: 3000))
        let events = detector.sourceStalled()
        #expect(events == [.soundEnded(f(3)), .clipClosed(.init(start: 0, soundEnd: f(3), end: f(3), quietRuns: []))])
    }
}

@Suite struct TrackMatcherTests {
    private let settings = TrackMatcher.Settings(sampleRate: rate, tolerance: 3, relativeTolerance: 0)

    /// Clips laid end to end, each followed by `silence` seconds.
    private func clips(_ seconds: [Double], silence: Double = 2, quiet: [Int: [Range<Double>]] = [:])
        -> [TrackMatcher.Clip]
    {
        var start: Int64 = 0
        return seconds.enumerated().map { index, length in
            let clip = TrackMatcher.Clip(
                number: index + 1, startFrame: start, soundFrames: f(length),
                storedFrames: f(length + silence),
                quietRuns: (quiet[index + 1] ?? []).map { f($0.lowerBound)..<f($0.upperBound) })
            start += f(length + silence)
            return clip
        }
    }

    private func album(_ lengths: [Double?]) -> AlbumFile {
        var album = AlbumFile(artist: "A", album: "B")
        album.tracks = lengths.enumerated().map { .init(title: "T\($0.offset + 1)", length: $0.element) }
        return album
    }

    private func match(_ clips: [TrackMatcher.Clip], _ lengths: [Double?], edits: [TrackMatcher.Edit] = [])
        throws -> TrackMatcher.Outcome
    {
        try TrackMatcher.match(clips: clips, album: album(lengths), edits: edits, settings: settings)
    }

    @Test func exactMatchTags() throws {
        guard case let .matched(plan) = try match(clips([200, 180, 240]), [201, 179, 240]) else {
            Issue.record("expected a match")
            return
        }
        #expect(plan.tracks.map { $0.slices.map(\.clip) } == [[1], [2], [3]])
        #expect(plan.extras.isEmpty)
    }

    @Test func countMatchWithoutLengthsNeedsConfirmation() throws {
        guard case .needsConfirmation = try match(clips([200, 180]), [nil, nil]) else {
            Issue.record("expected confirmation")
            return
        }
        guard case .needsConfirmation = try match(clips([200, 180]), [200, nil]) else {
            Issue.record("one missing length is enough to ask")
            return
        }
    }

    @Test func aQuietPassageThatSplitAClipIsJoined() throws {
        // Track 2 (300 s) has a 2-second silence in the middle and became clips 2 and 3.
        guard case let .matched(plan) = try match(clips([200, 149, 149, 240]), [200, 300, 240]) else {
            Issue.record("expected a match")
            return
        }
        #expect(plan.tracks.map { $0.slices.map(\.clip) } == [[1], [2, 3], [4]])
        // The silence was part of the song, so it is kept.
        #expect(plan.tracks[1].slices[0].range == 0..<f(151))
    }

    @Test func aPauseIsJoinedWithoutItsSilence() throws {
        // Paused for long enough that the stored silence was capped at 10 s.
        guard case let .matched(plan) = try match(clips([100, 140, 200], silence: 10), [240, 200]) else {
            Issue.record("expected a match")
            return
        }
        #expect(plan.tracks[0].slices.map(\.range) == [0..<f(100), 0..<f(140)])
    }

    @Test func aShortExtraClipIsSkipped() throws {
        guard case let .matched(plan) = try match(clips([200, 4, 180]), [200, 180]) else {
            Issue.record("expected a match")
            return
        }
        #expect(plan.extras.map(\.clip) == [2])
    }

    @Test func songsSeparatedOnlyByAShortSilenceAreCutThere() throws {
        // Gapless-ish: 0.8 s between songs, below --gap, so one clip.
        let joined = clips([200 + 0.8 + 180], quiet: [1: [200..<200.8]])
        guard case let .matched(plan) = try match(joined, [200, 180]) else {
            Issue.record("expected a match")
            return
        }
        #expect(plan.tracks.map { $0.slices[0].range } == [0..<f(200), f(200.8)..<f(380.8)])
        #expect(plan.quietCuts == 1)
    }

    @Test func aQuietPassageInsideASongIsNotCut() throws {
        // One 300 s song with a quiet passage at 120 s.
        let one = clips([300], quiet: [1: [120..<121]])
        guard case let .matched(plan) = try match(one, [300]) else {
            Issue.record("expected a match")
            return
        }
        #expect(plan.tracks[0].slices[0].range == 0..<f(300))
    }

    @Test func songsThatRanTogetherGetASplitSuggestionNotACut() throws {
        guard case let .mismatch(report) = try match(clips([200, 420, 180]), [200, 240, 180, 180]) else {
            Issue.record("must not cut without a silence")
            return
        }
        #expect(report.suggestions == [.split(2, 240)])
        #expect(report.suggestionsFit)
    }

    @Test func pauseSplitSuggestsAJoinWhenTheFitFails() throws {
        // Without lengths the fitter cannot join; with a missing length it must not.
        guard case let .mismatch(report) = try match(clips([200, 100, 140, 180]), [200, nil, 180]) else {
            Issue.record("expected a mismatch")
            return
        }
        #expect(report.rows.count == 4)
        #expect(report.notes.contains { $0.contains("no length") })
    }

    @Test func twoEquallyGoodFitsAreAmbiguous() throws {
        // Three equal clips, two equal tracks: which one is the extra?
        guard case let .mismatch(report) = try match(clips([200, 200, 200]), [200, 200]) else {
            Issue.record("must not guess")
            return
        }
        #expect(report.reason.contains("more than one"))
    }

    @Test func poorFitReportsRowsAndAJoin() throws {
        // Track 2 was paused part way, and track 3 is a different version (+20 s).
        guard case let .mismatch(report) = try match(clips([200, 100, 140, 200]), [200, 240, 180]) else {
            Issue.record("expected a mismatch")
            return
        }
        #expect(report.rows.map(\.recorded) == [200, 100, 140, 200])
        #expect(report.suggestions.contains(.join([2, 3])))
        #expect(!report.suggestionsFit)
    }

    @Test func manualEditsApplyInOrder() throws {
        let recorded = clips([200, 100, 140, 5, 420])
        let edits: [TrackMatcher.Edit] = [.join([2, 3]), .skip(4), .split(5, 240)]
        guard case let .matched(plan) = try match(recorded, [200, 240, 240, 180], edits: edits) else {
            Issue.record("expected a match")
            return
        }
        #expect(plan.tracks.map { $0.slices.map(\.clip) } == [[1], [2, 3], [5], [5]])
        #expect(plan.tracks[3].slices[0].range == f(240)..<f(420))
    }

    @Test func manualEditsThatStillDoNotFitAreRefused() throws {
        guard case .mismatch = try match(clips([200, 100]), [200, 240], edits: [.skip(2)]) else {
            Issue.record("expected a mismatch")
            return
        }
    }

    @Test func conflictingEditsAreRejected() {
        #expect(throws: BootleggerError.self) {
            try match(clips([1, 2, 3]), [3, 3], edits: [.join([1, 2]), .skip(2)])
        }
        #expect(throws: BootleggerError.self) {
            try match(clips([1, 2, 3]), [3, 3], edits: [.join([1, 3])])
        }
        #expect(throws: BootleggerError.self) {
            try match(clips([1, 2]), [3], edits: [.skip(9)])
        }
    }

    @Test func editsParseAndPrint() throws {
        #expect(try TrackMatcher.Edit.parseJoin("3+4") == .join([3, 4]))
        #expect(try TrackMatcher.Edit.parseSplit("5@3:42") == .split(5, 222))
        #expect(TrackMatcher.Edit.split(5, 222).description == "--split 5@3:42")
        #expect(throws: BootleggerError.self) { try TrackMatcher.Edit.parseJoin("3") }
        #expect(throws: BootleggerError.self) { try TrackMatcher.Edit.parseSplit("5@3") }
    }

    /// Clips from live test 3: three Bandcamp tracks that each end in 6–8 s of
    /// silence counted in their listed length, then 6 s of the next song.
    private var liveTest3: [TrackMatcher.Clip] {
        let measured: [(sound: Double, stored: Double)] = [(155.3, 161.42), (194.67, 201.66), (183.44, 191.5), (6.08, 11.24)]
        var start: Int64 = 0
        return measured.enumerated().map { index, clip in
            defer { start += f(clip.stored) }
            return TrackMatcher.Clip(
                number: index + 1, startFrame: start, soundFrames: f(clip.sound), storedFrames: f(clip.stored))
        }
    }

    @Test func silenceAtTheEndOfATrackCountsTowardsItsListedLength() throws {
        let realistic = TrackMatcher.Settings(sampleRate: rate)  // 3 s or 2 %
        guard case let .matched(plan) = try TrackMatcher.match(
            clips: liveTest3, album: album([160, 200, 190]), settings: realistic)
        else {
            Issue.record("expected a match")
            return
        }
        #expect(plan.tracks.map { $0.slices.map(\.clip) } == [[1], [2], [3]])
        #expect(plan.unlistedTail?.clip == 4)
        #expect(plan.extras.isEmpty)
        // Tagged files hold the sound, not the silence.
        #expect(plan.tracks[0].slices[0].range == 0..<f(155.3))
    }

    @Test func aShortLastClipIsSkippedNotJoinedInSuggestions() throws {
        // Same recording, but the album lists a fourth track that was never played.
        let realistic = TrackMatcher.Settings(sampleRate: rate)
        guard case let .mismatch(report) = try TrackMatcher.match(
            clips: liveTest3, album: album([160, 200, 190, 240]), settings: realistic)
        else {
            Issue.record("expected a mismatch")
            return
        }
        #expect(!report.suggestions.contains(.join([3, 4])))
        #expect(report.suggestions.contains(.skip(4)))
    }

    @Test func aShortLastTrackThatIsListedStillMatches() throws {
        // The last clip is short, but the album has a short last track for it.
        guard case let .matched(plan) = try match(clips([200, 180, 20]), [200, 180, 20]) else {
            Issue.record("expected a match")
            return
        }
        #expect(plan.unlistedTail == nil)
        #expect(plan.tracks.count == 3)
    }

    @Test func soundLongerThanTheListedLengthStillFails() throws {
        // Trailing silence widens the range upwards only.
        guard case .mismatch = try match(clips([210]), [200]) else {
            Issue.record("expected a mismatch")
            return
        }
    }

    @Test func reportNamesTheCommand() throws {
        guard case let .mismatch(report) = try match(clips([200, 420]), [200, 240, 180]) else {
            Issue.record("expected a mismatch")
            return
        }
        let text = TrackMatcher.render(report, session: "/x/My Session", albumPath: nil)
        #expect(text.contains("bootlegger apply '/x/My Session' --split 2@4:00"))
    }
}
