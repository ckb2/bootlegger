import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())

/// Records Music.app exactly as bootlegger always has.
func recordMusic(_ options: CommandLineOptions) throws -> Never {
    guard MusicClient.isMusicRunning else {
        Log.error("Music.app is not running — start it and try again.")
        exit(1)
    }

    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("bootlegger-\(ProcessInfo.processInfo.processIdentifier)")

    let recorder = try Recorder(
        options: .init(
            outputDirectory: options.outputDirectory,
            scratchDirectory: scratch,
            bitRate: options.bitRateKilobits * 1000,
            toleranceSeconds: options.toleranceSeconds,
            groupIntoFolders: options.groupIntoFolders,
            playlist: options.playlist,
            keepIncomplete: options.keepIncomplete,
            trimSilence: options.trimSilence,
            lookUpMissingTags: options.lookUpMissingTags,
            verbose: options.verbose))

    try recorder.start()
    Log.info("listening to Music.app — saving to \(options.outputDirectory.path)")
    Log.info("press Ctrl-C to stop")

    // Take over SIGINT so the song in progress is finished rather than truncated.
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    interrupt.setEventHandler {
        Log.info("stopping — finishing the current song…")
        recorder.stop()
        try? FileManager.default.removeItem(at: scratch)
        exit(0)
    }
    interrupt.resume()

    RunLoop.main.run()
    exit(0)
}

/// Records any other source into a session of clips, then tags them if an
/// album file was given.
func recordClips(_ options: CommandLineOptions, source: AudioSource, albumURL: URL?) throws -> Never {
    // Checked before anything is captured: a typo should not cost a recording.
    let album = try albumURL.map { try AlbumFile.load($0) }

    let processes = (try? AudioProcess.all()) ?? []
    let owned = processes.filter { source.owns($0.bundleID) }
    let tapIDs = source.tapBundleIDs(running: processes)
    if #unavailable(macOS 26.0), owned.isEmpty {
        throw BootleggerError.invalidArgument(
            "\(source.displayName) has not made any sound since it started, so Core Audio does not list it yet. "
                + "Start playback, then run bootlegger again.")
    }

    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("bootlegger-\(ProcessInfo.processInfo.processIdentifier)")
    var detector = GapDetector.Settings()
    detector.gapSeconds = options.gapSeconds ?? CommandLineOptions.defaultGapSeconds

    let recorder = try ClipRecorder(options: .init(
        source: source, tapBundleIDs: tapIDs, processObjects: owned.map(\.objectID),
        sessionsRoot: options.outputDirectory.appendingPathComponent("Sessions"),
        scratchDirectory: scratch, detector: detector, album: album, verbose: options.verbose))

    if options.verbose { Log.debug("tapping \(tapIDs.joined(separator: ", "))") }
    if source.isBrowser { Log.info(AudioSource.browserCaveat) }
    if let caveat = source.caveat { Log.info(caveat) }
    try recorder.start()
    Log.info("listening to \(source.displayName) — saving clips to \(recorder.session.url.path)")
    if let album {
        let lengths = album.hasAllLengths ? "with lengths" : "not all with lengths"
        Log.info("album: \(album.artist) — \(album.album), \(album.tracks.count) track(s), \(lengths)")
    }
    Log.info("a silence of \(String(format: "%g", detector.gapSeconds)) s or more starts a new clip; pausing counts too")
    Log.info("press Ctrl-C to stop")

    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    nonisolated(unsafe) var stopping = false
    interrupt.setEventHandler {
        // A second Ctrl-C (say, at the confirmation prompt) leaves straight away.
        // Every finished clip is already safe on disk.
        if stopping { exit(130) }
        stopping = true
        Log.info("stopping — saving the clip in progress…")
        recorder.stop()
        try? FileManager.default.removeItem(at: scratch)
        let session = recorder.session
        Log.info("\(session.record.clips.count) clip(s) in \(session.url.path)")

        guard album != nil else {
            Log.info("to name and tag them, write an album file (bootlegger template) and run:")
            Log.plain("  bootlegger apply \(TrackMatcher.shellQuoted(session.url.path)) --album <file>")
            exit(0)
        }
        do {
            let result = try AlbumApplier(
                session: session, album: try AlbumFile.load(session.albumURL ?? albumURL!),
                albumPath: session.albumURL?.path, outputRoot: options.outputDirectory,
                groupIntoFolders: options.groupIntoFolders, bitRate: options.bitRateKilobits * 1000,
                tolerance: options.toleranceSeconds
            ).run()
            exit(result == .mismatch ? 2 : 0)
        } catch {
            Log.error("\(error)")
            exit(1)
        }
    }
    interrupt.resume()
    RunLoop.main.run()
    exit(0)
}

do {
    let options = try CommandLineOptions.parse(arguments)
    Log.verbose = options.verbose

    switch options.command {
    case .listSources:
        try ListSourcesCommand.run()

    case let .template(path):
        try TemplateCommand.run(path: path)

    case let .importList(input, output):
        if try ImportCommand.run(inputPath: input, outputPath: output) == nil { exit(1) }

    case let .apply(path):
        let session = try Session.load(URL(fileURLWithPath: path))
        guard let albumURL = options.albumPath.map({ URL(fileURLWithPath: $0) }) ?? session.albumURL else {
            throw BootleggerError.invalidArgument(
                "this session has no album file of its own — give one with --album <file>")
        }
        let result = try AlbumApplier(
            session: session, album: try AlbumFile.load(albumURL), albumPath: albumURL.path,
            edits: options.edits, outputRoot: options.outputDirectory,
            groupIntoFolders: options.groupIntoFolders, bitRate: options.bitRateKilobits * 1000,
            tolerance: options.toleranceSeconds, assumeYes: options.assumeYes
        ).run()
        exit(result == .mismatch ? 2 : 0)

    case .record:
        var source: AudioSource
        var albumURL = options.albumPath.map { URL(fileURLWithPath: $0) }
        if let name = options.source {
            source = try AudioSource.resolve(name)
        } else if Prompt.isInteractive {
            guard let chosen = try SourceMenu.chooseSource() else { exit(1) }
            source = chosen
            if !source.isMusic, albumURL == nil {
                albumURL = try SourceMenu.chooseAlbum(outputRoot: options.outputDirectory)
            }
        } else {
            source = AudioSource.presets[0]
        }
        try options.checkFits(source)
        if source.isMusic { try recordMusic(options) }
        try recordClips(options, source: source, albumURL: albumURL)
    }
} catch {
    Log.error("\(error)")
    exit(1)
}
