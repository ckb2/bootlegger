import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())

do {
    let options = try CommandLineOptions.parse(arguments)
    Log.verbose = options.verbose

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
} catch {
    Log.error("\(error)")
    exit(1)
}
