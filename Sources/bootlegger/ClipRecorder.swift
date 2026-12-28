import AVFoundation
import Foundation
import Synchronization

/// Records a non-Music source into a session of clips split at silent gaps.
///
/// Threads, and what each may do:
/// - Core Audio's realtime thread copies into the ring and counts frames. Nothing else.
/// - The writer thread moves audio from the ring onto the scratch tape and runs
///   the gap detector over it.
/// - `control` (serial) reacts to detector events and drives the status line.
/// - `work` (serial) encodes finished clips and compacts the tape, so a long
///   encode never holds up capture: the tape keeps growing meanwhile.
final class ClipRecorder: @unchecked Sendable {
    struct Options {
        var source: AudioSource
        var tapBundleIDs: [String]
        var processObjects: [AudioObjectID]
        var sessionsRoot: URL
        var scratchDirectory: URL
        var detector = GapDetector.Settings()
        var album: AlbumFile?
        var verbose = false
    }

    /// What the writer thread last saw, for the status line.
    private struct Snapshot {
        var heardSound = false
        var inClip = false
        var soundFrames: Int64 = 0
        var gap = false
    }

    let session: Session
    private let options: Options
    private let tap: ProcessTap
    private let ring: RingBuffer
    private let tape: ScratchTape
    private let sampleRate: Double

    private let capturedFrames = AtomicCounter()
    private let keepWriting = AtomicFlag(true)
    private let writerDone = DispatchSemaphore(value: 0)
    private let snapshot = Mutex(Snapshot())

    private let control = DispatchQueue(label: "io.ckb.bootlegger.clips")
    private let work = DispatchQueue(label: "io.ckb.bootlegger.clip-encode", qos: .utility)
    private let pendingWork = DispatchGroup()
    private var timer: DispatchSourceTimer?

    // Owned by `control`.
    private var clipsClosed = 0
    private var openClipStart: Int64?
    private var silenceWarned = false
    private var noAudioWarned = false
    private let startTime = Date()
    // Main queue only: the tap is rebuilt there when the output device changes.
    private var outputChanges = 0
    private var needsReconnect = false
    private var stopping = false

    /// Recent audio kept while no clip is open, so a clip's first frames are
    /// still on the tape when the detector reports that it began.
    static let idleLookbackSeconds = 3.0
    /// How long only silence (or nothing) may arrive before saying so.
    static let silenceWarningSeconds = 10.0

    init(options: Options) throws {
        self.options = options
        tap = ProcessTap(configuration: .init(
            bundleIdentifiers: options.tapBundleIDs, processObjects: options.processObjects))
        try tap.prepare()
        let format = tap.format!
        sampleRate = format.sampleRate
        ring = RingBuffer(capacityFrames: Int(format.sampleRate * 8), channels: Int(format.channelCount))
        tape = try ScratchTape(
            directory: options.scratchDirectory, channels: Int(format.channelCount), sampleRate: format.sampleRate)

        try FileManager.default.createDirectory(at: options.sessionsRoot, withIntermediateDirectories: true)
        session = try Session.create(
            in: options.sessionsRoot,
            record: .init(
                source: options.source.name, sourceName: options.source.displayName,
                bundleIDs: options.tapBundleIDs, sampleRate: format.sampleRate,
                channels: Int(format.channelCount), gapSeconds: options.detector.gapSeconds, started: Date()))
        if let album = options.album { try session.adopt(album: album) }
    }

    // MARK: - Running

    func start() throws {
        startWriterThread()
        let channels = tape.channels
        try tap.start { [ring, capturedFrames] samples, frames in
            // Realtime thread: copy into the ring and leave. No allocation, no locks, no I/O.
            if ring.write(samples, count: frames * channels) { capturedFrames.add(Int64(frames)) }
        }
        tap.onOutputChange = { [weak self] in self?.outputChanged() }

        let timer = DispatchSource.makeTimerSource(queue: control)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    /// Saves the clip in progress, waits for every encode and closes the session.
    func stop() {
        timer?.cancel()
        timer = nil
        stopping = true
        tap.onOutputChange = nil
        outputChanges += 1
        try? tap.stop()
        // The writer drains the ring, closes the open clip and exits.
        keepWriting.set(false)
        writerDone.wait()
        control.sync {}
        pendingWork.wait()
        Log.setStatus(nil)

        let dropped = ring.droppedSamples
        if dropped > 0 {
            Log.warn("dropped \(dropped / max(1, tape.channels)) frames — the disk could not keep up")
        }
        do { try session.markFinished() } catch { Log.error("could not update \(Session.fileName): \(error)") }
    }

    // MARK: - Output device changes

    /// Headphones plugged in, a speaker gone and so on. Capture is not tied to a
    /// device and normally rides straight through; it is rebuilt only if it did not,
    /// because rebuilding loses a moment of audio. Runs on the main queue.
    private func outputChanged() {
        outputChanges += 1
        let change = outputChanges
        Log.info("output device changed — still recording")
        if tap.formatIsStale { reconnect() }

        // Look again once the new device has settled; only the last of a burst of
        // notifications follows through.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.outputChanges == change else { return }
            let before = self.capturedFrames.current
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.outputChanges == change else { return }
                if self.tap.formatIsStale || self.capturedFrames.current == before { self.reconnect() }
            }
        }
    }

    private func reconnect() {
        guard !stopping else { return }
        do {
            try tap.reconnect()
            needsReconnect = false
            Log.debug("reconnected to the source's audio")
        } catch {
            // Expected for a moment while no output exists; the timer retries.
            if !needsReconnect { Log.warn("lost the source's audio, retrying: \(error)") }
            needsReconnect = true
        }
    }

    // MARK: - Writer thread

    private func startWriterThread() {
        let thread = Thread { [self] in
            var detector = GapDetector(settings: options.detector, sampleRate: sampleRate, channels: tape.channels)
            var scratch = [Float](repeating: 0, count: 1 << 16)
            var lastData = Date()
            var events: [GapDetector.Event] = []

            func publish() {
                let soundFrames = detector.openClipSoundFrames
                let inClip = detector.isInClip
                let heard = detector.heardSound
                snapshot.withLock {
                    $0.heardSound = heard
                    $0.inClip = inClip
                    $0.soundFrames = soundFrames
                }
                if !events.isEmpty {
                    let batch = events
                    events.removeAll(keepingCapacity: true)
                    control.async { self.handle(batch) }
                }
            }

            while true {
                let running = keepWriting.isSet
                let consumed = ring.read(into: &scratch) { slice in
                    do { try tape.append(slice) } catch { Log.error("\(error)") }
                    events += detector.process(slice)
                }
                if consumed > 0 {
                    lastData = Date()
                } else if detector.isInClip,
                    Date().timeIntervalSince(lastData) > options.detector.gapSeconds
                {
                    // The tap stops delivering when nothing plays: no frames, so
                    // no silent frames either. Treat the stall as the gap.
                    events += detector.sourceStalled()
                }
                publish()
                if consumed == 0 {
                    if !running { break }
                    usleep(5000)
                }
            }
            events += detector.finish()
            publish()
            writerDone.signal()
        }
        thread.name = "io.ckb.bootlegger.tape-writer"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    // MARK: - Events (control queue)

    private func handle(_ events: [GapDetector.Event]) {
        for event in events {
            switch event {
            case let .soundStarted(frame):
                openClipStart = frame
                if options.verbose { Log.debug("sound at \(TimeText.format(Double(frame) / sampleRate))") }
            case let .soundEnded(frame):
                snapshot.withLock { $0.gap = true }
                if options.verbose { Log.debug("gap at \(TimeText.format(Double(frame) / sampleRate))") }
            case let .clipClosed(clip):
                openClipStart = nil
                snapshot.withLock { $0.gap = false }
                clipsClosed += 1
                save(clip, number: clipsClosed)
            }
        }
    }

    private func save(_ clip: GapDetector.Clip, number: Int) {
        let session = self.session
        let tape = self.tape
        let rate = sampleRate
        let label = expectedLabel(for: number, recordedSeconds: Double(clip.soundFrames) / rate)

        pendingWork.enter()
        work.async { [weak self] in
            defer { self?.pendingWork.leave() }
            let name = String(format: "%03d", number)
            let partial = session.clipsDirectory.appendingPathComponent("\(name).partial.m4a")
            let final = session.clipsDirectory.appendingPathComponent("\(name).m4a")
            do {
                try SongEncoder(lossless: true).write(
                    SongAudio(ranges: [clip.start..<clip.end]), from: tape, metadata: TrackMetadata(), to: partial)
                try FileManager.default.moveItem(at: partial, to: final)
                try session.add(Session.Clip(
                    number: number, file: "clips/\(name).m4a", startFrame: clip.start,
                    soundFrames: clip.soundFrames, storedFrames: clip.end - clip.start,
                    quietRuns: clip.quietRuns.map { [$0.lowerBound - clip.start, $0.upperBound - clip.start] }))
                Log.saved("clip \(number)  [\(TimeText.format(Double(clip.soundFrames) / rate))]\(label)")
            } catch {
                Log.error("could not save clip \(number): \(error)")
            }
            do { try tape.compact(discardingBefore: clip.end) } catch {
                Log.error("scratch compaction failed: \(error)")
            }
        }
    }

    private func expectedLabel(for number: Int, recordedSeconds: Double) -> String {
        guard let album = options.album, number <= album.tracks.count else { return "" }
        let track = album.tracks[number - 1]
        let length = track.length.map { " (listed \(TimeText.format($0)))" } ?? ""
        return "  → probably track \(number): \(track.title)\(length)"
    }

    // MARK: - Status, warnings, idle housekeeping (control queue)

    private func tick() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsReconnect else { return }
            self.reconnect()
        }
        let state = snapshot.withLock { $0 }
        let captured = capturedFrames.current
        let elapsed = Date().timeIntervalSince(startTime)

        if !state.heardSound, elapsed >= Self.silenceWarningSeconds {
            if captured == 0, !noAudioWarned {
                noAudioWarned = true
                Log.warn(
                    "no audio has arrived from \(options.source.displayName) yet. macOS starts the "
                        + "capture once the app makes sound, so start playback. If it is already playing, "
                        + "run bootlegger --list-sources to see which process is making the sound.")
            } else if captured > 0, !silenceWarned {
                silenceWarned = true
                Log.warn(
                    "only silence is arriving from \(options.source.displayName). Either nothing is "
                        + "playing, or macOS is not letting bootlegger hear it: allow your terminal app under "
                        + "System Settings ▸ Privacy & Security ▸ Screen & System Audio Recording ▸ "
                        + "System Audio Recording Only, then restart bootlegger. Also check with "
                        + "--list-sources that the sound comes from the process you chose.")
            }
        }
        if state.heardSound { silenceWarned = false }

        Log.setStatus(statusText(state))

        // Free scratch audio no clip will need: the tap delivers silence while idle.
        if openClipStart == nil {
            let before = captured - Int64(Self.idleLookbackSeconds * sampleRate)
            let tape = self.tape
            work.async {
                if before - tape.baseFrame > Int64(Self.idleLookbackSeconds * tape.sampleRate) {
                    try? tape.compact(discardingBefore: before)
                }
            }
        }
    }

    private func statusText(_ state: Snapshot) -> String {
        guard state.heardSound else {
            return "waiting for sound from \(options.source.displayName)…"
        }
        let number = clipsClosed + 1
        let elapsed = TimeText.format(Double(state.soundFrames) / sampleRate)
        guard state.inClip else {
            return "\(clipsClosed) clip(s) saved — waiting for the next sound…"
        }
        let suffix = state.gap ? " (silence)" : ""
        if let album = options.album {
            guard number <= album.tracks.count else {
                return "Clip \(number), \(elapsed) — more clips than the album has tracks\(suffix)"
            }
            let track = album.tracks[number - 1]
            let length = track.length.map { " / " + TimeText.format($0) } ?? ""
            return "Track \(number) of \(album.tracks.count): \(track.title), \(elapsed)\(length)\(suffix)"
        }
        return "Clip \(number), \(elapsed)\(suffix)"
    }
}
