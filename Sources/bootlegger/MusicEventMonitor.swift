import Foundation

/// One state change reported by Music.app, pinned to a point on the recorder's
/// own clock.
struct PlayerEvent {
    enum State: String {
        case playing = "Playing"
        case paused = "Paused"
        case stopped = "Stopped"
    }

    var state: State
    /// What the notification told us. Missing fields get filled in later.
    var metadata: TrackMetadata
    /// Frame the recorder had captured when the event was pinned.
    var frame: Int64
    /// Seconds into the track at that same instant.
    var position: TimeInterval

    /// Where this track began on the recorder's timeline.
    func trackStartFrame(sampleRate: Double) -> Int64 {
        frame - Int64(position * sampleRate)
    }
}

/// Watches Music.app's `playerInfo` broadcast.
///
/// The notification itself arrives an unpredictable amount of time after the
/// event it describes, so its arrival time is useless as a cut point. Instead we
/// immediately ask Music how far into the track it is and pin that answer to the
/// recorder's frame counter — latency in the notification cancels out, because
/// the position has advanced by exactly the same amount.
///
/// Every callback is delivered on the main queue, which is what makes the
/// unchecked `Sendable` conformance safe: the handler never runs concurrently.
final class MusicEventMonitor: @unchecked Sendable {
    static let notificationName = Notification.Name("com.apple.Music.playerInfo")

    private let music: MusicClient
    private let currentFrame: @Sendable () -> Int64
    private let handler: @Sendable (PlayerEvent) -> Void
    private var observer: NSObjectProtocol?

    init(
        music: MusicClient,
        currentFrame: @escaping @Sendable () -> Int64,
        handler: @escaping @Sendable (PlayerEvent) -> Void
    ) {
        self.music = music
        self.currentFrame = currentFrame
        self.handler = handler
    }

    deinit { stop() }

    func start() {
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Self.notificationName, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self, let info = notification.userInfo else { return }
            self.handler(self.makeEvent(from: info))
        }
    }

    func stop() {
        if let observer {
            DistributedNotificationCenter.default().removeObserver(observer)
            self.observer = nil
        }
    }

    private func makeEvent(from info: [AnyHashable: Any]) -> PlayerEvent {
        // Bracket the position query with frame reads; the true sampling instant
        // is somewhere between the two, so the midpoint is the best estimate.
        let before = currentFrame()
        let position = (try? music.playerPosition()) ?? 0
        let after = currentFrame()

        var metadata = TrackMetadata()
        metadata.title = info["Name"] as? String ?? ""
        metadata.artist = info["Artist"] as? String ?? ""
        metadata.album = info["Album"] as? String ?? ""
        metadata.composer = info["Composer"] as? String ?? ""
        metadata.genre = info["Genre"] as? String ?? ""
        if let milliseconds = info["Total Time"] as? NSNumber {
            metadata.duration = milliseconds.doubleValue / 1000
        }

        let state = PlayerEvent.State(rawValue: info["Player State"] as? String ?? "") ?? .stopped
        return PlayerEvent(
            state: state, metadata: metadata,
            frame: (before + after) / 2, position: position)
    }
}
