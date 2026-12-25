import AudioToolbox

/// Converts interleaved float audio from one sample rate to another, a slice at a
/// time, keeping its state between slices so that the joins are seamless.
///
/// Used when the output device changes to one with a different rate part way
/// through a session: the scratch tape has a single rate for its whole life.
/// All buffers are allocated up front because it runs on the realtime thread.
final class Resampler {
    private struct Input {
        var data: UnsafePointer<Float>?
        var frames: UInt32
        var channels: UInt32
    }

    /// Tells the converter "nothing more for now" as opposed to end of stream.
    private static let drained: OSStatus = 0x6472_6E64  // 'drnd'

    private let converter: AudioConverterRef
    private let channels: Int
    private let capacityFrames: Int
    private let output: UnsafeMutablePointer<Float>

    init(from source: Double, to target: Double, channels: Int, maximumOutputFrames: Int = 1 << 16) throws {
        func format(_ rate: Double) -> AudioStreamBasicDescription {
            let frameSize = UInt32(channels * MemoryLayout<Float>.size)
            return AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: frameSize, mFramesPerPacket: 1, mBytesPerFrame: frameSize,
                mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        }
        var input = format(source)
        var result = format(target)
        var reference: AudioConverterRef?
        try check(AudioConverterNew(&input, &result, &reference), "create sample rate converter")
        converter = reference!
        self.channels = channels
        capacityFrames = maximumOutputFrames
        output = .allocate(capacity: maximumOutputFrames * channels)
    }

    deinit {
        AudioConverterDispose(converter)
        output.deallocate()
    }

    /// Converts one slice. The result is valid until the next call, and may be a
    /// few frames shorter or longer than the exact ratio while state is carried.
    func convert(_ samples: UnsafePointer<Float>, frames: Int) -> (samples: UnsafePointer<Float>, frames: Int) {
        var input = Input(data: samples, frames: UInt32(frames), channels: UInt32(channels))
        var produced = UInt32(capacityFrames)
        var list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: UInt32(channels),
                mDataByteSize: UInt32(capacityFrames * channels * MemoryLayout<Float>.size),
                mData: output))

        let status = AudioConverterFillComplexBuffer(
            converter,
            { _, packetCount, buffers, _, context in
                let input = context!.assumingMemoryBound(to: Input.self)
                guard let data = input.pointee.data, input.pointee.frames > 0 else {
                    packetCount.pointee = 0
                    return Resampler.drained
                }
                packetCount.pointee = input.pointee.frames
                buffers.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: data)
                buffers.pointee.mBuffers.mNumberChannels = input.pointee.channels
                buffers.pointee.mBuffers.mDataByteSize =
                    input.pointee.frames * input.pointee.channels * UInt32(MemoryLayout<Float>.size)
                input.pointee.data = nil
                input.pointee.frames = 0
                return noErr
            },
            &input, &produced, &list, nil)
        guard status == noErr || status == Self.drained else { return (UnsafePointer(output), 0) }
        return (UnsafePointer(output), Int(produced))
    }
}
