import Foundation

/// Everything known about one song, assembled from the `playerInfo` notification
/// and (for the fields that notification omits) a follow-up query to Music.app.
struct TrackMetadata: Equatable, Sendable {
    var title: String = ""
    var artist: String = ""
    var albumArtist: String = ""
    var album: String = ""
    var genre: String = ""
    var composer: String = ""
    var year: Int = 0
    var trackNumber: Int = 0
    var trackCount: Int = 0
    var discNumber: Int = 0
    var discCount: Int = 0
    /// Playing time reported by Music, in seconds.
    var duration: TimeInterval = 0
    var persistentID: String = ""
    var artwork: Artwork?

    struct Artwork: Equatable, Sendable {
        var data: Data
        var mimeType: String

        /// Music hands back raw picture bytes; trust the magic number over the
        /// `«class PNG »` style descriptor it reports alongside them.
        init?(data: Data) {
            guard data.count > 8 else { return nil }
            let magic = [UInt8](data.prefix(8))
            if magic.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
                mimeType = "image/png"
            } else if magic.starts(with: [0xFF, 0xD8, 0xFF]) {
                mimeType = "image/jpeg"
            } else {
                return nil
            }
            self.data = data
        }
    }

    /// Identity used to tell "this is a different song" from "Music re-announced
    /// the song that is already playing". Music emits redundant `Playing`
    /// notifications, so comparing the whole struct would split songs spuriously.
    ///
    /// Duration is deliberately not part of this. The `playerInfo` notification
    /// rounds `Total Time` to whole seconds (a 22.174 s track is announced as
    /// 22.000 s), so it never matches the exact figure Apple Events return, and
    /// including it would make every comparison against a queried track fail.
    /// A repeat of the same song is told apart by where it starts instead.
    struct Identity: Equatable, Sendable {
        var title: String
        var artist: String
        var album: String
    }

    var identity: Identity {
        Identity(title: title, artist: artist, album: album)
    }

    /// Album artist falls back to the track artist, which is what tagging
    /// conventions expect when the field is simply unset in the library.
    var effectiveAlbumArtist: String {
        albumArtist.isEmpty ? artist : albumArtist
    }

    var isEmpty: Bool { title.isEmpty && artist.isEmpty && album.isEmpty }
}
