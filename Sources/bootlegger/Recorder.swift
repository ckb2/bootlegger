import AVFoundation
import Foundation
import Synchronization

/// Drives the whole pipeline: tap → ring buffer → scratch tape → tagged file.
///
/// Audio flows continuously onto the tape; songs are carved out of it after the
/// fact, once Music.app has told us where the boundaries were. Decoupling the
/// two is what allows a cut to be placed slightly *before* the moment we learned
/// about it.
final class Recorder: @unchecked Sendable {
    struct Options {
        var outputDirectory: URL
        var scratchDirectory: URL
        var bitRate: Int = 256_000
        /// How far a recording may differ from Music's reported duration before
        /// it is treated as a skipped or seeked track and discarded.
        var toleranceSeconds: Double = 3.0
        var groupIntoFolders: Bool = true
        var playlist: String?
        var keepIncomplete: Bool = false
        var trimSilence: Bool = true
        /// Ask Apple's catalog for track numbers and years Music does not have.
        var lookUpMissingTags: Bool = true
        var verbose: Bool = false
    }

    /// A song being recorded right now.
    private struct PendingSong: Sendable {
        var metadata: TrackMetadata
        /// Raw, position-derived frame where the track began. Refined at finalize.
        var startAnchor: Int64
        /// Stretches where playback was paused, spliced out of the result.
        var pauses: [Range<Int64>] = []
        var pauseStart: Int64?
        var sawSeek = false
        /// The output device changed while this was playing.
        var outputChanged = false
    }

    private let options: Options
    private let tap: ProcessTap
    private let ring: RingBuffer
    private let tape: ScratchTape
    private let music: MusicClient
    private let library: Library
    private let silence = SilenceFinder()

    /// How far into a track its first event may arrive and still count as having
    /// been heard from the start. Allows for late notifications.
    static let lateStartLimitSeconds = 2.0
    /// How far past its listed length a song may run and still be kept. Apple's
    /// listed lengths are sometimes several seconds short of the real stream, and
    /// a recording that runs long has not been cut off.
    static let overrunAllowanceSeconds = 15.0
    /// Recent audio kept while no song is pending: more than enough to reach back
    /// to the start of a track whose notification arrives late.
    static let idleLookbackSeconds = 10.0

    /// Frames accepted into the ring, and so bound for the tape. The recorder's
    /// master clock. Dropped frames are not counted, which keeps this and the
    /// tape's own frame numbers in step.
    private let capturedFrames = AtomicCounter()
    private let shouldDrain = AtomicFlag(true)

    private var monitor: MusicEventMonitor?
    private var pending: PendingSong?
    private var writerThread: Thread?
    private var watchdog: DispatchSourceTimer?
    private var lastSeenFrame: Int64 = 0
    private var stalls = StallDetector()
    private var outputChanges = 0
    private var needsReconnect = false
    private var skippedTrack: TrackMetadata.Identity?
    private var holePunchFailed = false

    /// Encoding and compaction are serialised here so a compaction never runs
    /// while a song is still being read off the tape.
    private let workQueue = DispatchQueue(label: "io.ckb.bootlegger.encode", qos: .utility)
    private let pendingWork = DispatchGroup()

    private let savedCount = AtomicCounter()
    private let discardedCount = AtomicCounter()

    init(options: Options) throws {
        self.options = options
        self.music = try MusicClient()
        self.library = Library(
            root: options.outputDirectory, groupIntoFolders: options.groupIntoFolders,
            playlist: options.playlist)
        self.tap = ProcessTap(configuration: .init(bundleIdentifier: MusicClient.bundleIdentifier))

        try tap.prepare()
        let format = tap.format!
        self.ring = RingBuffer(
            capacityFrames: Int(format.sampleRate * 8), channels: Int(format.channelCount))
        self.tape = try ScratchTape(
            directory: options.scratchDirectory,
            channels: Int(format.channelCount),
            sampleRate: format.sampleRate)
    }

    var sampleRate: Double { tape.sampleRate }

    // MARK: - Running

    func start() throws {
        startWriterThread()

        let channels = Int(tap.format.channelCount)
        try tap.start { [ring, capturedFrames] samples, frames in
            // Realtime thread: copy into the ring and leave. No allocation, no I/O.
            if ring.write(samples, count: frames * channels) { capturedFrames.add(Int64(frames)) }
        }
        tap.onOutputChange = { [weak self] in self?.outputChanged() }

        let monitor = MusicEventMonitor(
            music: music,
            currentFrame: { [capturedFrames] in capturedFrames.current },
            handler: { [weak self] event in self?.handle(event) })
        monitor.start()
        self.monitor = monitor

        startWatchdog()

        // Music may already be mid-song when we attach; pick it up rather than
        // waiting for the next track change.
        adoptCurrentTrack()
    }

    /// Reacts to headphones being plugged in, a speaker disconnecting and so on.
    ///
    /// Capture is not tied to any device and normally rides straight through. It is
    /// rebuilt only if it did not, because rebuilding loses a moment of audio.
    private func outputChanged() {
        outputChanges += 1
        let change = outputChanges
        if pending != nil, pending?.outputChanged == false {
            pending?.outputChanged = true
            Log.info("output device changed — still recording")
        }
        if tap.formatIsStale { reconnect() }

        // Look again once the new device has settled. Several notifications arrive
        // per change, so only the last one follows through.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.outputChanges == change else { return }
            let before = self.capturedFrames.current
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.outputChanges == change else { return }
                if self.tap.formatIsStale || self.capturedFrames.current == before {
                    self.reconnect()
                }
            }
        }
    }

    private func reconnect() {
        guard monitor != nil else { return }  // Stopping.
        do {
            try tap.reconnect()
            needsReconnect = false
            Log.debug("reconnected to Music's audio")
        } catch {
            // Expected for a moment while no output exists; the watchdog retries.
            if !needsReconnect { Log.warn("lost Music's audio, retrying: \(error)") }
            needsReconnect = true
        }
    }

    /// Reconnects if audio stops arriving while Music says it is playing. Silently
    /// recording nothing would be far worse than saying so.
    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 3, repeating: 3)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.reclaimScratch()
            if self.needsReconnect { self.reconnect() }
            let frame = self.capturedFrames.current
            let isStalled = frame == self.lastSeenFrame && self.music.playerState() == .playing
            let isFlowing = frame != self.lastSeenFrame
            self.lastSeenFrame = frame

            switch self.stalls.update(isStalled: isStalled, isFlowing: isFlowing) {
            case .stalled:
                Log.warn(
                    "Music is playing but no audio is reaching bootlegger — reconnecting. "
                        + "If it does not recover, restart bootlegger.")
                self.reconnect()
            case .recovered:
                Log.info("audio is flowing again")
            case nil:
                break
            }
        }
        timer.resume()
        watchdog = timer
    }

    /// Frees scratch audio no song will need. Finishing a song compacts the tape,
    /// but the tap keeps delivering silence while Music is idle or paused, and
    /// without this that would pile up until the next song ends.
    private func reclaimScratch() {
        let tape = self.tape
        let recent = capturedFrames.current - Int64(Self.idleLookbackSeconds * sampleRate)

        guard let song = pending else {
            // Queued behind any song still being encoded, so it cannot cut one short.
            workQueue.async { [weak self] in
                let slack = Int64(Self.idleLookbackSeconds * tape.sampleRate)
                if recent - tape.baseFrame > slack { self?.compact(before: recent) }
            }
            return
        }
        guard let pauseStart = song.pauseStart, recent > pauseStart, !holePunchFailed else { return }
        do { try tape.punchHole(in: pauseStart..<recent) } catch {
            holePunchFailed = true
            Log.warn("scratch space will grow while paused: \(error)")
        }
    }

    /// Finishes the song in progress, flushes the encode queue and tears down.
    func stop() {
        watchdog?.cancel()
        watchdog = nil
        tap.onOutputChange = nil
        outputChanges += 1
        monitor?.stop()
        monitor = nil

        let endFrame = capturedFrames.current
        if pending != nil { finishPending(endingAt: endFrame, reason: "stopped") }

        // Let the writer thread drain what the IOProc already handed over.
        drainRemaining(upTo: endFrame)
        shouldDrain.set(false)

        pendingWork.wait()
        try? tap.stop()

        let dropped = ring.droppedSamples
        if dropped > 0 {
            Log.warn("dropped \(dropped) samples — the disk could not keep up")
        }
        let saved = savedCount.current
        let discarded = discardedCount.current
        Log.info("saved \(saved) song(s), discarded \(discarded)")
    }

    // MARK: - Event handling

    private func handle(_ event: PlayerEvent) {
        if options.verbose {
            Log.debug(
                "event \(event.state.rawValue) “\(event.metadata.title)” "
                    + "at \(String(format: "%.2f", event.position))s "
                    + "(frame \(event.frame))")
        }
        switch event.state {
        case .playing:
            // While a stream loads, Music announces a blank track before the real one.
            guard !event.metadata.isEmpty else { return }
            handlePlaying(event)
        case .paused:
            handlePaused(event)
        case .stopped:
            if pending != nil { finishPending(endingAt: event.frame, reason: "playback stopped") }
        }
    }

    private func handlePlaying(_ event: PlayerEvent) {
        let anchor = event.trackStartFrame(sampleRate: sampleRate)

        guard var song = pending else {
            // Nothing pending and already well into the track: its start was never
            // captured (bootlegger attached mid-song and it was then paused and
            // resumed, say). The anchor would point at audio that is not this song.
            guard Self.heardFromStart(position: event.position) else {
                if skippedTrack != event.metadata.identity {
                    skippedTrack = event.metadata.identity
                    Log.info(
                        "“\(event.metadata.title)” is already \(Self.format(event.position)) in — "
                            + "waiting for the next track")
                }
                return
            }
            begin(event.metadata, at: anchor)
            return
        }

        if song.metadata.identity == event.metadata.identity {
            if let pauseStart = song.pauseStart {
                // Resuming: the silent stretch while paused is spliced out.
                song.pauses.append(pauseStart..<event.frame)
                song.pauseStart = nil
                pending = song
                if options.verbose {
                    Log.debug("resumed after \(Self.format(Double(event.frame - pauseStart) / sampleRate))")
                }
                return
            }

            // The same song, announced again. Where it now claims to have begun
            // says which of three things happened.
            let drift = anchor - song.startAnchor
            let jitter = Int64(sampleRate * 2)
            let fullPlay = Int64((song.metadata.duration - options.toleranceSeconds) * sampleRate)

            if song.metadata.duration > 0, drift >= fullPlay {
                // A whole track's worth of audio separates the two starts: the
                // song ended and is playing again (repeat-one, or a scrub back
                // from the very end). Close the finished take and open a new one.
                finishPending(endingAt: anchor, reason: "track repeated")
                begin(event.metadata, at: anchor)
            } else if abs(drift) > jitter {
                // The listener scrubbed part way through.
                song.sawSeek = true
                pending = song
                if options.verbose { Log.debug("seek detected in “\(song.metadata.title)”") }
            }
            // Otherwise it is one of Music's redundant announcements: ignore it.
            return
        }

        // A genuinely different song: close the old one at this boundary.
        finishPending(endingAt: anchor, reason: "track changed")
        begin(event.metadata, at: anchor)
    }

    private func handlePaused(_ event: PlayerEvent) {
        guard var song = pending, song.pauseStart == nil else { return }
        song.pauseStart = event.frame
        pending = song
        if options.verbose { Log.debug("paused") }
    }

    /// Picks up a song that was already playing when bootlegger attached.
    ///
    /// Only worth doing if playback has barely started; joining halfway through
    /// would produce a partial recording that the completeness check throws away
    /// anyway.
    private func adoptCurrentTrack() {
        // Only worth adopting a track that is actually playing. Attaching to a
        // paused one records nothing but produces a phantom song that has to be
        // thrown away when playback really starts.
        guard music.playerState() == .playing else { return }
        guard let position = try? music.playerPosition(),
            let track = music.currentTrack(), !track.isEmpty
        else { return }

        let joinLimit = silence.searchRadiusSeconds
        guard position <= joinLimit else {
            skippedTrack = track.identity
            Log.info(
                "“\(track.title)” is already \(Self.format(position)) in — "
                    + "waiting for the next track")
            return
        }
        let anchor = capturedFrames.current - Int64(position * sampleRate)
        begin(track, at: max(0, anchor))
    }

    private func begin(_ metadata: TrackMetadata, at anchor: Int64) {
        var metadata = metadata
        // The notification omits album artist, track/disc numbers and year.
        // Fetching them costs ~150 ms, but the boundary is already pinned by
        // then, so the delay costs nothing in accuracy.
        if let details = music.currentTrack(), details.identity == metadata.identity {
            metadata.albumArtist = details.albumArtist
            metadata.year = details.year
            metadata.trackNumber = details.trackNumber
            metadata.trackCount = details.trackCount
            metadata.discNumber = details.discNumber
            metadata.discCount = details.discCount
            metadata.persistentID = details.persistentID
            if metadata.composer.isEmpty { metadata.composer = details.composer }
            if metadata.genre.isEmpty { metadata.genre = details.genre }
            // Apple Events report the exact length; the notification rounds to a
            // whole second, which is too coarse for the completeness check.
            if details.duration > 0 { metadata.duration = details.duration }
        }
        metadata.artwork = music.artwork()

        skippedTrack = nil
        pending = PendingSong(metadata: metadata, startAnchor: anchor)
        Log.info("recording “\(metadata.title)” — \(metadata.artist)")
    }

    // MARK: - Finalising

    private func finishPending(endingAt endAnchor: Int64, reason: String) {
        guard var song = pending else { return }
        pending = nil

        // If we were paused when this happened, close the open pause.
        if let pauseStart = song.pauseStart {
            song.pauses.append(pauseStart..<endAnchor)
            song.pauseStart = nil
        }

        let finished = song
        let options = self.options
        let tape = self.tape
        let silence = self.silence
        let library = self.library

        pendingWork.enter()
        workQueue.async { [weak self] in
            defer { self?.pendingWork.leave() }
            guard let self else { return }

            // The refinement window reaches past the boundary, so wait for the
            // tape to actually contain that audio before looking at it — but
            // never past what the tap has captured, or shutting down would stall
            // for the full timeout waiting on frames that will never arrive.
            let radius = Int64(silence.searchRadiusSeconds * tape.sampleRate)
            self.waitForTape(upTo: min(endAnchor + radius, self.capturedFrames.current))

            guard
                let span = Self.span(
                    from: finished.startAnchor, to: endAnchor, silence: silence, tape: tape)
            else {
                Log.warn("“\(finished.metadata.title)” had no audio — skipped")
                self.countDiscard()
                self.compact(before: endAnchor - radius)
                return
            }

            var audio = SongAudio(ranges: Self.subtract(finished.pauses, from: span))
            let recorded = Double(audio.rawFrameCount) / tape.sampleRate
            let expected = finished.metadata.duration

            if let problem = Self.completenessProblem(
                recorded: recorded, expected: expected, sawSeek: finished.sawSeek,
                tolerance: options.toleranceSeconds)
            {
                if options.keepIncomplete {
                    Log.warn("“\(finished.metadata.title)”: \(problem) — keeping anyway")
                } else {
                    Log.warn("“\(finished.metadata.title)”: \(problem) — discarded")
                    self.countDiscard()
                    self.compact(before: endAnchor - radius)
                    return
                }
            }

            if expected > 0, recorded - expected > options.toleranceSeconds {
                Log.info(
                    "“\(finished.metadata.title)” ran \(Self.format(recorded)), listed as "
                        + "\(Self.format(expected)) — keeping it, but worth a listen")
            }

            if options.trimSilence {
                let trim = silence.edgeTrim(of: audio.ranges, tape: tape)
                audio.leadTrim = trim.lead
                audio.tailTrim = trim.tail
            }

            let metadata = Self.fillGaps(
                in: library.numbered(finished.metadata), lookUp: options.lookUpMissingTags)
            let destination = library.destination(for: metadata)
            do {
                try SongEncoder(bitRate: options.bitRate)
                    .write(audio, from: tape, metadata: metadata, to: destination)
                let length = Double(audio.frameCount) / tape.sampleRate
                Log.saved(
                    "\(destination.lastPathComponent)  [\(Self.format(length))]  (\(reason))")
                if finished.outputChanged {
                    Log.warn(
                        "the output device changed during “\(metadata.title)” — "
                            + "it may have a skip, so give it a listen")
                }
                self.countSave()
            } catch {
                Log.error("could not write “\(finished.metadata.title)”: \(error)")
                self.countDiscard()
            }

            self.compact(before: endAnchor - radius)
        }
    }

    /// Completes the tags from the catalog where Music left them out. The song is
    /// saved either way; a failed lookup only costs it the missing tags.
    private static func fillGaps(in track: TrackMetadata, lookUp: Bool) -> TrackMetadata {
        var result = track
        if lookUp, CatalogLookup.isNeeded(for: track) {
            result = CatalogLookup().complete(track) ?? track
        }
        if result.trackNumber == 0 {
            Log.warn("no track number found for “\(track.title)” — saving without one")
        }
        return result
    }

    /// Whether a track first heard of at `position` was captured from its beginning.
    static func heardFromStart(position: TimeInterval) -> Bool {
        position <= lateStartLimitSeconds
    }

    /// The stretch of tape a song occupies, or `nil` if there is none.
    ///
    /// Limited to audio the tape really holds. Anything outside reads back as
    /// silence, and counting it would let a partial recording pass as complete.
    static func span(
        from startAnchor: Int64, to endAnchor: Int64, silence: SilenceFinder, tape: ScratchTape
    ) -> Range<Int64>? {
        let start = max(
            tape.baseFrame, silence.refine(boundary: startAnchor, in: tape).startOfNext)
        let end = min(
            tape.framesWritten, silence.refine(boundary: endAnchor, in: tape).endOfPrevious)
        return end > start ? start..<end : nil
    }

    /// Why a recording should not be kept, or `nil` if it looks complete.
    static func completenessProblem(
        recorded: Double, expected: Double, sawSeek: Bool, tolerance: Double
    ) -> String? {
        guard expected > 0 else { return nil }
        if sawSeek { return "playback was scrubbed" }
        let difference = recorded - expected
        if difference >= -tolerance, difference <= max(tolerance, overrunAllowanceSeconds) {
            return nil
        }
        return difference < 0
            ? "only \(format(recorded)) of \(format(expected)) captured"
            : "captured \(format(recorded)) but the track is \(format(expected))"
    }

    /// Removes the paused stretches from a song's span.
    static func subtract(_ pauses: [Range<Int64>], from span: Range<Int64>) -> [Range<Int64>] {
        var result = [span]
        for pause in pauses.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            var next: [Range<Int64>] = []
            for range in result {
                if pause.upperBound <= range.lowerBound || pause.lowerBound >= range.upperBound {
                    next.append(range)
                    continue
                }
                if pause.lowerBound > range.lowerBound {
                    next.append(range.lowerBound..<pause.lowerBound)
                }
                if pause.upperBound < range.upperBound {
                    next.append(pause.upperBound..<range.upperBound)
                }
            }
            result = next
        }
        return result.filter { !$0.isEmpty }
    }

    // MARK: - Plumbing

    private func startWriterThread() {
        let thread = Thread { [ring, tape, shouldDrain] in
            var scratch = [Float](repeating: 0, count: 1 << 16)
            while shouldDrain.isSet {
                let consumed = ring.read(into: &scratch) { slice in
                    do { try tape.append(slice) } catch { Log.error("\(error)") }
                }
                if consumed == 0 { usleep(5000) }
            }
        }
        thread.name = "io.ckb.bootlegger.tape-writer"
        thread.qualityOfService = .userInitiated
        thread.start()
        writerThread = thread
    }

    private func drainRemaining(upTo frame: Int64) {
        let deadline = Date().addingTimeInterval(5)
        while tape.framesWritten < frame, Date() < deadline { usleep(5000) }
    }

    private func waitForTape(upTo frame: Int64) {
        let deadline = Date().addingTimeInterval(2)
        while tape.framesWritten < frame, Date() < deadline { usleep(5000) }
    }

    private func compact(before frame: Int64) {
        do { try tape.compact(discardingBefore: max(0, frame)) } catch {
            Log.error("scratch compaction failed: \(error)")
        }
    }

    private func countSave() { savedCount.add(1) }
    private func countDiscard() { discardedCount.add(1) }

    static func format(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
