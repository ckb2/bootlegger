import Foundation
import Synchronization

/// An append-only PCM scratch file with random access by absolute frame number.
///
/// Songs are cut out of this tape after the fact, which is what makes boundary
/// refinement possible: when a track change arrives we can look *backwards* into
/// audio already captured. Keeping it on disk rather than in memory bounds RAM
/// use regardless of how long a session runs, and `compact` drops everything
/// ahead of the earliest frame any pending song still needs.
final class ScratchTape: @unchecked Sendable {
    private struct State {
        var descriptor: Int32
        var url: URL
        /// Absolute frame number stored at byte offset 0 of the file.
        var baseFrame: Int64 = 0
        var framesWritten: Int64 = 0
    }

    private let state: Mutex<State>
    private let directory: URL
    let channels: Int
    let sampleRate: Double

    private var bytesPerFrame: Int { channels * MemoryLayout<Float>.size }

    init(directory: URL, channels: Int, sampleRate: Double) throws {
        self.directory = directory
        self.channels = channels
        self.sampleRate = sampleRate
        let (descriptor, url) = try Self.makeFile(in: directory)
        state = Mutex(State(descriptor: descriptor, url: url))
    }

    deinit {
        state.withLock { current in
            close(current.descriptor)
            try? FileManager.default.removeItem(at: current.url)
        }
    }

    var framesWritten: Int64 { state.withLock { $0.framesWritten } }
    var baseFrame: Int64 { state.withLock { $0.baseFrame } }

    // MARK: - Writing

    /// Appends interleaved samples. Called only from the scratch-writer thread.
    func append(_ samples: ArraySlice<Float>) throws {
        try state.withLock { current in
            try samples.withUnsafeBufferPointer { buffer in
                let byteCount = buffer.count * MemoryLayout<Float>.size
                let offset = (current.framesWritten - current.baseFrame) * Int64(bytesPerFrame)
                var written = 0
                while written < byteCount {
                    let result = pwrite(
                        current.descriptor,
                        UnsafeRawPointer(buffer.baseAddress!).advanced(by: written),
                        byteCount - written,
                        off_t(offset) + off_t(written))
                    guard result > 0 else { throw BootleggerError.encoder("scratch write failed") }
                    written += result
                }
            }
            current.framesWritten += Int64(samples.count / channels)
        }
    }

    // MARK: - Reading

    /// Reads an absolute frame range as interleaved samples.
    /// Frames outside what the tape still holds come back as silence.
    func read(frames range: Range<Int64>) throws -> [Float] {
        try state.withLock { current in
            let frameCount = Int(range.upperBound - range.lowerBound)
            guard frameCount > 0 else { return [] }
            var samples = [Float](repeating: 0, count: frameCount * channels)

            let available = max(current.baseFrame, range.lowerBound)..<min(current.framesWritten, range.upperBound)
            guard !available.isEmpty else { return samples }

            let destinationFrame = Int(available.lowerBound - range.lowerBound)
            let offset = (available.lowerBound - current.baseFrame) * Int64(bytesPerFrame)
            let byteCount = Int(available.upperBound - available.lowerBound) * bytesPerFrame

            try samples.withUnsafeMutableBytes { raw in
                let destination = raw.baseAddress!.advanced(by: destinationFrame * bytesPerFrame)
                var readCount = 0
                while readCount < byteCount {
                    let result = pread(
                        current.descriptor,
                        destination.advanced(by: readCount),
                        byteCount - readCount,
                        off_t(offset) + off_t(readCount))
                    guard result > 0 else { throw BootleggerError.encoder("scratch read failed") }
                    readCount += result
                }
            }
            return samples
        }
    }

    // MARK: - Compaction

    /// Discards audio before `frame`, which no pending song needs any more.
    func compact(discardingBefore frame: Int64) throws {
        try state.withLock { current in
            guard frame > current.baseFrame else { return }
            let keep = max(0, current.framesWritten - frame)
            let (descriptor, url) = try Self.makeFile(in: directory)

            if keep > 0 {
                var remaining = Int(keep) * bytesPerFrame
                var sourceOffset = (frame - current.baseFrame) * Int64(bytesPerFrame)
                var destinationOffset: off_t = 0
                var buffer = [UInt8](repeating: 0, count: 1 << 20)

                while remaining > 0 {
                    let chunk = min(remaining, buffer.count)
                    let moved: Int = try buffer.withUnsafeMutableBytes { raw in
                        let count = pread(current.descriptor, raw.baseAddress!, chunk, off_t(sourceOffset))
                        guard count > 0 else { throw BootleggerError.encoder("compaction read failed") }
                        guard pwrite(descriptor, raw.baseAddress!, count, destinationOffset) == count else {
                            throw BootleggerError.encoder("compaction write failed")
                        }
                        return count
                    }
                    remaining -= moved
                    sourceOffset += Int64(moved)
                    destinationOffset += off_t(moved)
                }
            }

            close(current.descriptor)
            try? FileManager.default.removeItem(at: current.url)
            current.descriptor = descriptor
            current.url = url
            current.baseFrame = frame
        }
    }

    /// Gives the disk space behind `range` back without renumbering any frames.
    /// The range reads as silence afterwards. Used for paused stretches, which sit
    /// in the middle of a song that is still needed and so cannot be compacted.
    func punchHole(in range: Range<Int64>) throws {
        try state.withLock { current in
            let lower = max(range.lowerBound, current.baseFrame) - current.baseFrame
            let upper = min(range.upperBound, current.framesWritten) - current.baseFrame
            guard upper > lower else { return }

            var info = stat()
            guard fstat(current.descriptor, &info) == 0 else {
                throw BootleggerError.encoder("scratch stat failed")
            }
            // Holes must cover whole filesystem blocks, so round inwards.
            let block = Int64(info.st_blksize)
            let start = (lower * Int64(bytesPerFrame) + block - 1) / block * block
            let end = upper * Int64(bytesPerFrame) / block * block
            guard end > start else { return }

            var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: start, fp_length: end - start)
            guard fcntl(current.descriptor, F_PUNCHHOLE, &hole) == 0 else {
                throw BootleggerError.encoder(
                    "could not release scratch space: \(String(cString: strerror(errno)))")
            }
        }
    }

    private static func makeFile(in directory: URL) throws -> (Int32, URL) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("tape-\(UUID().uuidString).pcm")
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard descriptor >= 0 else {
            throw BootleggerError.encoder("could not open scratch file at \(url.path)")
        }
        return (descriptor, url)
    }
}
