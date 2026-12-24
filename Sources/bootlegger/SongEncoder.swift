import AVFoundation
import Foundation

/// Encodes a slice of the scratch tape to a tagged AAC `.m4a`.
///
/// `AVAssetWriter` handles both jobs in one pass: it encodes the LPCM we feed it
/// and writes the iTunes metadata atoms, so there is no separate tagging export.
struct SongEncoder {
    var bitRate: Int = 256_000
    /// Write 24-bit Apple Lossless instead of AAC. Used for session clips, which
    /// are the master copy every tagged file is later made from.
    var lossless = false

    func write(
        _ audio: SongAudio,
        from tape: ScratchTape,
        metadata: TrackMetadata,
        to url: URL
    ) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        writer.metadata = MetadataTagger.items(for: metadata)

        let settings: [String: Any] =
            lossless
            ? [
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVSampleRateKey: tape.sampleRate,
                AVNumberOfChannelsKey: tape.channels,
                AVEncoderBitDepthHintKey: 24,
            ]
            : [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: tape.sampleRate,
                AVNumberOfChannelsKey: tape.channels,
                AVEncoderBitRateKey: bitRate,
            ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw BootleggerError.encoder("writer rejected the audio input")
        }
        writer.add(input)

        guard writer.startWriting() else {
            throw BootleggerError.encoder(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let formatDescription = try makeFormatDescription(tape: tape)
        let chunkFrames = Int64(tape.sampleRate)  // one second per append
        var presentationFrame: Int64 = 0

        for range in audio.trimmedRanges {
            var cursor = range.lowerBound
            while cursor < range.upperBound {
                let end = min(cursor + chunkFrames, range.upperBound)
                let samples = try tape.read(frames: cursor..<end)

                let sampleBuffer = try makeSampleBuffer(
                    samples: samples,
                    frameCount: Int(end - cursor),
                    formatDescription: formatDescription,
                    presentationTime: CMTime(
                        value: presentationFrame, timescale: CMTimeScale(tape.sampleRate)))

                try waitUntilReady(input, writer: writer)
                guard input.append(sampleBuffer) else {
                    throw BootleggerError.encoder(
                        writer.error?.localizedDescription ?? "sample append failed")
                }
                presentationFrame += end - cursor
                cursor = end
            }
        }

        input.markAsFinished()

        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()

        guard writer.status == .completed else {
            throw BootleggerError.encoder(
                writer.error?.localizedDescription ?? "writer ended in state \(writer.status.rawValue)")
        }
    }

    private func waitUntilReady(_ input: AVAssetWriterInput, writer: AVAssetWriter) throws {
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else {
                throw BootleggerError.encoder(
                    writer.error?.localizedDescription ?? "writer stopped while encoding")
            }
            usleep(2000)
        }
    }

    private func makeFormatDescription(tape: ScratchTape) throws -> CMAudioFormatDescription {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: tape.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(tape.channels * MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(tape.channels * MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(tape.channels),
            mBitsPerChannel: 32,
            mReserved: 0)

        var formatDescription: CMAudioFormatDescription?
        try check(
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd,
                layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                extensions: nil, formatDescriptionOut: &formatDescription),
            "create audio format description")
        guard let formatDescription else {
            throw BootleggerError.encoder("no format description")
        }
        return formatDescription
    }

    private func makeSampleBuffer(
        samples: [Float], frameCount: Int,
        formatDescription: CMAudioFormatDescription, presentationTime: CMTime
    ) throws -> CMSampleBuffer {
        let byteCount = samples.count * MemoryLayout<Float>.size

        var blockBuffer: CMBlockBuffer?
        try check(
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: byteCount, flags: 0, blockBufferOut: &blockBuffer),
            "create block buffer")
        guard let blockBuffer else { throw BootleggerError.encoder("no block buffer") }

        try samples.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Void in
            try check(
                CMBlockBufferReplaceDataBytes(
                    with: raw.baseAddress!, blockBuffer: blockBuffer,
                    offsetIntoDestination: 0, dataLength: byteCount),
                "fill block buffer")
        }

        var sampleBuffer: CMSampleBuffer?
        try check(
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: blockBuffer,
                formatDescription: formatDescription, sampleCount: CMItemCount(frameCount),
                presentationTimeStamp: presentationTime,
                packetDescriptions: nil, sampleBufferOut: &sampleBuffer),
            "create sample buffer")
        guard let sampleBuffer else { throw BootleggerError.encoder("no sample buffer") }
        return sampleBuffer
    }
}
