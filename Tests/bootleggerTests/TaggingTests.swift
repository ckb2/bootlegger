import AVFoundation
import Foundation
import Testing

@testable import bootlegger

private func stickUp() -> TrackMetadata {
    var track = TrackMetadata()
    track.title = "Stick Up"
    track.artist = "grandson"
    track.album = "a modern tragedy, vol. 1 - EP"
    track.duration = 222.565
    return track
}

private func result(
    title: String = "Stick Up", album: String = "a modern tragedy, vol. 1 - EP",
    number: Int = 2, millis: Int = 222565
) -> String {
    """
    {"artistName":"grandson","trackName":"\(title)","collectionName":"\(album)",
     "trackNumber":\(number),"trackCount":5,"discNumber":1,"discCount":1,
     "releaseDate":"2018-06-15T12:00:00Z","trackTimeMillis":\(millis)}
    """
}

private func lookup(_ results: String...) -> CatalogLookup {
    let body = Data("{\"results\":[\(results.joined(separator: ","))]}".utf8)
    return CatalogLookup(fetch: { _ in body }, country: "US")
}

@Suite struct CatalogLookupTests {
    @Test func fillsInNumberAndYear() throws {
        let filled = try #require(lookup(result()).complete(stickUp()))
        #expect(filled.trackNumber == 2)
        #expect(filled.trackCount == 5)
        #expect(filled.discNumber == 1)
        #expect(filled.year == 2018)
    }

    @Test func rejectsOtherVersionsOfTheSong() {
        #expect(lookup(result(title: "Stick Up (Acoustic)")).complete(stickUp()) == nil)
        #expect(lookup(result(album: "Greatest Hits")).complete(stickUp()) == nil)
        #expect(lookup(result(millis: 300_000)).complete(stickUp()) == nil)
        #expect(lookup().complete(stickUp()) == nil)
        #expect(CatalogLookup(fetch: { _ in nil }, country: "US").complete(stickUp()) == nil)
    }

    @Test func keepsWhatMusicReported() throws {
        var track = stickUp()
        track.trackNumber = 7
        let filled = try #require(lookup(result()).complete(track))
        #expect(filled.trackNumber == 7)
        #expect(filled.trackCount == 0)
        #expect(filled.year == 2018)
    }
}

@Suite struct SavedFileTests {
    @Test func fileNamesSortInAlbumOrder() {
        let library = Library(root: URL(fileURLWithPath: "/nonexistent"))
        var track = stickUp()
        track.trackNumber = 2
        #expect(library.destination(for: track).lastPathComponent == "02 Stick Up.m4a")
        track.discNumber = 2
        track.discCount = 2
        #expect(library.destination(for: track).lastPathComponent == "2-02 Stick Up.m4a")
    }

    @Test func numberAndYearReachTheFile() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bootlegger-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let tape = try ScratchTape(directory: directory, channels: 2, sampleRate: 48_000)
        try tape.append([Float](repeating: 0.1, count: 96_000)[...])

        var track = stickUp()
        track.trackNumber = 2
        track.trackCount = 5
        track.year = 2018
        let url = directory.appendingPathComponent("song.m4a")
        try SongEncoder().write(
            SongAudio(ranges: [0..<48_000]), from: tape, metadata: track, to: url)

        let items = try await AVURLAsset(url: url).loadMetadata(for: .iTunesMetadata)
        let number = try #require(
            items.first { $0.identifier == .iTunesMetadataTrackNumber })
        #expect(try await number.load(.dataValue).map { [UInt8]($0.prefix(6)) } == [0, 0, 0, 2, 0, 5])
        let year = try #require(items.first { $0.identifier == .iTunesMetadataReleaseDate })
        #expect(try await year.load(.stringValue) == "2018")
    }
}

@Suite struct PlaylistTests {
    @Test func songsAreNumberedInTheOrderSaved() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bootlegger-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = Library(root: root, playlist: "Road Trip")

        func save(_ title: String) throws -> String {
            var track = stickUp()
            track.title = title
            track.trackNumber = 7
            track.trackCount = 12
            track.discNumber = 2
            track.discCount = 2
            let numbered = library.numbered(track)
            #expect(numbered.trackCount == 0 && numbered.discNumber == 0)
            #expect(numbered.album == track.album)
            let url = library.destination(for: numbered)
            #expect(url.deletingLastPathComponent().lastPathComponent == "Road Trip")
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            return url.lastPathComponent
        }
        #expect(try save("B") == "01 B.m4a")
        #expect(try save("A") == "02 A.m4a")
        // A song that is numbered but never saved leaves no gap.
        _ = library.numbered(stickUp())
        #expect(try save("99 Problems") == "03 99 Problems.m4a")
        #expect(try save("B") == "04 B.m4a")
    }

    @Test func withoutAPlaylistAlbumNumbersStand() {
        var track = stickUp()
        track.trackNumber = 7
        #expect(Library(root: URL(fileURLWithPath: "/nonexistent")).numbered(track) == track)
    }

    @Test func optionIsParsed() throws {
        #expect(try CommandLineOptions.parse(["--playlist", "Road Trip"]).playlist == "Road Trip")
        #expect(throws: BootleggerError.self) { try CommandLineOptions.parse(["-p", "--verbose"]) }
        #expect(throws: BootleggerError.self) { try CommandLineOptions.parse(["-p", "X", "--flat"]) }
    }
}
