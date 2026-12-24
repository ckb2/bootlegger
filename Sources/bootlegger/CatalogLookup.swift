import Foundation

/// Fills in track number, disc number and year from Apple's public iTunes Search
/// API when Music.app does not know them, which is usual for streamed tracks that
/// were never added to the library.
///
/// Sends only the artist, title and album name. No account or key is involved.
struct CatalogLookup {
    /// Fetches a URL, or returns `nil` on any failure. Replaceable for tests.
    var fetch: (URL) -> Data? = CatalogLookup.download
    var country = Locale.current.region?.identifier ?? "US"

    private struct Response: Decodable {
        var results: [Song]
    }

    private struct Song: Decodable {
        var artistName: String?
        var trackName: String?
        var collectionName: String?
        var trackNumber: Int?
        var trackCount: Int?
        var discNumber: Int?
        var discCount: Int?
        var releaseDate: String?
        var trackTimeMillis: Double?
    }

    static func isNeeded(for track: TrackMetadata) -> Bool {
        track.trackNumber == 0 || track.year == 0
    }

    /// Returns `track` with its gaps filled, or `nil` if no certain match exists.
    /// Whatever Music did report is never overwritten.
    func complete(_ track: TrackMetadata) -> TrackMetadata? {
        guard !track.title.isEmpty, !track.artist.isEmpty, !track.album.isEmpty else { return nil }

        // The title search nearly always hits. The album search catches titles
        // too common to appear among the results.
        for term in ["\(track.artist) \(track.title)", "\(track.artist) \(track.album)"] {
            guard let song = search(term, for: track) else { continue }
            var filled = track
            // A number and its disc only make sense together, so take both or neither.
            if track.trackNumber == 0, let number = song.trackNumber, number > 0 {
                filled.trackNumber = number
                filled.trackCount = song.trackCount ?? 0
                filled.discNumber = song.discNumber ?? 0
                filled.discCount = song.discCount ?? 0
            }
            if track.year == 0, let year = song.releaseDate.flatMap({ Int($0.prefix(4)) }) {
                filled.year = year
            }
            return filled
        }
        return nil
    }

    private func search(_ term: String, for track: TrackMetadata) -> Song? {
        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            .init(name: "term", value: term),
            .init(name: "media", value: "music"),
            .init(name: "entity", value: "song"),
            .init(name: "limit", value: "200"),
            .init(name: "country", value: country),
        ]
        // URLComponents leaves "+" alone, but servers read it as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url, let data = fetch(url),
            let response = try? JSONDecoder().decode(Response.self, from: data)
        else { return nil }

        // Remixes, live takes and compilations share titles, and a wrong number is
        // worse than none, so everything has to agree.
        func difference(_ song: Song) -> Double {
            guard track.duration > 0, let length = song.trackTimeMillis else { return 0 }
            return abs(length / 1000 - track.duration)
        }
        return response.results
            .filter {
                Self.matches($0.trackName, track.title)
                    && Self.matches($0.artistName, track.artist)
                    && Self.matches($0.collectionName, track.album)
                    && difference($0) <= 3
            }
            .min { difference($0) < difference($1) }
    }

    /// Compares names ignoring case, accents, spacing and punctuation style.
    private static func matches(_ candidate: String?, _ wanted: String) -> Bool {
        func key(_ text: String) -> String {
            let folded = text.folding(
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            let letters = folded.filter { $0.isLetter || $0.isNumber }
            return letters.isEmpty ? folded : letters
        }
        guard let candidate else { return false }
        return key(candidate) == key(wanted)
    }

    private final class Box: @unchecked Sendable { var data: Data? }

    /// Blocks, so call it only from the encode queue.
    private static func download(_ url: URL) -> Data? {
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let request = URLRequest(url: url, timeoutInterval: 8)
        let task = URLSession.shared.dataTask(with: request) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200 { box.data = data }
            done.signal()
        }
        task.resume()
        guard done.wait(timeout: .now() + 10) == .success else {
            task.cancel()
            return nil
        }
        return box.data
    }
}
