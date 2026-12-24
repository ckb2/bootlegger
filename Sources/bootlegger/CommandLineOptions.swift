import Foundation

/// Hand-rolled argument parsing. The option set is small and staying free of
/// package dependencies keeps `swift build` working with no network.
struct CommandLineOptions {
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

    static let usage = """
        bootlegger — record each song Music.app plays into a tagged file

        USAGE
          bootlegger [options]

        OPTIONS
          -o, --output <dir>     Where songs are written (default: ~/Music/Bootlegger)
          -b, --bitrate <kbps>   AAC bitrate (default: 256)
          -t, --tolerance <sec>  How far a recording may fall short of the track's
                                 reported length before it counts as incomplete
                                 and is discarded (default: 3)
          -p, --playlist <name>  Write into one folder of this name, numbered in
                                 the order recorded instead of by album
              --flat             Write into one folder instead of Artist/Album/
              --keep-incomplete  Save skipped or scrubbed tracks instead of
                                 discarding them
              --no-trim          Do not trim silence from the head and tail
              --no-lookup        Do not look up missing track numbers and years online
          -v, --verbose          Log pauses, seeks and boundary decisions
          -h, --help             Show this message

        Press Ctrl-C to stop. The song in progress is finished and flushed first.
        """

    static func parse(_ arguments: [String]) throws -> CommandLineOptions {
        var options = CommandLineOptions()
        var index = 0

        func nextValue(_ flag: String) throws -> String {
            index += 1
            guard index < arguments.count else {
                throw BootleggerError.invalidArgument("\(flag) needs a value")
            }
            return arguments[index]
        }

        while index < arguments.count {
            switch arguments[index] {
            case "-o", "--output":
                options.outputDirectory = URL(
                    fileURLWithPath: (try nextValue("--output") as NSString).expandingTildeInPath)
            case "-b", "--bitrate":
                let raw = try nextValue("--bitrate")
                guard let value = Int(raw), value >= 32, value <= 320 else {
                    throw BootleggerError.invalidArgument("bitrate must be 32–320, got “\(raw)”")
                }
                options.bitRateKilobits = value
            case "-t", "--tolerance":
                let raw = try nextValue("--tolerance")
                guard let value = Double(raw), value >= 0 else {
                    throw BootleggerError.invalidArgument("tolerance must be ≥ 0, got “\(raw)”")
                }
                options.toleranceSeconds = value
            case "-p", "--playlist":
                let name = try nextValue("--playlist")
                guard !name.trimmingCharacters(in: .whitespaces).isEmpty, !name.hasPrefix("-") else {
                    throw BootleggerError.invalidArgument("--playlist needs a name, got “\(name)”")
                }
                options.playlist = name
            case "--flat":
                options.groupIntoFolders = false
            case "--keep-incomplete":
                options.keepIncomplete = true
            case "--no-trim":
                options.trimSilence = false
            case "--no-lookup":
                options.lookUpMissingTags = false
            case "-v", "--verbose":
                options.verbose = true
            case "-h", "--help":
                print(usage)
                exit(0)
            case let unknown:
                throw BootleggerError.invalidArgument(
                    "unknown option “\(unknown)” — run with --help")
            }
            index += 1
        }
        if options.playlist != nil, !options.groupIntoFolders {
            throw BootleggerError.invalidArgument("use either --playlist or --flat, not both")
        }
        return options
    }
}
