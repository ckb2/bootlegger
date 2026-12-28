import AppKit
import CoreAudio
import Foundation

/// A process Core Audio knows about: anything that has opened an audio
/// connection since it started, whether or not it is playing now.
struct AudioProcess: Equatable {
    var objectID: AudioObjectID
    var pid: pid_t
    var bundleID: String
    var name: String
    /// Sending audio to an output device right now.
    var isPlaying: Bool

    /// Every process Core Audio currently lists.
    static func all() throws -> [AudioProcess] {
        let bytes = try AudioObjectID.system.readBytes(
            kAudioHardwarePropertyProcessObjectList, name: "audio process list")
        let ids = bytes.withUnsafeBytes { Array($0.bindMemory(to: AudioObjectID.self)) }
        return ids.compactMap { id in
            guard let pid: pid_t = try? id.read(kAudioProcessPropertyPID, name: "process PID") else {
                return nil
            }
            let bundleID = (try? id.readString(kAudioProcessPropertyBundleID, name: "process bundle ID")) ?? ""
            let running: UInt32 = (try? id.read(kAudioProcessPropertyIsRunningOutput, name: "process output")) ?? 0
            return AudioProcess(
                objectID: id, pid: pid, bundleID: bundleID, name: Self.name(of: pid), isPlaying: running != 0)
        }
    }

    static func name(of pid: pid_t) -> String {
        if let name = NSRunningApplication(processIdentifier: pid)?.localizedName { return name }
        var buffer = [UInt8](repeating: 0, count: 1024)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        if length > 0 { return String(decoding: buffer.prefix(Int(length)), as: UTF8.self) }
        return "pid \(pid)"
    }
}

/// What to record: Music.app, a browser, or any app by bundle ID.
struct AudioSource: Equatable {
    /// The short name for `--source`, or the bundle ID for a custom source.
    var name: String
    var displayName: String
    /// The app's own bundle ID. Processes whose bundle ID starts with this and
    /// a dot (its helpers) belong to it too.
    var bundleID: String
    /// Further bundle IDs known to carry the app's audio. Tapped even before
    /// they appear in Core Audio's list, since on macOS 26 and later the tap is
    /// set up by bundle ID and picks them up when they start.
    var helpers: [String] = []
    /// Shown with `--list-sources` and when recording starts.
    var caveat: String?

    var isMusic: Bool { bundleID == MusicClient.bundleIdentifier }

    /// The presets offered by `--source` and the menu, in menu order.
    static let presets: [AudioSource] = [
        AudioSource(name: "music", displayName: "Music.app", bundleID: "com.apple.Music"),
        AudioSource(
            name: "chrome", displayName: "Google Chrome", bundleID: "com.google.Chrome",
            helpers: ["com.google.Chrome.helper", "com.google.Chrome.helper.renderer"]),
        AudioSource(
            name: "safari", displayName: "Safari", bundleID: "com.apple.Safari",
            helpers: ["com.apple.WebKit.GPU", "com.apple.WebKit.WebContent"],
            caveat: "Safari plays audio through WebKit's shared GPU process, which other apps that "
                + "show web pages (Mail, App Store, help viewers…) also use. Their sounds are recorded too."),
        AudioSource(
            name: "firefox", displayName: "Firefox", bundleID: "org.mozilla.firefox",
            helpers: ["org.mozilla.plugincontainer"]),
        AudioSource(
            name: "edge", displayName: "Microsoft Edge", bundleID: "com.microsoft.edgemac",
            helpers: ["com.microsoft.edgemac.helper", "com.microsoft.edgemac.helper.renderer"]),
        AudioSource(
            name: "brave", displayName: "Brave", bundleID: "com.brave.Browser",
            helpers: ["com.brave.Browser.helper", "com.brave.Browser.helper.renderer"]),
    ]

    /// Every browser tap captures the whole browser, not one tab.
    static let browserCaveat =
        "The whole browser is recorded, not one tab: mute or close other tabs that make sound."

    static func resolve(_ text: String) throws -> AudioSource {
        let lowered = text.lowercased()
        if let preset = presets.first(where: { $0.name == lowered }) { return preset }
        // Anything that looks like a reverse-DNS bundle ID.
        if text.contains("."), !text.contains(" "), !text.hasPrefix("."), !text.hasSuffix(".") {
            if let preset = presets.first(where: { $0.bundleID == text }) { return preset }
            return AudioSource(name: text, displayName: text, bundleID: text)
        }
        throw BootleggerError.invalidArgument(
            "unknown source “\(text)” — use "
                + presets.map(\.name).joined(separator: ", ")
                + ", or a bundle ID such as com.spotify.client (see --list-sources)")
    }

    func owns(_ bundleID: String) -> Bool {
        bundleID == self.bundleID || bundleID.hasPrefix(self.bundleID + ".") || helpers.contains(bundleID)
    }

    var isBrowser: Bool { ["chrome", "safari", "firefox", "edge", "brave"].contains(name) }

    /// The bundle IDs to tap: the app, its known helpers, and any process now
    /// listed by Core Audio that belongs to it.
    func tapBundleIDs(running processes: [AudioProcess]) -> [String] {
        var ids = [bundleID] + helpers
        for process in processes where owns(process.bundleID) && !ids.contains(process.bundleID) {
            ids.append(process.bundleID)
        }
        return ids
    }

    /// The preset or custom source a process would be recorded with.
    static func source(for process: AudioProcess) -> AudioSource? {
        presets.first { $0.owns(process.bundleID) }
    }
}
