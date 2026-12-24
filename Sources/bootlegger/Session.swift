import Foundation

/// One recording from a non-Music source: a folder of numbered lossless clips
/// and a `session.json` describing them.
///
/// The JSON is rewritten atomically after every clip, so a crash loses at most
/// the clip in progress, and `apply` works on an interrupted session just as on
/// a finished one. Clips are never modified or deleted once written.
final class Session: @unchecked Sendable {
    struct Clip: Codable, Equatable {
        var number: Int
        /// Relative to the session folder.
        var file: String
        /// Where the clip began on the recording's timeline.
        var startFrame: Int64
        var soundFrames: Int64
        var storedFrames: Int64
        /// Quiet stretches inside the sound, as [start, end] offsets into the clip.
        var quietRuns: [[Int64]]
    }

    struct Record: Codable, Equatable {
        var version = 1
        var source: String
        var sourceName: String
        var bundleIDs: [String]
        var sampleRate: Double
        var channels: Int
        var gapSeconds: Double
        var started: Date
        /// Set when recording ended normally. Missing after a crash.
        var finished: Date?
        /// The album file copied into the session, if one was given.
        var albumFile: String?
        var clips: [Clip] = []
    }

    static let fileName = "session.json"
    static let albumFileName = "album.txt"

    let url: URL
    private(set) var record: Record
    private let lock = NSLock()

    var clipsDirectory: URL { url.appendingPathComponent("clips") }
    var albumURL: URL? { record.albumFile.map { url.appendingPathComponent($0) } }

    private init(url: URL, record: Record) {
        self.url = url
        self.record = record
    }

    /// Creates `root/<date time> <source>/`.
    static func create(in root: URL, record: Record) throws -> Session {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let base = "\(formatter.string(from: record.started)) \(Library.sanitize(record.source, fallback: "source"))"
        var folder = root.appendingPathComponent(base)
        var suffix = 2
        while FileManager.default.fileExists(atPath: folder.path) {
            folder = root.appendingPathComponent("\(base) (\(suffix))")
            suffix += 1
        }
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("clips"), withIntermediateDirectories: true)
        let session = Session(url: folder, record: record)
        try session.save()
        return session
    }

    static func load(_ url: URL) throws -> Session {
        let file = url.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: file) else {
            throw BootleggerError.invalidArgument(
                "\(url.path) is not a recording session — it has no \(fileName)")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return Session(url: url, record: try decoder.decode(Record.self, from: data))
        } catch {
            throw BootleggerError.invalidArgument("\(file.path) could not be read: \(error)")
        }
    }

    /// Copies the album file, and its cover image, into the session so it can be
    /// re-applied later even if the originals move.
    func adopt(album: AlbumFile) throws {
        var copy = album
        if let cover = album.coverURL {
            let name = "cover." + (cover.pathExtension.isEmpty ? "jpg" : cover.pathExtension.lowercased())
            try FileManager.default.copyItem(at: cover, to: url.appendingPathComponent(name))
            copy.cover = name
        }
        try Data(copy.serialized(header: "Copied into this session when recording started.").utf8)
            .write(to: url.appendingPathComponent(Self.albumFileName), options: .atomic)
        lock.withLock { record.albumFile = Self.albumFileName }
        try save()
    }

    func add(_ clip: Clip) throws {
        lock.withLock { record.clips.append(clip) }
        try save()
    }

    func markFinished() throws {
        lock.withLock { record.finished = Date() }
        try save()
    }

    /// Atomic: written to a temporary file and renamed over the old one.
    func save() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try lock.withLock { try encoder.encode(record) }
        try data.write(to: url.appendingPathComponent(Self.fileName), options: .atomic)
    }

    var matcherClips: [TrackMatcher.Clip] {
        record.clips.map { clip in
            TrackMatcher.Clip(
                number: clip.number, startFrame: clip.startFrame, soundFrames: clip.soundFrames,
                storedFrames: clip.storedFrames,
                quietRuns: clip.quietRuns.compactMap { $0.count == 2 && $0[1] > $0[0] ? $0[0]..<$0[1] : nil })
        }
    }

    /// Files in `clips/` the JSON does not list: a clip cut short by a crash.
    var unlistedFiles: [String] {
        let listed = Set(record.clips.map { URL(fileURLWithPath: $0.file).lastPathComponent })
        let present = (try? FileManager.default.contentsOfDirectory(atPath: clipsDirectory.path)) ?? []
        return present.filter { !listed.contains($0) && !$0.hasPrefix(".") }.sorted()
    }
}
