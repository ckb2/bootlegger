import AVFoundation
import Foundation

/// Builds the iTunes-style metadata atoms that Music.app, Finder and the rest of
/// the Apple ecosystem read back out of an `.m4a`.
enum MetadataTagger {
    static func items(for track: TrackMetadata) -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []

        func addString(_ identifier: AVMetadataIdentifier, _ value: String) {
            guard !value.isEmpty else { return }
            items.append(make(identifier, value as NSString))
        }

        addString(.iTunesMetadataSongName, track.title)
        addString(.iTunesMetadataArtist, track.artist)
        addString(.iTunesMetadataAlbum, track.album)
        addString(.iTunesMetadataAlbumArtist, track.effectiveAlbumArtist)
        addString(.iTunesMetadataUserGenre, track.genre)
        addString(.iTunesMetadataComposer, track.composer)
        if track.year > 0 {
            addString(.iTunesMetadataReleaseDate, String(track.year))
        }

        // Track and disc numbers are stored as packed binary pairs, not text.
        if track.trackNumber > 0 {
            items.append(
                make(
                    .iTunesMetadataTrackNumber,
                    packedIndex(track.trackNumber, of: track.trackCount) as NSData))
        }
        if track.discNumber > 0 {
            items.append(
                make(
                    .iTunesMetadataDiscNumber,
                    packedIndex(track.discNumber, of: track.discCount) as NSData))
        }

        if let artwork = track.artwork {
            let item = AVMutableMetadataItem()
            item.identifier = .iTunesMetadataCoverArt
            item.dataType =
                (artwork.mimeType == "image/png"
                    ? kCMMetadataBaseDataType_PNG : kCMMetadataBaseDataType_JPEG) as String
            item.value = artwork.data as NSData
            items.append(item)
        }

        // A breadcrumb so it is obvious later where a file came from.
        addString(.iTunesMetadataEncodingTool, "bootlegger")
        return items
    }

    private static func make(
        _ identifier: AVMetadataIdentifier, _ value: NSCopying & NSObjectProtocol
    ) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value
        item.extendedLanguageTag = "und"
        return item
    }

    /// The `trkn`/`disk` atom layout: a big-endian (index, total) pair padded to
    /// eight bytes.
    private static func packedIndex(_ index: Int, of total: Int) -> Data {
        var data = Data(count: 8)
        data[2] = UInt8((index >> 8) & 0xFF)
        data[3] = UInt8(index & 0xFF)
        data[4] = UInt8((total >> 8) & 0xFF)
        data[5] = UInt8(total & 0xFF)
        return data
    }
}
