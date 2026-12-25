import Foundation
import Testing

@testable import bootlegger

private let rate = 48_000.0

private func withTape(_ body: (ScratchTape, URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("bootlegger-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(ScratchTape(directory: directory, channels: 2, sampleRate: rate), directory)
}

private func frames(_ seconds: Double) -> Int64 { Int64(seconds * rate) }

private func append(_ seconds: Double, level: Float, to tape: ScratchTape) throws {
    try tape.append([Float](repeating: level, count: Int(frames(seconds)) * 2)[...])
}

private func diskUsage(of directory: URL) throws -> Int {
    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .reduce(0) { total, url in
            var info = stat()
            #expect(stat(url.path, &info) == 0)
            return total + Int(info.st_blocks) * 512
        }
}

@Suite struct SongSpanTests {
    @Test func cutsLandOnTheGapsAroundASong() throws {
        try withTape { tape, _ in
            try append(2, level: 0.5, to: tape)
            try append(0.2, level: 0, to: tape)
            try append(5, level: 0.5, to: tape)
            try append(0.2, level: 0, to: tape)
            try append(2, level: 0.5, to: tape)

            // Anchors are deliberately a little off the gaps.
            let span = try #require(
                Recorder.span(
                    from: frames(2.25), to: frames(7.15), silence: SilenceFinder(), tape: tape))
            let window = frames(0.011)
            #expect(abs(span.lowerBound - frames(2.2)) <= window)
            #expect(abs(span.upperBound - frames(7.2)) <= window)
        }
    }

    @Test func audioFromBeforeTheTapeDoesNotCountTowardsCompleteness() throws {
        try withTape { tape, _ in
            try append(5, level: 0.5, to: tape)
            // A 60 s track joined 55 s in: its start is 55 s before the tape's.
            let span = try #require(
                Recorder.span(
                    from: -frames(55), to: frames(5), silence: SilenceFinder(), tape: tape))
            #expect(span == 0..<frames(5))
            #expect(
                Recorder.completenessProblem(
                    recorded: Double(span.count) / rate, expected: 60, sawSeek: false, tolerance: 3)
                    != nil)
        }
    }

    @Test func tracksJoinedPartWayThroughAreNotStarted() {
        #expect(Recorder.heardFromStart(position: 0))
        #expect(Recorder.heardFromStart(position: 1.2))
        #expect(!Recorder.heardFromStart(position: 61))
    }

    @Test func pausesAreSplicedOut() {
        #expect(Recorder.subtract([20..<30, 50..<60], from: 0..<100) == [0..<20, 30..<50, 60..<100])
        #expect(Recorder.subtract([90..<120], from: 0..<100) == [0..<90])
        #expect(Recorder.subtract([], from: 0..<100) == [0..<100])
    }

    @Test func completenessAllowsOnlyTheTolerance() {
        func problem(_ recorded: Double, seek: Bool = false) -> String? {
            Recorder.completenessProblem(
                recorded: recorded, expected: 200, sawSeek: seek, tolerance: 3)
        }
        #expect(problem(198) == nil)
        #expect(problem(190) != nil)
        // Seen in practice: listed as 148 s, but the stream itself ran 152.3 s.
        #expect(problem(204.3) == nil)
        #expect(problem(230) != nil)
        #expect(problem(200, seek: true) != nil)
    }
}

@Suite struct ScratchTapeTests {
    @Test func compactionKeepsFrameNumbers() throws {
        try withTape { tape, directory in
            try append(5, level: 0.25, to: tape)
            try append(1, level: 0.75, to: tape)
            let before = try diskUsage(of: directory)
            try tape.compact(discardingBefore: frames(5))

            #expect(tape.baseFrame == frames(5))
            #expect(tape.framesWritten == frames(6))
            let first = try tape.read(frames: frames(5)..<frames(5) + 1)
            #expect(first == [0.75, 0.75])
            let after = try diskUsage(of: directory)
            #expect(after < before / 3)
        }
    }

    @Test func punchingAPauseFreesDiskAndLeavesTheSongIntact() throws {
        try withTape { tape, directory in
            // Compact first so that the base frame is not zero.
            try append(1.3, level: 0.1, to: tape)
            try tape.compact(discardingBefore: frames(1.3))
            let start = tape.framesWritten
            try append(1, level: 0.25, to: tape)
            try append(20, level: 0, to: tape)
            try append(1, level: 0.75, to: tape)
            let pause = (start + frames(1))..<(start + frames(21))
            let before = try diskUsage(of: directory)

            try tape.punchHole(in: pause)
            try tape.punchHole(in: pause)  // Repeated on every tick, so must be harmless.

            let after = try diskUsage(of: directory)
            #expect(after < before / 4)
            // Appending carries on where it left off.
            try append(1, level: 0.5, to: tape)

            let head = try tape.read(frames: start..<pause.lowerBound)
            let tail = try tape.read(frames: pause.upperBound..<start + frames(22))
            let appended = try tape.read(frames: start + frames(22)..<tape.framesWritten)
            #expect(head.allSatisfy { $0 == 0.25 })
            #expect(tail.allSatisfy { $0 == 0.75 })
            #expect(appended.allSatisfy { $0 == 0.5 })
        }
    }
}

@Suite struct RingBufferTests {
    @Test func acceptedFramesMatchTheTapeAfterADrop() throws {
        try withTape { tape, _ in
            let ring = RingBuffer(capacityFrames: 100, channels: 2)
            var scratch = [Float](repeating: 0, count: 64)
            var clock: Int64 = 0
            func write(_ level: Float) -> Bool {
                let accepted = ring.write([Float](repeating: level, count: 120), count: 120)
                if accepted { clock += 60 }
                return accepted
            }
            func drain() {
                while ring.read(into: &scratch, body: { try! tape.append($0) }) > 0 {}
            }

            #expect(write(0.1))
            #expect(!write(0.2))
            drain()
            #expect(write(0.3))
            drain()

            #expect(ring.droppedSamples == 120)
            #expect(clock == tape.framesWritten)
            let afterDrop = try tape.read(frames: 60..<61)
            #expect(afterDrop == [0.3, 0.3])
        }
    }
}

@Suite struct StallDetectorTests {
    @Test func bufferingBrieflyIsNotAStall() {
        var detector = StallDetector()
        #expect(detector.update(isStalled: true, isFlowing: false) == nil)
        #expect(detector.update(isStalled: true, isFlowing: false) == nil)
        #expect(detector.update(isStalled: false, isFlowing: true) == nil)
        #expect(detector.update(isStalled: true, isFlowing: false) == nil)
    }

    @Test func aLastingStallIsReportedOnceAndThenRecovers() {
        var detector = StallDetector()
        let changes = (0..<5).map { _ in detector.update(isStalled: true, isFlowing: false) }
        #expect(changes == [nil, nil, .stalled, nil, nil])
        #expect(detector.update(isStalled: false, isFlowing: true) == .recovered)
    }
}

@Suite struct ResamplerTests {
    /// Feeds a sine through in slices the size Core Audio delivers.
    @Test(arguments: [(44_100.0, 48_000.0), (48_000.0, 44_100.0), (24_000.0, 48_000.0)])
    func keepsLengthPitchAndContinuity(source: Double, target: Double) throws {
        let resampler = try Resampler(from: source, to: target, channels: 2)
        let frequency = 997.0
        var output: [Float] = []
        var position = 0
        for _ in 0..<400 {
            let slice = (0..<512).flatMap { index -> [Float] in
                let value = Float(0.5 * sin(2 * .pi * frequency * Double(position + index) / source))
                return [value, -value]
            }
            position += 512
            let result = resampler.convert(slice, frames: 512)
            for frame in 0..<result.frames {
                #expect(result.samples[frame * 2] == -result.samples[frame * 2 + 1])
                output.append(result.samples[frame * 2])
            }
        }
        let seconds = Double(position) / source
        #expect(abs(Double(output.count) / target - seconds) < 0.01)

        // A pure tone satisfies x[n+1] = 2cos(w)x[n] - x[n-1]; a bad join does not.
        let k = Float(2 * cos(2 * .pi * frequency / target))
        let settled = output[2000..<(output.count - 10)]
        let worst = settled.indices.dropFirst().dropLast()
            .map { abs(output[$0 + 1] - k * output[$0] + output[$0 - 1]) }.max() ?? 1
        #expect(worst < 0.001)
        #expect(abs((settled.max() ?? 0) - 0.5) < 0.01)
    }
}
