import Foundation

/// `bootlegger --list-sources`
enum ListSourcesCommand {
    static func run() throws {
        let processes = try AudioProcess.all()
            .filter { !$0.bundleID.isEmpty || $0.isPlaying }
            .sorted { ($0.isPlaying ? 0 : 1, $0.bundleID) < ($1.isPlaying ? 0 : 1, $1.bundleID) }
        print("Processes known to Core Audio (● = playing audio now):\n")
        let width = min(48, processes.map(\.bundleID.count).max() ?? 20)
        for process in processes {
            let mark = process.isPlaying ? "●" : " "
            let bundle = (process.bundleID.isEmpty ? "(no bundle ID)" : process.bundleID)
                .padding(toLength: width, withPad: " ", startingAt: 0)
            let source = AudioSource.source(for: process).map { "  → --source \($0.name)" } ?? ""
            print("  \(mark) \(String(process.pid).leftPadded(to: 6))  \(bundle)  \(process.name)\(source)")
        }
        if processes.isEmpty { print("  (none)") }
        print(
            """

            An app appears here once it has opened an audio connection, and stays while it runs.
            Browsers usually play sound from a helper process rather than the app itself; the
            helper is what shows as playing. Any bundle ID here can be given to --source.
            """)
    }
}

/// `bootlegger template [file]`
enum TemplateCommand {
    static func run(path: String?) throws {
        let url = uniqueURL(URL(fileURLWithPath: ((path ?? "album.txt") as NSString).expandingTildeInPath))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(AlbumFile.template.utf8).write(to: url, options: .withoutOverwriting)
        Log.saved("wrote a blank album file to \(url.path)")
        Log.info("fill it in, then record with: bootlegger --album \(TrackMatcher.shellQuoted(url.path))")
    }
}

/// A file name that does not exist yet: `name.txt`, `name (2).txt`, …
func uniqueURL(_ preferred: URL) -> URL {
    guard FileManager.default.fileExists(atPath: preferred.path) else { return preferred }
    let base = preferred.deletingPathExtension().lastPathComponent
    let ext = preferred.pathExtension
    var index = 2
    while true {
        let name = "\(base) (\(index))" + (ext.isEmpty ? "" : ".\(ext)")
        let candidate = preferred.deletingLastPathComponent().appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        index += 1
    }
}

/// `bootlegger import [file]`: a messy track list in, an album file out.
enum ImportCommand {
    /// Returns where the album file was saved, or nil if the user gave up.
    static func run(inputPath: String?, outputPath: String?, defaultFolder: URL? = nil) throws -> URL? {
        let interactive = Prompt.isInteractive
        let text: String
        if let inputPath {
            let url = URL(fileURLWithPath: (inputPath as NSString).expandingTildeInPath)
            guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
                throw BootleggerError.invalidArgument("could not read \(url.path)")
            }
            text = contents
        } else if interactive {
            Log.plain("Paste the track list, then type END on a line of its own (or press Ctrl-D):")
            text = Prompt.readBlock()
        } else {
            text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        }

        let parsed = TrackListParser.parse(text)
        guard !parsed.tracks.isEmpty else {
            for line in parsed.unreadable { Log.warn("line \(line.line): could not read “\(line.text)”") }
            throw BootleggerError.invalidArgument("no tracks were found in that text")
        }

        var kind = parsed.timeKind
        var total = parsed.total
        while true {
            show(parsed, kind: kind, total: total)
            guard interactive else { break }
            let hasTimes = parsed.tracks.contains { $0.time != nil }
            var options = "Enter = continue"
            if hasTimes { options += ", s = treat times as \(kind.toggled.label)" }
            if kind == .startTimes { options += ", t = set the total length" }
            options += ", q = quit"
            guard let answer = Prompt.ask(options, default: "") else { return nil }
            switch answer.lowercased() {
            case "": break
            case "s" where hasTimes:
                kind = kind.toggled
                continue
            case "t" where kind == .startTimes:
                if let raw = Prompt.ask("Total length of the album (m:ss or h:mm:ss)", default: ""),
                    let value = TimeText.parse(raw)
                {
                    total = value
                } else {
                    Log.warn("not a time — write m:ss or h:mm:ss")
                }
                continue
            case "q": return nil
            default: continue
            }
            break
        }

        let lengths = TrackListParser.lengths(of: parsed.tracks, kind: kind, total: total)
        var album = AlbumFile()
        album.tracks = zip(parsed.tracks, lengths).map { AlbumFile.Track(title: $0.title, length: $1) }
        album.artist = parsed.fields["artist"] ?? ""
        album.album = parsed.fields["album"] ?? ""
        album.genre = parsed.fields["genre"] ?? ""
        album.year = parsed.fields["year"].flatMap { Int($0) }
        album.cover = parsed.fields["cover"]

        if interactive {
            album.artist = askRequired("Artist", album.artist)
            album.album = askRequired("Album", album.album)
            album.year = askYear(album.year)
            album.genre = Prompt.ask("Genre", default: album.genre) ?? album.genre
            album.cover = askCover(album.cover)
        }

        let defaultName = Library.sanitize(album.album, fallback: "album") + ".txt"
        var url = outputPath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? (defaultFolder ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
            .appendingPathComponent(defaultName)
        url = uniqueURL(url)

        if interactive {
            let totalText = album.totalLength.map { ", total \(TimeText.format($0))" } ?? ""
            guard Prompt.confirm("Save \(album.tracks.count) track(s)\(totalText) to \(url.path)?", default: true)
            else { return nil }
        }

        var header = "Made by bootlegger import."
        for line in parsed.unreadable {
            header += "\nCould not read line \(line.line): \(line.text)"
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(album.serialized(header: header).utf8).write(to: url, options: .withoutOverwriting)
        Log.saved("wrote \(url.path)")

        album.baseDirectory = url.deletingLastPathComponent()
        let problems = album.validate()
        if !problems.isEmpty {
            Log.warn("fill these in before recording:")
            for problem in problems { Log.plain("  \(problem)") }
        }
        if !parsed.unreadable.isEmpty {
            Log.warn("\(parsed.unreadable.count) line(s) could not be read; they are noted at the top of the file")
        }
        return url
    }

    static func show(_ parsed: TrackListParser.Result, kind: TrackListParser.TimeKind, total: Double?) {
        let lengths = TrackListParser.lengths(of: parsed.tracks, kind: kind, total: total)
        let hasTimes = parsed.tracks.contains { $0.time != nil }
        Log.plain("")
        if hasTimes { Log.plain("Times read as \(kind.label).") }
        Log.plain(kind == .startTimes ? "    #   start  length  title" : "    #  length  title")
        for (index, track) in parsed.tracks.enumerated() {
            let length = lengths[index].map { TimeText.format($0) } ?? "?"
            let number = String(index + 1).leftPadded(to: 5)
            if kind == .startTimes {
                let start = track.time.map { TimeText.format($0) } ?? "?"
                Log.plain("\(number)\(start.leftPadded(to: 8))\(length.leftPadded(to: 8))  \(track.title)")
            } else {
                Log.plain("\(number)\(length.leftPadded(to: 8))  \(track.title)")
            }
        }
        let known = lengths.compactMap { $0 }
        if known.count == lengths.count {
            Log.plain("Total \(TimeText.format(known.reduce(0, +))) for \(lengths.count) track(s).")
        } else {
            var note = "\(lengths.count - known.count) of \(lengths.count) track(s) have no length"
            if kind == .startTimes, total == nil { note += " (the last needs the album's total length)" }
            Log.plain(note + ".")
        }
        for line in parsed.unreadable {
            Log.warn("line \(line.line) could not be read (\(line.reason)): “\(line.text)”")
        }
    }

    private static func askRequired(_ question: String, _ current: String) -> String {
        while true {
            guard let answer = Prompt.ask(question, default: current) else { return current }
            if !answer.isEmpty { return answer }
            Log.plain("\(question) is needed.")
        }
    }

    private static func askYear(_ current: Int?) -> Int? {
        while true {
            guard let answer = Prompt.ask("Year (blank to skip)", default: current.map(String.init) ?? "") else {
                return current
            }
            if answer.isEmpty { return nil }
            if let year = Int(answer), (1000...2999).contains(year) { return year }
            Log.plain("Write the year as four digits.")
        }
    }

    private static func askCover(_ current: String?) -> String? {
        while true {
            guard let answer = Prompt.ask("Cover image path (blank for none)", default: current ?? "") else {
                return current
            }
            if answer.isEmpty { return nil }
            let path = (answer.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) as NSString)
                .expandingTildeInPath
            let url = URL(fileURLWithPath: path)
            if let data = try? Data(contentsOf: url), TrackMetadata.Artwork(data: data) != nil {
                return url.path
            }
            Log.plain("That is not a readable JPEG or PNG file.")
        }
    }
}

/// The interactive choice of source, and of a track list for it.
enum SourceMenu {
    static func chooseSource() throws -> AudioSource? {
        let processes = (try? AudioProcess.all()) ?? []
        var sources = AudioSource.presets
        var labels = sources.map { source in
            let playing = processes.contains { $0.isPlaying && source.owns($0.bundleID) }
            return source.displayName + (playing ? "   ● playing now" : "")
        }
        // Anything else playing right now, so it can be picked without typing.
        var seen = Set<String>()
        for process in processes where process.isPlaying && !process.bundleID.isEmpty
            && AudioSource.source(for: process) == nil && seen.insert(process.bundleID).inserted
        {
            sources.append(AudioSource(name: process.bundleID, displayName: process.name, bundleID: process.bundleID))
            labels.append("\(process.name) (\(process.bundleID))   ● playing now")
        }
        labels.append("Another app — type its bundle ID")
        guard let choice = Prompt.choose("Record from:", labels) else { return nil }
        if choice < sources.count { return sources[choice] }
        guard let typed = Prompt.ask("Bundle ID (see bootlegger --list-sources)"), !typed.isEmpty else { return nil }
        return try AudioSource.resolve(typed)
    }

    /// Returns the album file to use, or nil to record without one.
    static func chooseAlbum(outputRoot: URL) throws -> URL? {
        let choice = Prompt.choose(
            "Track list for this recording:",
            [
                "Use an album file I have written",
                "Paste a track list now",
                "Record without one (tag later with bootlegger apply)",
            ], default: 2)
        switch choice {
        case 0:
            while true {
                guard let path = Prompt.ask("Album file path"), !path.isEmpty else { return nil }
                let url = URL(fileURLWithPath: (path.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) as NSString)
                    .expandingTildeInPath)
                do {
                    _ = try AlbumFile.load(url)
                    return url
                } catch {
                    Log.error("\(error)")
                }
            }
        case 1:
            return try ImportCommand.run(
                inputPath: nil, outputPath: nil, defaultFolder: outputRoot.appendingPathComponent("Album Files"))
        default:
            return nil
        }
    }
}
