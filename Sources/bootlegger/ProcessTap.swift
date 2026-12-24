import AVFoundation
import AppKit
import CoreAudio
import Foundation
import OSLog

/// Captures the audio a single application sends to the output device.
///
/// macOS 14.2 added process taps: a tap object mixes one process's output into an
/// input stream, which becomes readable by aggregating it into a private device.
/// Nothing is routed through a virtual driver, playback is unaffected, and no
/// Screen Recording permission is involved — only the audio-capture TCC prompt.
final class ProcessTap {
    struct Configuration {
        /// Every bundle ID whose audio is captured, mixed together. Browsers play
        /// sound from helper processes, so a source is usually several of these.
        var bundleIdentifiers: [String]
        /// Core Audio process objects to tap on systems before macOS 26, where
        /// taps cannot target bundle IDs. Empty means: look up the first bundle
        /// ID's running app, as bootlegger always did for Music.
        var processObjects: [AudioObjectID] = []
        /// A tap name shown in Audio MIDI Setup while the tap exists.
        var tapName: String = "bootlegger"

        init(bundleIdentifier: String) {
            bundleIdentifiers = [bundleIdentifier]
        }

        init(bundleIdentifiers: [String], processObjects: [AudioObjectID]) {
            self.bundleIdentifiers = bundleIdentifiers
            self.processObjects = processObjects
        }

        var label: String { bundleIdentifiers.joined(separator: ", ") }
    }

    /// A block invoked on Core Audio's realtime thread for every captured slice of
    /// interleaved samples, always in `format`.
    ///
    /// - Warning: Runs under realtime constraints. It must not allocate, lock,
    ///   or call into Objective-C. `RingBuffer.write` is the only thing we do here.
    typealias SinkBlock = (_ samples: UnsafePointer<Float>, _ frames: Int) -> Void

    /// What the sink receives. Fixed by the first `prepare`, so it holds even if a
    /// later output device runs at another rate.
    private(set) var format: AVAudioFormat!
    /// The tap's own current format, which follows the output device.
    private var streamDescription = AudioStreamBasicDescription()

    /// Called on the main queue when the system's output device, or the tap's
    /// format, changes.
    var onOutputChange: (() -> Void)?
    private var sink: SinkBlock?
    private var isWatchingOutput = false

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var running = false

    private let config: Configuration
    private let log = Logger(subsystem: "io.ckb.bootlegger", category: "ProcessTap")

    init(configuration: Configuration) {
        self.config = configuration
    }

    deinit { try? stop() }

    // MARK: - Lifecycle

    func prepare() throws {
        precondition(tapID == kAudioObjectUnknown, "ProcessTap.prepare called twice")

        let description = try makeTapDescription()
        try check(
            AudioHardwareCreateProcessTap(description, &tapID),
            "create process tap for \(config.label)")

        // The tap's format is decided by the driver, not by us: it matches the
        // stream the target app is feeding. Read it back rather than assuming.
        streamDescription = try tapID.read(kAudioTapPropertyFormat, name: "tap format")
        guard let format = AVAudioFormat(streamDescription: &streamDescription) else {
            throw BootleggerError.unsupportedTapFormat(streamDescription)
        }
        if self.format == nil { self.format = format }

        let tapUID: String = try tapID.readString(kAudioTapPropertyUID, name: "tap UID")
        aggregateID = try makeAggregateDevice(tapUID: tapUID)
        try watchForOutputChanges()

        log.info("Tap ready: \(format.sampleRate, privacy: .public) Hz, \(format.channelCount, privacy: .public) ch")
    }

    func start(sink: @escaping SinkBlock) throws {
        precondition(aggregateID != kAudioObjectUnknown, "start before prepare")
        guard !running else { return }
        self.sink = sink

        let channels = Int(streamDescription.mChannelsPerFrame)
        guard channels == Int(format.channelCount) else {
            throw BootleggerError.unsupportedTapFormat(streamDescription)
        }
        let resampler =
            streamDescription.mSampleRate == format.sampleRate
            ? nil
            : try Resampler(
                from: streamDescription.mSampleRate, to: format.sampleRate, channels: channels)

        try check(
            AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) {
                _, inInputData, _, _, _ in
                let buffer = inInputData.pointee.mBuffers
                guard let data = buffer.mData else { return }
                let samples = UnsafePointer(data.assumingMemoryBound(to: Float.self))
                let frames = Int(buffer.mDataByteSize) / (channels * MemoryLayout<Float>.size)
                if let resampler {
                    let converted = resampler.convert(samples, frames: frames)
                    if converted.frames > 0 { sink(converted.samples, converted.frames) }
                } else {
                    sink(samples, frames)
                }
            },
            "create IOProc")

        try check(AudioDeviceStart(aggregateID, ioProcID), "start aggregate device")
        running = true
    }

    /// Whether the tap's format has moved on from the one capture was set up for.
    var formatIsStale: Bool {
        guard tapID != kAudioObjectUnknown,
            let current: AudioStreamBasicDescription = try? tapID.read(
                kAudioTapPropertyFormat, name: "tap format")
        else { return true }
        return current.mSampleRate != streamDescription.mSampleRate
            || current.mChannelsPerFrame != streamDescription.mChannelsPerFrame
    }

    /// Rebuilds the tap around the current output device and carries on feeding the
    /// same sink in the same format. Audio played meanwhile is lost.
    func reconnect() throws {
        guard let sink else { return }
        try stop()
        do {
            try prepare()
            try start(sink: sink)
        } catch {
            // Leave nothing half-built, so that a retry starts clean.
            try? stop()
            throw error
        }
    }

    private func watchForOutputChanges() throws {
        let notify: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onOutputChange?() }
        // The tap is new each time, and its listener goes away with it.
        var format = AudioObjectID.address(kAudioTapPropertyFormat)
        try check(
            AudioObjectAddPropertyListenerBlock(tapID, &format, .main, notify), "watch tap format")
        guard !isWatchingOutput else { return }
        var output = AudioObjectID.address(kAudioHardwarePropertyDefaultOutputDevice)
        try check(
            AudioObjectAddPropertyListenerBlock(.system, &output, .main, notify),
            "watch output device")
        isWatchingOutput = true
    }

    func stop() throws {
        if let ioProcID {
            if running { AudioDeviceStop(aggregateID, ioProcID) }
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            self.ioProcID = nil
            running = false
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    // MARK: - Construction

    private func makeTapDescription() throws -> CATapDescription {
        let description = CATapDescription()
        description.name = config.tapName
        description.uuid = UUID()
        // A private tap is visible only to us, so it never shows up as a capture
        // device for other apps and cannot be accidentally reused.
        description.isPrivate = true
        // Unmuted: Music keeps playing out of the speakers while we record.
        description.muteBehavior = .unmuted
        description.isMono = false
        description.isMixdown = true
        description.isExclusive = false

        if #available(macOS 26.0, *) {
            // Targeting by bundle ID lets the tap survive Music.app quitting and
            // relaunching, which a PID-based tap cannot do.
            description.bundleIDs = config.bundleIdentifiers
            description.isProcessRestoreEnabled = true
        } else if !config.processObjects.isEmpty {
            description.processes = config.processObjects
        } else {
            let pid = try Self.processIdentifier(forBundleIdentifier: config.bundleIdentifiers[0])
            description.processes = [try Self.audioProcessObject(for: pid)]
        }
        return description
    }

    private func makeAggregateDevice(tapUID: String) throws -> AudioObjectID {
        // Deliberately contains no output device. The tap supplies its own clock, and
        // tying capture to a device would end it when that device is unplugged.
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "bootlegger capture",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                ]
            ],
        ]

        var deviceID = AudioObjectID(kAudioObjectUnknown)
        try check(
            AudioHardwareCreateAggregateDevice(description as CFDictionary, &deviceID),
            "create aggregate device")
        return deviceID
    }

    // MARK: - Process lookup (pre-macOS 26 path)

    static func processIdentifier(forBundleIdentifier bundleID: String) throws -> pid_t {
        guard
            let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first
        else { throw BootleggerError.appNotRunning(bundleID) }
        return app.processIdentifier
    }

    private static func audioProcessObject(for pid: pid_t) throws -> AudioObjectID {
        var pid = pid
        return try withUnsafeBytes(of: &pid) { qualifier in
            try AudioObjectID.system.read(
                kAudioHardwarePropertyTranslatePIDToProcessObject,
                qualifier: qualifier,
                as: AudioObjectID.self,
                name: "translate PID to audio process")
        }
    }
}
