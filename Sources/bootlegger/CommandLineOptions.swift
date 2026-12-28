import Foundation

/// Hand-rolled argument parsing. The option set is small and staying free of
/// package dependencies keeps `swift build` working with no network.
struct CommandLineOptions {
    enum Command: Equatable {
        case record
        case listSources
        case template(path: String?)
        case importList(input: String?, output: String?)
        case apply(session: String)
    }

    var command = Command.record
    var outputDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Music/Bootlegger")
    var bitRateKilobits = 256
    var toleranceSeconds = 3.0
    var groupIntoFolders = true
    var playlist: String?
    var keepIncomplete = false
    var trimSilence = true
    var lookUpMissingTags = true
    var verbose = false

    /// `--source`; nil means ask (in a terminal) or Music.
    var source: String?
    /// `--gap`; nil means the default.
    var gapSeconds: Double?
    var albumPath: String?
    var edits: [TrackMatcher.Edit] = []
    var assumeYes = false

    static let defaultGapSeconds = 1.5

    /// Options given on the command line, to reject the ones a mode ignores.
    private(set) var given: Set<String> = []

    static let usage = """
        bootlegger — record what an app plays into tagged files

        USAGE
          bootlegger [options]                    record (asks for a source in a terminal)
          bootlegger --list-sources               show apps Core Audio knows, and which are playing
          bootlegger template [file]              write a blank album file (default: album.txt)
          bootlegger import [file] [-o out.txt]   turn a pasted or saved track list into an album file
          bootlegger apply <session> [options]    tag a recorded session, again if need be

        RECORDING OPTIONS
              --source <name>    music, chrome, safari, firefox, edge, brave, or any bundle ID
                                 (default: a menu in a terminal, otherwise music)
          -o, --output <dir>     Where files are written (default: ~/Music/Bootlegger)
          -b, --bitrate <kbps>   AAC bitrate of tagged files (default: 256)
          -t, --tolerance <sec>  How far a recording may fall short of a Music track's
                                 length, or differ from a listed length (default: 3)
              --flat             Write into one folder instead of Artist/Album/
          -v, --verbose          Log more detail
          -h, --help             Show this message

        MUSIC.APP ONLY (--source music)
          -p, --playlist <name>  Write into one folder of this name, numbered in
                                 the order recorded instead of by album
              --keep-incomplete  Save skipped or scrubbed tracks instead of
                                 discarding them
              --no-trim          Do not trim silence from the head and tail
              --no-lookup        Do not look up missing track numbers and years online

        OTHER SOURCES (browsers, any bundle ID)
              --gap <sec>        Silence that starts a new clip (default: 1.5)
              --album <file>     Album file naming the tracks; checked before recording.
                                 Without one, clips are kept for `bootlegger apply` later.

        APPLY OPTIONS
              --album <file>     Album file (default: the copy saved in the session)
              --join <A+B>       Treat neighbouring clips as one track, e.g. --join 3+4
              --skip <N>         Leave clip N out
              --split <N@m:ss>   Cut clip N at that time, e.g. --split 5@3:42
              --yes              Tag without asking, even if some tracks have no length
          and -o, -b, -t, --flat as above. Edits may be repeated.

        Press Ctrl-C to stop recording. The song or clip in progress is saved first.
        """

    static func parse(_ arguments: [String]) throws -> CommandLineOptions {
        var options = CommandLineOptions()
        var arguments = arguments
        var positional: [String] = []

        switch arguments.first {
        case "template", "import", "apply":
            let name = arguments.removeFirst()
            options.command = name == "template" ? .template(path: nil)
                : name == "import" ? .importList(input: nil, output: nil) : .apply(session: "")
        default: break
        }

        var index = 0
        func nextValue(_ flag: String) throws -> String {
            index += 1
            guard index < arguments.count else {
                throw BootleggerError.invalidArgument("\(flag) needs a value")
            }
            return arguments[index]
        }

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "-o", "--output":
                options.given.insert("--output")
                let value = try nextValue(argument)
                if case let .importList(input, _) = options.command {
                    options.command = .importList(input: input, output: value)
                } else {
                    options.outputDirectory = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
                }
            case "-b", "--bitrate":
                options.given.insert("--bitrate")
                let raw = try nextValue("--bitrate")
                guard let value = Int(raw), value >= 32, value <= 320 else {
                    throw BootleggerError.invalidArgument("bitrate must be 32–320, got “\(raw)”")
                }
                options.bitRateKilobits = value
            case "-t", "--tolerance":
                options.given.insert("--tolerance")
                let raw = try nextValue("--tolerance")
                guard let value = Double(raw), value >= 0 else {
                    throw BootleggerError.invalidArgument("tolerance must be ≥ 0, got “\(raw)”")
                }
                options.toleranceSeconds = value
            case "-p", "--playlist":
                options.given.insert("--playlist")
                let name = try nextValue("--playlist")
                guard !name.trimmingCharacters(in: .whitespaces).isEmpty, !name.hasPrefix("-") else {
                    throw BootleggerError.invalidArgument("--playlist needs a name, got “\(name)”")
                }
                options.playlist = name
            case "--flat":
                options.given.insert(argument)
                options.groupIntoFolders = false
            case "--keep-incomplete":
                options.given.insert(argument)
                options.keepIncomplete = true
            case "--no-trim":
                options.given.insert(argument)
                options.trimSilence = false
            case "--no-lookup":
                options.given.insert(argument)
                options.lookUpMissingTags = false
            case "-v", "--verbose":
                options.verbose = true
            case "-h", "--help":
                print(usage)
                exit(0)
            case "--list-sources":
                options.given.insert(argument)
                options.command = .listSources
            case "--source":
                options.given.insert(argument)
                options.source = try nextValue(argument)
            case "--gap":
                options.given.insert(argument)
                let raw = try nextValue(argument)
                guard let value = Double(raw), value >= 0.2, value <= 60 else {
                    throw BootleggerError.invalidArgument("--gap must be 0.2–60 seconds, got “\(raw)”")
                }
                options.gapSeconds = value
            case "--album":
                options.given.insert(argument)
                options.albumPath = (try nextValue(argument) as NSString).expandingTildeInPath
            case "--join":
                options.given.insert(argument)
                options.edits.append(try .parseJoin(try nextValue(argument)))
            case "--skip":
                options.given.insert(argument)
                options.edits.append(try .parseSkip(try nextValue(argument)))
            case "--split":
                options.given.insert(argument)
                options.edits.append(try .parseSplit(try nextValue(argument)))
            case "--yes":
                options.given.insert(argument)
                options.assumeYes = true
            case let other where other.hasPrefix("-") && other.count > 1:
                throw BootleggerError.invalidArgument("unknown option “\(other)” — run with --help")
            case let other:
                positional.append(other)
            }
            index += 1
        }

        try options.check(positional: positional)
        return options
    }

    private mutating func check(positional: [String]) throws {
        func allow(_ allowed: Set<String>, for mode: String) throws {
            if let bad = given.subtracting(allowed).sorted().first {
                throw BootleggerError.invalidArgument("\(bad) cannot be used with \(mode)")
            }
        }
        func atMost(_ count: Int, _ mode: String) throws {
            if positional.count > count {
                throw BootleggerError.invalidArgument("unexpected “\(positional[count])” for \(mode) — run with --help")
            }
        }

        switch command {
        case .record:
            try atMost(0, "recording")
            try allow(Self.recordingOptions, for: "recording")
            if playlist != nil, !groupIntoFolders {
                throw BootleggerError.invalidArgument("use either --playlist or --flat, not both")
            }
        case .listSources:
            try atMost(0, "--list-sources")
            try allow(["--list-sources"], for: "--list-sources")
        case .template:
            try atMost(1, "template")
            try allow([], for: "template")
            command = .template(path: positional.first)
        case let .importList(_, output):
            try atMost(1, "import")
            try allow(["--output"], for: "import")
            command = .importList(input: positional.first, output: output)
        case .apply:
            guard let session = positional.first else {
                throw BootleggerError.invalidArgument("apply needs a session folder — run with --help")
            }
            try atMost(1, "apply")
            try allow(
                ["--album", "--join", "--skip", "--split", "--yes", "--output", "--bitrate", "--tolerance", "--flat"],
                for: "apply")
            command = .apply(session: (session as NSString).expandingTildeInPath)
        }
    }

    static let recordingOptions: Set<String> = [
        "--output", "--bitrate", "--tolerance", "--flat", "--playlist", "--keep-incomplete", "--no-trim",
        "--no-lookup", "--source", "--gap", "--album",
    ]
    static let musicOnlyOptions: Set<String> = ["--playlist", "--keep-incomplete", "--no-trim", "--no-lookup"]
    static let otherSourceOptions: Set<String> = ["--gap", "--album"]

    /// Once the source is known: rejects options that would be ignored.
    func checkFits(_ source: AudioSource) throws {
        if source.isMusic {
            if let bad = given.intersection(Self.otherSourceOptions).sorted().first {
                throw BootleggerError.invalidArgument(
                    "\(bad) is for other sources — Music.app recordings are split and tagged from Music itself")
            }
        } else if let bad = given.intersection(Self.musicOnlyOptions).sorted().first {
            throw BootleggerError.invalidArgument("\(bad) only works with --source music")
        }
    }
}
