import AudioToolbox
import Foundation
import Testing

@testable import bootlegger

private let rate = 48_000.0

private func temporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("bootlegger-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Stereo sine at `level`, or silence at level 0.
private func tone(_ seconds: Double, level: Float, frequency: Double = 440) -> [Float] {
    let frames = Int(seconds * rate)
    var samples = [Float](repeating: 0, count: frames * 2)
    guard level > 0 else { return samples }
    for frame in 0..<frames {
        let value = level * Float(sin(2 * Double.pi * frequency * Double(frame) / rate))
        samples[frame * 2] = value
        samples[frame * 2 + 1] = value
    }
    return samples
}

/// Writes a fake session whose clips are the given (sound, trailing silence) pairs.
private func makeSession(in root: URL, clips: [(Double, Double)], album: AlbumFile?) throws -> Session {
    let session = try Session.create(
        in: root,
        record: .init(
            source: "test", sourceName: "Test", bundleIDs: ["com.example.test"], sampleRate: rate, channels: 2,
            gapSeconds: 1.5, started: Date()))
    if let album { try session.adopt(album: album) }
    let tape = try ScratchTape(directory: root.appendingPathComponent("scratch"), channels: 2, sampleRate: rate)
    var start: Int64 = 0
    for (index, clip) in clips.enumerated() {
        let begin = tape.framesWritten
        try tape.append(tone(clip.0, level: 0.3, frequency: 220 + 110 * Double(index))[...])
        try tape.append(tone(clip.1, level: 0)[...])
        let name = String(format: "%03d", index + 1)
        let url = session.clipsDirectory.appendingPathComponent("\(name).m4a")
        try SongEncoder(lossless: true).write(
            SongAudio(ranges: [begin..<tape.framesWritten]), from: tape, metadata: TrackMetadata(), to: url)
        let sound = Int64(clip.0 * rate)
        let stored = tape.framesWritten - begin
        try session.add(.init(
            number: index + 1, file: "clips/\(name).m4a", startFrame: start, soundFrames: sound,
            storedFrames: stored, quietRuns: []))
        start += stored
    }
    return session
}

@Suite struct LosslessClipTests {
    @Test func clipsRoundTripAs24BitAppleLossless() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tape = try ScratchTape(directory: root, channels: 2, sampleRate: rate)
        let original = tone(2, level: 0.5)
        try tape.append(original[...])
        let url = root.appendingPathComponent("clip.m4a")
        try SongEncoder(lossless: true).write(
            SongAudio(ranges: [0..<tape.framesWritten]), from: tape, metadata: TrackMetadata(), to: url)

        var file: ExtAudioFileRef?
        #expect(ExtAudioFileOpenURL(url as CFURL, &file) == noErr)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        ExtAudioFileGetProperty(file!, kExtAudioFileProperty_FileDataFormat, &size, &format)
        ExtAudioFileDispose(file!)
        #expect(format.mFormatID == kAudioFormatAppleLossless)
        #expect(format.mFormatFlags == kAppleLosslessFormatFlag_24BitSourceData)

        let back = try ScratchTape(directory: root.appendingPathComponent("back"), channels: 2, sampleRate: rate)
        try ClipDecoder.decode(url, into: back)
        #expect(back.framesWritten == tape.framesWritten)
        let decoded = try back.read(frames: 0..<back.framesWritten)
        let worst = zip(original, decoded).map { abs($0 - $1) }.max() ?? 1
        #expect(worst < 1e-6)  // 24-bit steps are 1.2e-7
    }
}

@Suite struct SessionStoreTests {
    @Test func sessionFileRoundTripsAndListsStrayFiles() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try makeSession(in: root, clips: [(1, 0.5), (1, 0.5)], album: nil)
        try Data().write(to: session.clipsDirectory.appendingPathComponent("003.partial.m4a"))

        let loaded = try Session.load(session.url)
        #expect(loaded.record.clips == session.record.clips)
        #expect(abs(loaded.record.started.timeIntervalSince(session.record.started)) < 1)
        #expect(loaded.record.finished == nil)
        #expect(loaded.unlistedFiles == ["003.partial.m4a"])
        #expect(loaded.matcherClips.map(\.number) == [1, 2])

        try loaded.markFinished()
        #expect(try Session.load(session.url).record.finished != nil)
    }

    @Test func notASessionIsAClearError() {
        #expect(throws: BootleggerError.self) { try Session.load(temporaryDirectory()) }
    }

    @Test func albumAndCoverAreCopiedIn() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let cover = root.appendingPathComponent("art.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0]).write(to: cover)
        var album = AlbumFile(artist: "A", album: "B", cover: cover.path)
        album.tracks = [.init(title: "One", length: 1)]
        let session = try makeSession(in: root.appendingPathComponent("s"), clips: [], album: album)
        let copy = try AlbumFile.load(try #require(session.albumURL))
        #expect(copy.tracks == album.tracks)
        #expect(copy.coverURL?.lastPathComponent == "cover.png")
        #expect(FileManager.default.fileExists(atPath: session.url.appendingPathComponent("cover.png").path))
    }
}

@Suite struct ApplyTests {
    private func album(_ lengths: [Double?]) -> AlbumFile {
        var album = AlbumFile(artist: "Band", album: "Record", year: 2001, genre: "Rock")
        album.tracks = lengths.enumerated().map { .init(title: "Song \($0.offset + 1)", length: $0.element) }
        return album
    }

    @Test func tagsMatchingClipsAndNeverOverwrites() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try makeSession(
            in: root.appendingPathComponent("Sessions"), clips: [(3, 2), (4, 2)], album: album([3, 4]))
        let applier = AlbumApplier(
            session: session, album: try AlbumFile.load(session.albumURL!), albumPath: session.albumURL!.path,
            outputRoot: root)

        guard case let .tagged(folder, count) = try applier.run() else {
            Issue.record("expected tagging")
            return
        }
        #expect(count == 2)
        #expect(folder.path.hasSuffix("Band/Record"))
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(files == ["01 Song 1.m4a", "02 Song 2.m4a"])

        // Applying again writes a new folder and leaves the first one alone.
        guard case let .tagged(second, _) = try applier.run() else {
            Issue.record("expected tagging")
            return
        }
        #expect(second.lastPathComponent == "Record (2)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == files)
        // Clips are untouched.
        #expect(try FileManager.default.contentsOfDirectory(atPath: session.clipsDirectory.path).sorted()
            == ["001.m4a", "002.m4a"])
    }

    @Test func joinedTrackHasBothClips() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try makeSession(in: root.appendingPathComponent("S"), clips: [(2, 2), (3, 2)], album: nil)
        let applier = AlbumApplier(
            session: session, album: album([5]), edits: [.join([1, 2])], outputRoot: root)
        guard case let .tagged(folder, _) = try applier.run() else {
            Issue.record("expected tagging")
            return
        }
        let file = folder.appendingPathComponent("01 Song 1.m4a")
        let info = try ClipDecoder.info(file)
        // AAC adds priming; the pause between the clips is left out.
        #expect(abs(Double(info.frames) / rate - 5) < 0.1)
    }

    @Test func mismatchTagsNothing() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try makeSession(in: root.appendingPathComponent("S"), clips: [(3, 2)], album: nil)
        let applier = AlbumApplier(session: session, album: album([3, 60]), outputRoot: root)
        #expect(try applier.run() == .mismatch)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Band").path))
    }

    @Test func withoutATerminalUnconfirmedPairingsWait() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try makeSession(in: root.appendingPathComponent("S"), clips: [(3, 2)], album: nil)
        let applier = AlbumApplier(session: session, album: album([nil]), outputRoot: root)
        #expect(try applier.run() == .waitingForConfirmation)
        var confirmed = applier
        confirmed.assumeYes = true
        guard case .tagged = try confirmed.run() else {
            Issue.record("--yes should tag")
            return
        }
    }

    @Test func quietestPointFindsTheJoin() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tape = try ScratchTape(directory: root, channels: 2, sampleRate: rate)
        try tape.append(tone(10, level: 0.5)[...])
        try tape.append(tone(0.2, level: 0.01)[...])
        try tape.append(tone(10, level: 0.5)[...])
        let point = AlbumApplier.quietestPoint(in: tape, near: 8)
        #expect(point == 10)
    }
}

@Suite struct CompactionTests {
    @Test func appendsDuringCompactionAreKept() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tape = try ScratchTape(directory: root, channels: 1, sampleRate: rate)
        // Each sample holds its own frame number, so any loss or shift shows.
        func block(_ start: Int, _ count: Int) -> ArraySlice<Float> {
            (start..<(start + count)).map(Float.init)[...]
        }
        try tape.append(block(0, 2_000_000))

        let writer = Thread {
            var next = 2_000_000
            for _ in 0..<200 {
                try! tape.append(block(next, 1000))
                next += 1000
            }
        }
        writer.start()
        try tape.compact(discardingBefore: 1_000_000)
        while tape.framesWritten < 2_200_000 { usleep(1000) }

        #expect(tape.baseFrame == 1_000_000)
        let samples = try tape.read(frames: 1_000_000..<2_200_000)
        let wrong = samples.enumerated().first { Float(1_000_000 + $0.offset) != $0.element }
        #expect(wrong == nil)
    }
}

@Suite struct OptionTests {
    @Test func sourcesResolve() throws {
        #expect(try AudioSource.resolve("Chrome").bundleID == "com.google.Chrome")
        #expect(try AudioSource.resolve("com.spotify.client").bundleID == "com.spotify.client")
        #expect(try AudioSource.resolve("com.apple.Music").isMusic)
        #expect(throws: BootleggerError.self) { try AudioSource.resolve("netscape") }
    }

    @Test func helpersBelongToTheirApp() throws {
        let chrome = try AudioSource.resolve("chrome")
        #expect(chrome.owns("com.google.Chrome.helper"))
        #expect(chrome.owns("com.google.Chrome.helper.plugin"))
        #expect(!chrome.owns("com.google.Chromecast"))
        let safari = try AudioSource.resolve("safari")
        #expect(safari.owns("com.apple.WebKit.GPU"))
    }

    @Test func musicKeepsItsOptionsAndRefusesTheOthers() throws {
        let music = try AudioSource.resolve("music")
        let chrome = try AudioSource.resolve("chrome")
        try CommandLineOptions.parse(["--source", "music", "--playlist", "x", "--no-lookup"]).checkFits(music)
        #expect(throws: BootleggerError.self) {
            try CommandLineOptions.parse(["--source", "music", "--gap", "2"]).checkFits(music)
        }
        #expect(throws: BootleggerError.self) {
            try CommandLineOptions.parse(["--source", "chrome", "--no-lookup"]).checkFits(chrome)
        }
        try CommandLineOptions.parse(["--source", "chrome", "--gap", "2", "--album", "a.txt"]).checkFits(chrome)
    }

    @Test func subcommandsParse() throws {
        let apply = try CommandLineOptions.parse(["apply", "/s", "--join", "2+3", "--skip", "4", "--yes"])
        #expect(apply.command == .apply(session: "/s"))
        #expect(apply.edits == [.join([2, 3]), .skip(4)])
        #expect(apply.assumeYes)
        #expect(try CommandLineOptions.parse(["import", "list.txt", "-o", "out.txt"]).command
            == .importList(input: "list.txt", output: "out.txt"))
        #expect(try CommandLineOptions.parse(["template"]).command == .template(path: nil))
        #expect(try CommandLineOptions.parse(["--list-sources"]).command == .listSources)
        #expect(throws: BootleggerError.self) { try CommandLineOptions.parse(["--join", "2+3"]) }
        #expect(throws: BootleggerError.self) { try CommandLineOptions.parse(["apply"]) }
        #expect(throws: BootleggerError.self) { try CommandLineOptions.parse(["--gap", "0"]) }
    }
}
