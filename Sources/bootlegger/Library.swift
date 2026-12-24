import Foundation

/// Decides where a finished song lands on disk.
struct Library {
    var root: URL
    /// `Album Artist/Album/01 Title.m4a` (`2-01 Title.m4a` on multi-disc albums), or a flat folder when false.
    var groupIntoFolders: Bool = true

    func destination(for track: TrackMetadata) -> URL {
        var directory = root
        if groupIntoFolders {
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
