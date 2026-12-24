import Foundation
import Testing

@testable import bootlegger

@Suite struct TimeTextTests {
    @Test func parsesMinutesAndHours() {
        #expect(TimeText.parse("3:45") == 225)
        #expect(TimeText.parse("03:45") == 225)
        #expect(TimeText.parse("1:02:03") == 3723)
        #expect(TimeText.parse("62:10") == 3730)
    }

    @Test func rejectsWhatItWouldHaveToGuess() {
        for text in ["3:5", "3:75", "1:75:00", "3.45", "abc", "", ":45", "3:"] {
            #expect(TimeText.parse(text) == nil, "\(text)")
        }
    }

    @Test func formatsRoundTrip() {
        #expect(TimeText.format(225) == "3:45")
        #expect(TimeText.format(3723) == "1:02:03")
        #expect(TimeText.format(59.6) == "1:00")
    }
}

@Suite struct AlbumFileTests {
    private func parse(_ text: String) -> (AlbumFile, [AlbumFile.Problem]) {
        var problems: [AlbumFile.Problem] = []
        let album = AlbumFile.parse(text, problems: &problems)
        return (album, problems + album.validate())
    }

    @Test func readsFieldsAndTracks() {
        let (album, problems) = parse(
            """
            # comment
            artist: Various
            album:  Night Drive
            year:   2024
            genre:  Electronic
            ---
            Opening | 3:45
            Second Song | Guest Artist | 4:02
            Third Song
            Fourth | 1:02:03 | Someone
            """)
        #expect(problems.isEmpty)
        #expect(album.artist == "Various")
        #expect(album.album == "Night Drive")
        #expect(album.year == 2024)
        #expect(album.tracks == [
            .init(title: "Opening", artist: nil, length: 225),
            .init(title: "Second Song", artist: "Guest Artist", length: 242),
            .init(title: "Third Song", artist: nil, length: nil),
            .init(title: "Fourth", artist: "Someone", length: 3723),
        ])
        #expect(!album.hasAllLengths)
    }

    @Test func titlesMayContainColonsAndHashes() {
        let (album, problems) = parse("artist: A\nalbum: B\n---\nRe: Your Brains #2 | 3:00\n")
        #expect(problems.isEmpty)
        #expect(album.tracks.first?.title == "Re: Your Brains #2")
    }

    @Test func reportsEveryProblemWithItsLine() {
        let (_, problems) = parse(
            """
            artist:
            album: X
            year: 24
            colour: red
            ---
            | 3:00
            Song | 3:75
            Song | A | B
            """)
        let lines = problems.compactMap(\.line)
        #expect(lines.contains(3))
        #expect(lines.contains(4))
        #expect(lines.contains(6))
        #expect(lines.contains(7))
        #expect(lines.contains(8))
        #expect(problems.contains { $0.message == "artist is empty" })
    }

    @Test func templateIsBlankButParses() {
        var problems: [AlbumFile.Problem] = []
        let album = AlbumFile.parse(AlbumFile.template, problems: &problems)
        #expect(problems.isEmpty)
        // Blank on purpose: validation asks for the missing fields.
        #expect(album.validate().count == 3)
    }

    @Test func missingCoverIsAnError() {
        let (_, problems) = parse("artist: A\nalbum: B\ncover: /no/such/cover.jpg\n---\nSong\n")
        #expect(problems.contains { $0.message.contains("cover") })
    }

    @Test func serializedRoundTrips() {
        var album = AlbumFile(artist: "A", album: "B", year: 1999, genre: "Pop")
        album.tracks = [.init(title: "One", length: 61), .init(title: "Two", artist: "Guest")]
        let (parsed, problems) = parse(album.serialized(header: "made by a test"))
        #expect(problems.isEmpty)
        #expect(parsed.tracks == album.tracks)
        #expect(parsed.year == 1999)
    }

    @Test func perTrackArtistBecomesTheTrackArtist() {
        var album = AlbumFile(artist: "Band", album: "Live")
        album.tracks = [.init(title: "One"), .init(title: "Two", artist: "Guest")]
        #expect(album.metadata(forTrack: 0).artist == "Band")
        #expect(album.metadata(forTrack: 1).artist == "Guest")
        #expect(album.metadata(forTrack: 1).albumArtist == "Band")
        #expect(album.metadata(forTrack: 1).trackNumber == 2)
        #expect(album.metadata(forTrack: 1).trackCount == 2)
    }
}

@Suite struct TrackListParserTests {
    private func titlesAndTimes(_ text: String) -> [String] {
        TrackListParser.parse(text).tracks.map { track in
            track.title + (track.time.map { " " + TimeText.format($0) } ?? "")
        }
    }

    @Test func numberedWithTrailingTimes() {
        #expect(titlesAndTimes("1. First 3:45\n2. Second 4:02\n") == ["First 3:45", "Second 4:02"])
    }

    @Test func dashedWithBracketedTimes() {
        #expect(titlesAndTimes("01 - First (3:45)\n02 - Second (4:02)") == ["First 3:45", "Second 4:02"])
    }

    @Test func tabSeparated() {
        #expect(titlesAndTimes("First\t3:45\nSecond\t4:02") == ["First 3:45", "Second 4:02"])
    }

    @Test func vinylSides() {
        #expect(titlesAndTimes("A1 First\nA2 Second\nB1 Third") == ["First", "Second", "Third"])
    }

    @Test func hoursMinutesSeconds() {
        #expect(titlesAndTimes("1. Long One 1:02:03\n2. Short 2:00") == ["Long One 1:02:03", "Short 2:00"])
    }

    @Test func separateLines() {
        let text = """
            1
            First
            3:45

            2
            Second
            4:02
            """
        #expect(titlesAndTimes(text) == ["First 3:45", "Second 4:02"])
    }

    @Test func startTimesFirstOnEachLine() {
        let result = TrackListParser.parse("0:00 First\n3:45 Second\n7:47 Third")
        #expect(result.tracks.map(\.title) == ["First", "Second", "Third"])
        #expect(result.timeKind == .startTimes)
        let lengths = TrackListParser.lengths(of: result.tracks, kind: .startTimes, total: nil)
        #expect(lengths == [225, 242, nil])
        let withTotal = TrackListParser.lengths(of: result.tracks, kind: .startTimes, total: 600)
        #expect(withTotal == [225, 242, 133])
    }

    @Test func startTimesOnSeparateLines() {
        let result = TrackListParser.parse("0:00\nFirst\n3:45\nSecond")
        #expect(result.tracks.map(\.title) == ["First", "Second"])
        #expect(result.tracks.map(\.time) == [0, 225])
        #expect(result.timeKind == .startTimes)
    }

    @Test func lengthsAreNotMistakenForStartTimes() {
        #expect(TrackListParser.parse("1. A 3:45\n2. B 2:10\n3. C 5:00").timeKind == .lengths)
        // Happens to increase, but does not start at zero.
        #expect(TrackListParser.parse("1. A 2:00\n2. B 3:00").timeKind == .lengths)
    }

    @Test func titlesStartingWithANumberAreKept() {
        #expect(titlesAndTimes("7 Seconds 4:00\nOther 3:00") == ["7 Seconds 4:00", "Other 3:00"])
        #expect(titlesAndTimes("1 First\n2 Second\n3 Third") == ["First", "Second", "Third"])
        #expect(titlesAndTimes("1. 99 Problems 3:54") == ["99 Problems 3:54"])
    }

    @Test func unreadableLinesAreReportedNotDropped() {
        let result = TrackListParser.parse("1. First 3:45\n-----\n4:00\n2. Second 1:00\n7")
        #expect(result.tracks.map(\.title) == ["First", "Second"])
        #expect(result.unreadable.map(\.line) == [2, 3, 5])
    }

    @Test func headerFieldsAreRead() {
        let result = TrackListParser.parse("Artist: Band\nAlbum: Live\nYear: 1999\nTotal: 10:00\n1. A 3:00")
        #expect(result.fields["artist"] == "Band")
        #expect(result.fields["album"] == "Live")
        #expect(result.fields["year"] == "1999")
        #expect(result.total == 600)
        #expect(result.tracks.count == 1)
    }

    @Test func bulletsAndMissingTimes() {
        #expect(titlesAndTimes("• First – 3:45\n• Second") == ["First 3:45", "Second"])
    }
}
