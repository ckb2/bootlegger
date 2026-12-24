import Foundation

/// A plain-text description of an album, written before recording from a
/// non-Music source, and used afterwards to name, number and tag the clips.
///
/// ```
/// artist: Various
/// album:  Night Drive
/// year:   2024
/// genre:  Electronic
/// cover:  cover.jpg
/// ---
/// Opening | 3:45
/// Second Song | Guest Artist | 4:02
/// Third Song
/// ```
///
/// After the title, each `|`-separated field is optional: one in `m:ss` form is
/// the track's length, anything else is the track's own artist.
struct AlbumFile: Equatable, Sendable {
    struct Track: Equatable, Sendable {
        var title: String
        /// Overrides the album artist for this one track.
        var artist: String?
        /// Listed length in seconds, if known.
        var length: Double?
    }

    var artist = ""
    var album = ""
    var year: Int?
    var genre = ""
    /// As written in the file: relative to the file's own folder unless absolute.
    var cover: String?
    var tracks: [Track] = []
    /// The folder `cover` is relative to.
    var baseDirectory: URL?

    struct Problem: Error, Equatable, CustomStringConvertible {
        var line: Int?
        var message: String
        var description: String { line.map { "line \($0): \(message)" } ?? message }
    }

    struct Invalid: Error, CustomStringConvertible {
        var file: String
        var problems: [Problem]
        var description: String {
            (["\(file) has \(problems.count) problem(s):"] + problems.map { "  \($0)" })
                .joined(separator: "\n")
        }
    }

    static let separator = "---"

    static let template = """
        # bootlegger album file
        #
        # Fill in the fields, then list one track per line below the --- line,
        # in the order they will play. After the title you may add, separated by |,
        # the track's length (m:ss or h:mm:ss) and the track's own artist:
        #
        #   Opening | 3:45
        #   Second Song | Guest Artist | 4:02
        #   Third Song
        #
        # Lengths are optional, but with them bootlegger can tell a quiet passage
        # from a gap between songs, and tag without asking you to confirm.
        # Lines starting with # are ignored.

        artist:
        album:
        year:
        genre:
        cover:
        ---

        """

    var hasAllLengths: Bool { tracks.allSatisfy { $0.length != nil } }

    var coverURL: URL? {
        guard let cover, !cover.isEmpty else { return nil }
        let expanded = (cover as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded) }
        return (baseDirectory ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
            .appendingPathComponent(expanded)
    }

    var totalLength: Double? {
        hasAllLengths ? tracks.reduce(0) { $0 + ($1.length ?? 0) } : nil
    }

    // MARK: - Reading

    /// Reads, parses and validates a file, cover image included.
    static func load(_ url: URL) throws -> AlbumFile {
        let text: String
        do { text = try String(contentsOf: url, encoding: .utf8) } catch {
            throw Invalid(file: url.path, problems: [Problem(message: "could not read it: \(error.localizedDescription)")])
        }
        var problems: [Problem] = []
        var album = parse(text, problems: &problems)
        album.baseDirectory = url.deletingLastPathComponent()
        problems += album.validate()
        guard problems.isEmpty else { throw Invalid(file: url.path, problems: problems) }
        return album
    }

    /// Parses text, collecting every syntax problem rather than stopping at the first.
    static func parse(_ text: String, problems: inout [Problem]) -> AlbumFile {
        var album = AlbumFile()
        var inTracks = false
        var seen = Set<String>()

        for (offset, rawLine) in text.components(separatedBy: .newlines).enumerated() {
            let number = offset + 1
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }

            if !inTracks {
                if line == separator {
                    inTracks = true
                    continue
                }
                guard let colon = line.firstIndex(of: ":") else {
                    problems.append(Problem(
                        line: number,
                        message: "expected “field: value” or the --- line before the tracks, got “\(line)”"))
                    continue
                }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if seen.contains(key) {
                    problems.append(Problem(line: number, message: "“\(key)” is given twice"))
                }
                seen.insert(key)
                switch key {
                case "artist": album.artist = value
                case "album": album.album = value
                case "genre": album.genre = value
                case "cover": album.cover = value.isEmpty ? nil : value
                case "year":
                    if value.isEmpty { break }
                    if let year = Int(value), (1000...2999).contains(year) {
                        album.year = year
                    } else {
                        problems.append(Problem(line: number, message: "year should be four digits, got “\(value)”"))
                    }
                default:
                    problems.append(Problem(
                        line: number,
                        message: "unknown field “\(key)” — use artist, album, year, genre or cover"))
                }
                continue
            }

            switch parseTrack(line) {
            case let .success(track): album.tracks.append(track)
            case let .failure(problem):
                problems.append(Problem(line: number, message: problem.message))
            }
        }

        if !inTracks {
            problems.append(Problem(message: "no --- line, so no tracks were found"))
        }
        return album
    }

    static func parseTrack(_ line: String) -> Result<Track, Problem> {
        let fields = line.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let title = fields.first, !title.isEmpty else {
            return .failure(Problem(message: "a track needs a title before any |"))
        }
        var track = Track(title: title)
        for field in fields.dropFirst() {
            if field.isEmpty { continue }
            if field.contains(":"), field.allSatisfy({ $0.isNumber || $0 == ":" }) {
                guard let length = TimeText.parse(field), length > 0 else {
                    return .failure(Problem(message: "“\(field)” is not a length — write m:ss or h:mm:ss"))
                }
                guard track.length == nil else {
                    return .failure(Problem(message: "“\(title)” has two lengths"))
                }
                track.length = length
            } else {
                guard track.artist == nil else {
                    return .failure(Problem(
                        message: "“\(title)” has more than one extra field that is not a length (“\(track.artist!)”, “\(field)”)"))
                }
                track.artist = field
            }
        }
        return .success(track)
    }

    /// Problems with the content, as opposed to the syntax.
    func validate() -> [Problem] {
        var problems: [Problem] = []
        if artist.isEmpty { problems.append(Problem(message: "artist is empty")) }
        if album.isEmpty { problems.append(Problem(message: "album is empty")) }
        if tracks.isEmpty { problems.append(Problem(message: "no tracks are listed below the --- line")) }
        if let url = coverURL {
            if let data = try? Data(contentsOf: url) {
                if TrackMetadata.Artwork(data: data) == nil {
                    problems.append(Problem(message: "cover \(url.path) is not a JPEG or PNG image"))
                }
            } else {
                problems.append(Problem(message: "cover \(url.path) does not exist or cannot be read"))
            }
        }
        return problems
    }

    // MARK: - Writing

    /// The file's text. Round-trips through `parse`.
    func serialized(header: String? = nil) -> String {
        var lines: [String] = []
        if let header { lines += header.components(separatedBy: "\n").map { "# \($0)" } + [""] }
        lines.append("artist: \(artist)")
        lines.append("album: \(album)")
        lines.append("year: \(year.map(String.init) ?? "")")
        lines.append("genre: \(genre)")
        lines.append("cover: \(cover ?? "")")
        lines.append(Self.separator)
        for track in tracks {
            var fields = [track.title]
            if let artist = track.artist { fields.append(artist) }
            if let length = track.length { fields.append(TimeText.format(length)) }
            lines.append(fields.joined(separator: " | "))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The tags for track `index` (zero-based).
    func metadata(forTrack index: Int) -> TrackMetadata {
        let track = tracks[index]
        var metadata = TrackMetadata()
        metadata.title = track.title
        metadata.artist = track.artist ?? artist
        metadata.albumArtist = artist
        metadata.album = album
        metadata.genre = genre
        metadata.year = year ?? 0
        metadata.trackNumber = index + 1
        metadata.trackCount = tracks.count
        metadata.duration = track.length ?? 0
        if let url = coverURL, let data = try? Data(contentsOf: url) {
            metadata.artwork = TrackMetadata.Artwork(data: data)
        }
        return metadata
    }
}
