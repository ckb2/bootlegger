import AudioToolbox
import Foundation

/// Reads a stored clip back as interleaved float samples.
enum ClipDecoder {
    struct Info {
        var sampleRate: Double
        var channels: Int
        var frames: Int64
    }

    static func info(_ url: URL) throws -> Info {
        let file = try open(url)
        defer { ExtAudioFileDispose(file) }
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(
            ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &size, &format),
            "read format of \(url.lastPathComponent)")
        var frames: Int64 = 0
        size = UInt32(MemoryLayout<Int64>.size)
        try check(
            ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &size, &frames),
            "read length of \(url.lastPathComponent)")
        return Info(sampleRate: format.mSampleRate, channels: Int(format.mChannelsPerFrame), frames: frames)
    }

    /// Appends the whole clip to `tape`, converting to its format. Returns the
    /// frame number on the tape where the clip begins.
    @discardableResult
    static func decode(_ url: URL, into tape: ScratchTape) throws -> Int64 {
        let file = try open(url)
        defer { ExtAudioFileDispose(file) }

        var client = AudioStreamBasicDescription(
            mSampleRate: tape.sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(tape.channels * 4), mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(tape.channels * 4), mChannelsPerFrame: UInt32(tape.channels),
            mBitsPerChannel: 32, mReserved: 0)
        try check(
            ExtAudioFileSetProperty(
                file, kExtAudioFileProperty_ClientDataFormat,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client),
            "set decode format for \(url.lastPathComponent)")

        let start = tape.framesWritten
        let chunkFrames = 32_768
        var samples = [Float](repeating: 0, count: chunkFrames * tape.channels)
        while true {
            var frames = UInt32(chunkFrames)
            let status: OSStatus = samples.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: UInt32(tape.channels), mDataByteSize: UInt32(raw.count),
                        mData: raw.baseAddress))
                return ExtAudioFileRead(file, &frames, &list)
            }
            try check(status, "decode \(url.lastPathComponent)")
            if frames == 0 { break }
            try tape.append(samples[0..<(Int(frames) * tape.channels)])
        }
        return start
    }

    private static func open(_ url: URL) throws -> ExtAudioFileRef {
        var file: ExtAudioFileRef?
        try check(ExtAudioFileOpenURL(url as CFURL, &file), "open \(url.path)")
        guard let file else { throw BootleggerError.encoder("could not open \(url.path)") }
        return file
    }
}
