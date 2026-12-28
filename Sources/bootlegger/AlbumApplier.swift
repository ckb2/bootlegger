import Foundation

/// Matches a session's clips to an album file and writes the tagged tracks.
///
/// Used when a recording ends and by `bootlegger apply`. Reads clips, never
/// changes them, and never overwrites a file: a second run writes a new folder.
struct AlbumApplier {
    var session: Session
    var album: AlbumFile
    /// Where the album file came from, for the commands it prints.
    var albumPath: String?
    var edits: [TrackMatcher.Edit] = []
    var outputRoot: URL
    var groupIntoFolders = true
    var bitRate = 256_000
    var tolerance = 3.0
    /// Tag a pairing that needs confirmation without asking (`--yes`).
    var assumeYes = false

    enum Result: Equatable {
        case tagged(folder: URL, count: Int)
        case waitingForConfirmation
        case mismatch
    }

    private var settings: TrackMatcher.Settings {
        TrackMatcher.Settings(sampleRate: session.record.sampleRate, tolerance: tolerance)
    }

    @discardableResult
    func run() throws -> Result {
        if !session.unlistedFiles.isEmpty {
            Log.warn(
                "ignoring \(session.unlistedFiles.joined(separator: ", ")) in \(session.clipsDirectory.path): "
                    + "not finished when recording stopped")
        }
        if session.record.finished == nil {
            Log.info("this session was interrupted; using the \(session.record.clips.count) clip(s) it saved")
        }

        let outcome = try TrackMatcher.match(
            clips: session.matcherClips, album: album, edits: edits, settings: settings,
            refineSplit: { clip, seconds in (try? quietestPoint(clip: clip, near: seconds)) ?? seconds })

        switch outcome {
        case let .matched(plan):
            Log.info("the recording matches the album:")
            Log.plain(describe(plan))
            return try export(plan)

        case let .needsConfirmation(plan):
            Log.info("\(session.record.clips.count) clip(s) for \(album.tracks.count) track(s), but not every track has a length to check against:")
            Log.plain(describe(plan))
            if assumeYes { return try export(plan) }
            guard Prompt.isInteractive else {
                Log.warn("nothing was tagged. Listen to the clips, then confirm with:")
                Log.plain("  " + command(extra: edits.map(\.description) + ["--yes"]))
                return .waitingForConfirmation
            }
            guard Prompt.confirm("Tag the clips as shown?", default: false) else {
                Log.info("nothing was tagged. To do it later, run:")
                Log.plain("  " + command(extra: edits.map(\.description)))
                return .waitingForConfirmation
            }
            return try export(plan)

        case let .mismatch(report):
            Log.warn("the recording does not match the album file")
            Log.plain(TrackMatcher.render(
                report, session: session.url.path, albumPath: albumPathForCommand, existingEdits: edits))
            return .mismatch
        }
    }

    /// The album file argument for printed commands: omitted when it is the
    /// session's own copy, which `apply` uses by default.
    private var albumPathForCommand: String? {
        guard let albumPath, albumPath != session.albumURL?.path else { return nil }
        return albumPath
    }

    private func command(extra: [String]) -> String {
        (["bootlegger apply", TrackMatcher.shellQuoted(session.url.path)]
            + (albumPathForCommand.map { ["--album", TrackMatcher.shellQuoted($0)] } ?? []) + extra)
            .joined(separator: " ")
    }

    // MARK: - Showing a plan

    func describe(_ plan: TrackMatcher.Plan) -> String {
        let rate = session.record.sampleRate
        var lines = ["  track  clip(s)  recorded  listed  title"]
        for track in plan.tracks {
            let info = album.tracks[track.track]
            let clips = Array(NSOrderedSet(array: track.slices.map(\.clip))).compactMap { $0 as? Int }
            var clipText = clips.map(String.init).joined(separator: "+")
            if let first = track.slices.first, first.range.lowerBound > 0 {
                clipText += " (from \(TimeText.format(Double(first.range.lowerBound) / rate)))"
            }
            let recorded = TimeText.format(Double(track.recordedFrames) / rate)
            let listed = info.length.map { TimeText.format($0) } ?? "?"
            lines.append(
                String(track.track + 1).leftPadded(to: 7) + "  " + clipText.padding(toLength: 7, withPad: " ", startingAt: 0)
                    + recorded.leftPadded(to: 10) + listed.leftPadded(to: 8) + "  " + info.title)
        }
        for extra in plan.extras {
            let length = TimeText.format(Double(extra.range.count) / rate)
            lines.append("  clip \(extra.clip) (\(length) at \(TimeText.format(Double(extra.range.lowerBound) / rate))) matches no track: kept in the session, not tagged")
        }
        if let tail = plan.unlistedTail {
            let length = TimeText.format(Double(tail.range.count) / rate)
            lines.append("  clip \(tail.clip) (\(length)) looks like the start of a song not on the list: kept in the session, not tagged")
        }
        if plan.quietCuts > 0 {
            lines.append("  \(plan.quietCuts) cut(s) were placed at a short silence inside a clip, where the lengths say a song ends.")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Writing

    private func export(_ plan: TrackMatcher.Plan) throws -> Result {
        let folder = Self.albumFolder(root: outputRoot, album: album, groupIntoFolders: groupIntoFolders)
        let library = Library(root: folder, groupIntoFolders: false)
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("bootlegger-apply-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }

        for track in plan.tracks {
            let metadata = album.metadata(forTrack: track.track)
            let tape = try ScratchTape(
                directory: scratch, channels: session.record.channels, sampleRate: session.record.sampleRate)
            var ranges: [Range<Int64>] = []
            var decoded: [Int: Int64] = [:]
            for slice in track.slices {
                let base: Int64
                if let known = decoded[slice.clip] {
                    base = known
                } else {
                    base = try ClipDecoder.decode(clipURL(slice.clip), into: tape)
                    decoded[slice.clip] = base
                }
                ranges.append((base + slice.range.lowerBound)..<min(base + slice.range.upperBound, tape.framesWritten))
            }
            let destination = library.destination(for: metadata)
            try SongEncoder(bitRate: bitRate).write(
                SongAudio(ranges: ranges.filter { !$0.isEmpty }), from: tape, metadata: metadata, to: destination)
            Log.saved("\(destination.lastPathComponent)")
        }
        Log.info("tagged \(plan.tracks.count) track(s) in \(folder.path)")
        return .tagged(folder: folder, count: plan.tracks.count)
    }

    private func clipURL(_ number: Int) throws -> URL {
        guard let clip = session.record.clips.first(where: { $0.number == number }) else {
            throw BootleggerError.invalidArgument("the session has no clip \(number)")
        }
        let url = session.url.appendingPathComponent(clip.file)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw BootleggerError.invalidArgument("clip \(number) is missing: \(url.path)")
        }
        return url
    }

    /// `Artist/Album`, or a numbered sibling if that folder already holds
    /// tracks, so re-applying never overwrites an earlier result.
    static func albumFolder(root: URL, album: AlbumFile, groupIntoFolders: Bool) -> URL {
        guard groupIntoFolders else { return root }
        let artistFolder = root.appendingPathComponent(Library.sanitize(album.artist, fallback: "Unknown Artist"))
        let name = Library.sanitize(album.album, fallback: "Unknown Album")
        var folder = artistFolder.appendingPathComponent(name)
        var index = 2
        while let contents = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
            contents.contains(where: { $0.lowercased().hasSuffix(".m4a") })
        {
            folder = artistFolder.appendingPathComponent("\(name) (\(index))")
            index += 1
        }
        return folder
    }

    /// Where, within five seconds of `seconds`, a clip is quietest: the best
    /// guess for where two songs that ran together meet.
    func quietestPoint(clip: Int, near seconds: Double) throws -> Double {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("bootlegger-split-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let tape = try ScratchTape(
            directory: scratch, channels: session.record.channels, sampleRate: session.record.sampleRate)
        try ClipDecoder.decode(clipURL(clip), into: tape)
        return Self.quietestPoint(in: tape, near: seconds)
    }

    static func quietestPoint(in tape: ScratchTape, near seconds: Double, radius: Double = 5, window: Double = 0.05)
        -> Double
    {
        let rate = tape.sampleRate
        let lower = max(tape.baseFrame, Int64((seconds - radius) * rate))
        let upper = min(tape.framesWritten, Int64((seconds + radius) * rate))
        let step = max(1, Int64(window * rate))
        guard upper - lower > step, let samples = try? tape.read(frames: lower..<upper) else { return seconds }
        var best = (energy: Float.infinity, frame: Int64(seconds * rate))
        var start: Int64 = 0
        while start + step <= upper - lower {
            var sum: Float = 0
            for index in Int(start) * tape.channels..<Int(start + step) * tape.channels {
                sum += samples[index] * samples[index]
            }
            // Ties go to the window nearest the listed length.
            let frame = lower + start + step / 2
            if sum < best.energy
                || (sum == best.energy && abs(frame - Int64(seconds * rate)) < abs(best.frame - Int64(seconds * rate)))
            {
                best = (sum, frame)
            }
            start += step
        }
        return (Double(best.frame) / rate).rounded()
    }
}
