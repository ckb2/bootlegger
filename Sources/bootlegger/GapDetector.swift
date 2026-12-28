import Foundation

/// Splits a continuous stream into clips at silent gaps.
///
/// Fed interleaved samples in order, in slices of any size. It runs on the tape
/// writer thread, never on the realtime audio thread, so it may allocate.
///
/// Each clip runs from its first audible window to the start of the next clip's
/// sound, so its trailing silence is kept — but only up to `maximumStoredSilence`,
/// so an idle source cannot fill the disk. Silence before the first sound is
/// never part of a clip. Shorter quiet stretches inside a clip are recorded as
/// `quietRuns`: candidates where a cut could go if the listed track lengths say
/// two songs ran together.
struct GapDetector {
    struct Settings: Equatable {
        /// A silence at least this long ends a clip.
        var gapSeconds: Double = 1.5
        /// Quiet stretches inside a clip at least this long are kept as cut candidates.
        var candidateSeconds: Double = 0.3
        /// Trailing silence stored with a clip is cut down to this.
        var maximumStoredSilence: Double = 10
        /// RMS below this, over one window, counts as silence.
        var thresholdDecibels: Double = -60
        var windowSeconds: Double = 0.010
    }

    struct Clip: Equatable {
        /// First audible frame.
        var start: Int64
        /// End of the last audible window: the clip's sound is `start..<soundEnd`.
        var soundEnd: Int64
        /// End of the stored clip, trailing silence included.
        var end: Int64
        /// Quiet stretches inside the sound, in absolute frames.
        var quietRuns: [Range<Int64>]

        var soundFrames: Int64 { soundEnd - start }
    }

    enum Event: Equatable {
        /// A clip has begun at this frame.
        case soundStarted(Int64)
        /// Silence has lasted long enough to end the clip; its sound ended here.
        /// The clip itself closes later, once its trailing silence is known.
        case soundEnded(Int64)
        case clipClosed(Clip)
    }

    private enum State {
        case idle
        case sounding
        /// Gap reached; waiting for sound or for the stored-silence limit.
        case trailing
    }

    let settings: Settings
    let channels: Int
    let windowFrames: Int64
    private let threshold: Float
    private let gapFrames: Int64
    private let candidateFrames: Int64
    private let maximumSilenceFrames: Int64

    private var state = State.idle
    private var clipStart: Int64 = 0
    private var soundEnd: Int64 = 0
    private var quietStart: Int64?
    private var quietRuns: [Range<Int64>] = []

    /// Partial window carried between calls.
    private var windowStart: Int64 = 0
    private var windowSum: Float = 0
    private var windowSamples = 0
    /// Channel of the next sample: slices may end part way through a frame.
    private var channel = 0

    /// Whether anything audible has arrived yet.
    private(set) var heardSound = false
    /// Frames seen so far.
    private(set) var position: Int64 = 0

    init(settings: Settings = Settings(), sampleRate: Double, channels: Int) {
        self.settings = settings
        self.channels = max(1, channels)
        windowFrames = max(1, Int64(settings.windowSeconds * sampleRate))
        threshold = Float(pow(10, settings.thresholdDecibels / 20))
        gapFrames = Int64(settings.gapSeconds * sampleRate)
        candidateFrames = Int64(settings.candidateSeconds * sampleRate)
        maximumSilenceFrames = Int64(settings.maximumStoredSilence * sampleRate)
    }

    var isInClip: Bool {
        switch state {
        case .idle: return false
        case .sounding, .trailing: return true
        }
    }

    /// Where the open clip began, if one is open.
    var openClipStart: Int64? { isInClip ? clipStart : nil }

    /// Frames of sound in the open clip so far, for progress display.
    var openClipSoundFrames: Int64 {
        switch state {
        case .idle: return 0
        case .sounding: return (quietStart ?? position) - clipStart
        case .trailing: return soundEnd - clipStart
        }
    }

    /// Feeds the next interleaved samples. Returns what happened, in order.
    mutating func process<C: Collection>(_ samples: C) -> [Event] where C.Element == Float {
        var events: [Event] = []
        for sample in samples {
            windowSum += sample * sample
            windowSamples += 1
            channel += 1
            guard channel == channels else { continue }
            channel = 0
            position += 1
            if position - windowStart >= windowFrames {
                closeWindow(into: &events)
            }
        }
        return events
    }

    /// The source stopped delivering audio altogether (paused, closed) for longer
    /// than a gap. Treats it as a gap at the current position.
    mutating func sourceStalled() -> [Event] {
        switch state {
        case .idle:
            return []
        case .sounding:
            let end = quietStart ?? position
            quietStart = nil
            state = .idle
            return [.soundEnded(end), .clipClosed(Clip(start: clipStart, soundEnd: end, end: position, quietRuns: quietRuns))]
        case .trailing:
            // Nothing more is coming to end the trailing silence: save the clip now.
            return finish()
        }
    }

    /// Closes whatever clip is open, at the current position.
    mutating func finish() -> [Event] {
        switch state {
        case .idle:
            return []
        case .sounding:
            // A quiet tail shorter than a gap is trailing silence, not sound.
            let end = quietStart ?? position
            state = .idle
            return [.clipClosed(Clip(start: clipStart, soundEnd: end, end: position, quietRuns: quietRuns))]
        case .trailing:
            state = .idle
            return [.clipClosed(Clip(
                start: clipStart, soundEnd: soundEnd,
                end: min(position, soundEnd + maximumSilenceFrames), quietRuns: quietRuns))]
        }
    }

    // MARK: - Windows

    private mutating func closeWindow(into events: inout [Event]) {
        let rms = (windowSum / Float(max(1, windowSamples))).squareRoot()
        let start = windowStart
        let end = position
        windowStart = position
        windowSum = 0
        windowSamples = 0

        if rms >= threshold {
            loud(start: start, end: end, into: &events)
        } else {
            quiet(start: start, end: end, into: &events)
        }
    }

    private mutating func loud(start: Int64, end: Int64, into events: inout [Event]) {
        heardSound = true
        switch state {
        case .idle:
            open(at: start, into: &events)
        case .sounding:
            if let quiet = quietStart {
                if start - quiet >= candidateFrames { quietRuns.append(quiet..<start) }
                quietStart = nil
            }
        case .trailing:
            events.append(.clipClosed(Clip(
                start: clipStart, soundEnd: soundEnd,
                end: min(start, soundEnd + maximumSilenceFrames), quietRuns: quietRuns)))
            open(at: start, into: &events)
        }
    }

    private mutating func quiet(start: Int64, end: Int64, into events: inout [Event]) {
        switch state {
        case .idle:
            break
        case .sounding:
            if quietStart == nil { quietStart = start }
            if end - quietStart! >= gapFrames {
                soundEnd = quietStart!
                quietStart = nil
                state = .trailing
                events.append(.soundEnded(soundEnd))
                if end - soundEnd >= maximumSilenceFrames { closeTrailing(into: &events) }
            }
        case .trailing:
            if end - soundEnd >= maximumSilenceFrames { closeTrailing(into: &events) }
        }
    }

    private mutating func closeTrailing(into events: inout [Event]) {
        events.append(.clipClosed(Clip(
            start: clipStart, soundEnd: soundEnd,
            end: soundEnd + maximumSilenceFrames, quietRuns: quietRuns)))
        state = .idle
    }

    private mutating func open(at frame: Int64, into events: inout [Event]) {
        state = .sounding
        clipStart = frame
        soundEnd = frame
        quietStart = nil
        quietRuns = []
        events.append(.soundStarted(frame))
    }
}
