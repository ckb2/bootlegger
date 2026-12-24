import AppKit
import Foundation

/// Talks to Music.app over Apple Events using pre-compiled scripts.
///
/// Scripts are compiled once and reused, which is what keeps the position query
/// on the hot path down to single-digit milliseconds; spawning `osascript`
/// instead would cost ~80 ms and blur every cut. Asking for the full property
/// set costs ~150 ms, so that query is deliberately kept off the critical path.
///
/// `NSAppleScript` is not thread-safe, so every call is funnelled through one
/// serial queue.
final class MusicClient: @unchecked Sendable {
    static let bundleIdentifier = "com.apple.Music"

    /// Checked before anything else: every downstream failure mode is far more
    /// confusing than "Music isn't running".
    static var isMusicRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty
    }

    private let queue = DispatchQueue(label: "io.ckb.bootlegger.music-client")
    private let positionScript: NSAppleScript
    private let stateScript: NSAppleScript
    private let detailScript: NSAppleScript
    private let artworkScript: NSAppleScript

    init() throws {
        func compile(_ source: String) throws -> NSAppleScript {
            guard let script = NSAppleScript(source: source) else {
                throw BootleggerError.appleScript("could not create script")
            }
            var error: NSDictionary?
            script.compileAndReturnError(&error)
            if let error { throw BootleggerError.appleScript(Self.message(from: error)) }
            return script
        }

        positionScript = try compile(
            #"tell application "Music" to get player position"#)

        stateScript = try compile(
            #"tell application "Music" to get player state as text"#)

        detailScript = try compile(
            """
            tell application "Music"
              if player state is stopped then return {}
              set t to current track
              return {(name of t), (artist of t), (album artist of t), (album of t), \
            (genre of t), (composer of t), (year of t), (track number of t), \
            (track count of t), (disc number of t), (disc count of t), \
            (duration of t), (persistent ID of t)}
            end tell
            """)

        artworkScript = try compile(
            """
            tell application "Music"
              if player state is stopped then return missing value
              set t to current track
              if (count of artworks of t) is 0 then return missing value
              return raw data of artwork 1 of t
            end tell
            """)
    }

    /// Seconds into the current track. The fast query — safe to call on a boundary.
    func playerPosition() throws -> TimeInterval {
        try queue.sync {
            let descriptor = try run(positionScript)
            return descriptor.doubleValue
        }
    }

    /// Whether Music is playing, paused or stopped right now.
    func playerState() -> PlayerEvent.State? {
        try? queue.sync {
            let raw = try run(stateScript).stringValue ?? ""
            switch raw.lowercased() {
            case "playing": return PlayerEvent.State.playing
            case "paused": return PlayerEvent.State.paused
            default: return PlayerEvent.State.stopped
            }
        }
    }

    /// The full property set for whatever is playing, including the fields the
    /// `playerInfo` notification leaves out. Costs ~150 ms, so call it only once
    /// the boundary has already been anchored by `playerPosition`.
    func currentTrack() -> TrackMetadata? {
        try? queue.sync {
            let descriptor = try run(detailScript)
            guard descriptor.numberOfItems >= 13 else { return nil }
            func string(_ index: Int) -> String {
                descriptor.atIndex(index)?.stringValue ?? ""
            }
            func integer(_ index: Int) -> Int {
                Int(descriptor.atIndex(index)?.int32Value ?? 0)
            }

            var track = TrackMetadata()
            track.title = string(1)
            track.artist = string(2)
            track.albumArtist = string(3)
            track.album = string(4)
            track.genre = string(5)
            track.composer = string(6)
            track.year = integer(7)
            track.trackNumber = integer(8)
            track.trackCount = integer(9)
            track.discNumber = integer(10)
            track.discCount = integer(11)
            track.duration = descriptor.atIndex(12)?.doubleValue ?? 0
            track.persistentID = string(13)
            return track
        }
    }

    func artwork() -> TrackMetadata.Artwork? {
        try? queue.sync {
            let descriptor = try run(artworkScript)
            return TrackMetadata.Artwork(data: descriptor.data)
        }
    }

    private func run(_ script: NSAppleScript) throws -> NSAppleEventDescriptor {
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error { throw BootleggerError.appleScript(Self.message(from: error)) }
        return result
    }

    private static func message(from error: NSDictionary) -> String {
        let text = error[NSAppleScript.errorMessage] as? String ?? "unknown error"
        guard let code = error[NSAppleScript.errorNumber] as? Int else { return text }
        if code == -1743 {
            return
                "\(text) — grant Automation access for Music.app in "
                + "System Settings ▸ Privacy & Security ▸ Automation."
        }
        return "\(text) (\(code))"
    }
}
