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
        var bundleIdentifier: String
        /// A tap name shown in Audio MIDI Setup while the tap exists.
        var tapName: String = "bootlegger"
    }

    /// A block invoked on Core Audio's realtime thread for every captured slice.
    ///
    /// - Warning: Runs under realtime constraints. It must not allocate, lock,
    ///   or call into Objective-C. `RingBuffer.write` is the only thing we do here.
    typealias SinkBlock = (
        _ buffers: UnsafePointer<AudioBufferList>,
        _ frames: AVAudioFrameCount,
        _ hostTime: UInt64
    ) -> Void

    private(set) var streamDescription = AudioStreamBasicDescription()
    private(set) var format: AVAudioFormat!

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
            "create process tap for \(config.bundleIdentifier)")

        // The tap's format is decided by the driver, not by us: it matches the
        // stream the target app is feeding. Read it back rather than assuming.
        streamDescription = try tapID.read(kAudioTapPropertyFormat, name: "tap format")
        guard let format = AVAudioFormat(streamDescription: &streamDescription) else {
            throw BootleggerError.unsupportedTapFormat(streamDescription)
        }
        self.format = format

        let tapUID: String = try tapID.readString(kAudioTapPropertyUID, name: "tap UID")
        aggregateID = try makeAggregateDevice(tapUID: tapUID)

        log.info("Tap ready: \(format.sampleRate, privacy: .public) Hz, \(format.channelCount, privacy: .public) ch")
    }

    func start(sink: @escaping SinkBlock) throws {
        precondition(aggregateID != kAudioObjectUnknown, "start before prepare")
        guard !running else { return }

        try check(
            AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) {
                _, inInputData, inInputTime, _, _ in
                sink(
                    inInputData,
                    AVAudioFrameCount(inInputData.pointee.mBuffers.mDataByteSize)
                        / AVAudioFrameCount(max(1, self.streamDescription.mBytesPerFrame)),
                    inInputTime.pointee.mHostTime)
            },
            "create IOProc")

        try check(AudioDeviceStart(aggregateID, ioProcID), "start aggregate device")
        running = true
    }

    func stop() throws {
        if running, let ioProcID {
            AudioDeviceStop(aggregateID, ioProcID)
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
            description.bundleIDs = [config.bundleIdentifier]
            description.isProcessRestoreEnabled = true
        } else {
            let pid = try Self.processIdentifier(forBundleIdentifier: config.bundleIdentifier)
            description.processes = [try Self.audioProcessObject(for: pid)]
        }
        return description
    }

    private func makeAggregateDevice(tapUID: String) throws -> AudioObjectID {
        // The aggregate needs a real output device as its clock master; use whatever
        // the system is currently playing through.
        let outputDevice: AudioObjectID = try AudioObjectID.system.read(
            kAudioHardwarePropertyDefaultOutputDevice, name: "default output device")
        let outputUID = try outputDevice.readString(
            kAudioDevicePropertyDeviceUID, name: "output device UID")

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "bootlegger capture",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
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
