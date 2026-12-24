import Foundation

/// Decides where a finished song lands on disk.
struct Library {
    var root: URL
    /// `Album Artist/Album/01 Title.m4a` (`2-01 Title.m4a` on multi-disc albums), or a flat folder when false.
    var groupIntoFolders: Bool = true
    /// When set, every song goes into one folder of this name, numbered in the
    /// order it was recorded rather than by its place on its album.
    var playlist: String?

    private var playlistFolder: URL? {
        playlist.map { root.appendingPathComponent(Self.sanitize($0, fallback: "Playlist")) }
    }

    /// In playlist mode, renumbers `track` to follow the last song in the folder.
    ///
    /// Call this only when about to save, so discarded songs do not use up a
    /// number. Reading the folder lets a later session carry on the numbering.
    func numbered(_ track: TrackMetadata) -> TrackMetadata {
        guard let folder = playlistFolder else { return track }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let last = names
            .filter { $0.lowercased().hasSuffix(".m4a") }
            .compactMap { Int($0.prefix { $0.isASCII && $0.isNumber }) }
            .max() ?? 0

        var result = track
        result.trackNumber = last + 1
        // The total is not known yet, and album disc numbers would upset the order.
        result.trackCount = 0
        result.discNumber = 0
        result.discCount = 0
        return result
    }

    func destination(for track: TrackMetadata) -> URL {
        var directory = root
        if let playlistFolder {
            directory = playlistFolder
        } else if groupIntoFolders {
            directory =
                directory
                .appendingPathComponent(Self.sanitize(track.effectiveAlbumArtist, fallback: "Unknown Artist"))
                .appendingPathComponent(Self.sanitize(track.album, fallback: "Unknown Album"))
        }

        var name = Self.sanitize(track.title, fallback: "Untitled")
        if track.trackNumber > 0 {
            name = String(format: "%02d %@", track.trackNumber, name)
            // Numbering restarts on each disc, so the disc has to sort first.
            if track.discCount > 1, track.discNumber > 0 { name = "\(track.discNumber)-\(name)" }
        }
        return Self.uniqueURL(directory.appendingPathComponent(name + ".m4a"))
    }

    /// Strips the characters that break paths or confuse Finder, and trims the
    /// result to stay inside the 255-byte filename limit.
    static func sanitize(_ raw: String, fallback: String) -> String {
        var cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: " -")
            .components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // A leading dot would hide the file; a trailing dot upsets some filesystems.
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        while cleaned.hasSuffix(".") { cleaned.removeLast() }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)

        if cleaned.isEmpty { return fallback }
        while cleaned.utf8.count > 200 { cleaned.removeLast() }
        return cleaned
    }

    /// Appends ` (2)`, ` (3)`… rather than overwriting a song recorded earlier.
    private static func uniqueURL(_ preferred: URL) -> URL {
        let manager = FileManager.default
        guard manager.fileExists(atPath: preferred.path) else { return preferred }

        let base = preferred.deletingPathExtension()
        let ext = preferred.pathExtension
        var index = 2
        while true {
            let candidate = base.deletingLastPathComponent()
                .appendingPathComponent("\(base.lastPathComponent) (\(index))")
                .appendingPathExtension(ext)
            if !manager.fileExists(atPath: candidate.path) { return candidate }
            index += 1
        }
    }
}
