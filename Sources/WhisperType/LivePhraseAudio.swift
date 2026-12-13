import AVFoundation
import Darwin
import Foundation

enum LivePhraseAudioError: Error {
    case invalidConsumeCount
}

/// Keeps a whole unfinished phrase without retaining unbounded PCM in memory.
/// Samples spill to a private raw PCM file; snapshots are separate WAV files,
/// so finalizing a snapshot never closes or reopens the append stream.
final class LivePhraseAudio {
    private let memoryLimit: Int
    private let directory: URL
    private var buffered: [Int16] = []
    private var spillHandle: FileHandle?
    private var consumedSampleCount = 0
    private(set) var scratchURL: URL?
    /// Samples still logically present in the phrase.
    private(set) var sampleCount = 0
    var bufferedSampleCount: Int { buffered.count }

    init(memoryLimit: Int = 16_000 * 8, directory: URL = FileManager.default.temporaryDirectory) {
        precondition(memoryLimit > 0)
        self.memoryLimit = memoryLimit
        self.directory = directory
    }

    deinit {
        try? spillHandle?.close()
        if let scratchURL { try? FileManager.default.removeItem(at: scratchURL) }
    }

    func append(_ samples: [Int16]) throws {
        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + memoryLimit - buffered.count)
            buffered.append(contentsOf: samples[offset..<end])
            sampleCount += end - offset
            offset = end
            if buffered.count == memoryLimit { try flush() }
        }
    }

    /// Consumes a logical prefix and compacts the raw spill to its remaining suffix.
    /// Existing snapshots are independent WAV files and remain unchanged.
    func consumePrefix(sampleCount count: Int) throws {
        guard count >= 0, count <= sampleCount else {
            throw LivePhraseAudioError.invalidConsumeCount
        }
        guard count > 0 else { return }

        let remainingSampleCount = sampleCount - count
        let (nextConsumedSampleCount, consumedOverflow) = consumedSampleCount.addingReportingOverflow(count)
        let (byteOffset, offsetOverflow) = nextConsumedSampleCount.multipliedReportingOverflow(
            by: MemoryLayout<Int16>.stride
        )
        let (remainingByteCount, byteCountOverflow) = remainingSampleCount.multipliedReportingOverflow(
            by: MemoryLayout<Int16>.stride
        )
        guard !consumedOverflow, !offsetOverflow, !byteCountOverflow else {
            throw LiveTranscriptStreamingError.bufferCreationFailed
        }

        // Flush before copying so the suffix, including any in-memory tail, is
        // present in the old spill. Logical counters remain untouched until the
        // replacement spill is complete.
        try flush()
        guard let oldURL = scratchURL, let oldHandle = spillHandle else {
            throw LiveTranscriptStreamingError.bufferCreationFailed
        }

        if remainingSampleCount == 0 {
            spillHandle = nil
            scratchURL = nil
            consumedSampleCount = 0
            sampleCount = 0
            try? oldHandle.close()
            try? FileManager.default.removeItem(at: oldURL)
            return
        }

        try compactSpill(
            from: oldURL,
            oldHandle: oldHandle,
            byteOffset: byteOffset,
            byteCount: remainingByteCount,
            remainingSampleCount: remainingSampleCount
        )
    }

    /// Writes an immutable WAV containing every logically remaining sample.
    /// The private raw spill remains open, so later appends extend the phrase
    /// without changing this caller-owned snapshot or risking AVAudioFile truncation.
    func snapshot() throws -> URL {
        guard sampleCount > 0 else { throw LiveTranscriptStreamingError.bufferCreationFailed }
        try flush()
        try spillHandle?.synchronize()
        guard let scratchURL else { throw LiveTranscriptStreamingError.bufferCreationFailed }
        let (byteOffset, offsetOverflow) = consumedSampleCount.multipliedReportingOverflow(by: MemoryLayout<Int16>.stride)
        let (byteCount, countOverflow) = sampleCount.multipliedReportingOverflow(by: MemoryLayout<Int16>.stride)
        guard !offsetOverflow, !countOverflow else { throw LiveTranscriptStreamingError.bufferCreationFailed }

        let snapshotURL = try createPrivateFile(withExtension: "wav")
        do {
            try writeWAVSnapshot(from: scratchURL, byteOffset: byteOffset, byteCount: byteCount, to: snapshotURL)
            return snapshotURL
        } catch {
            try? FileManager.default.removeItem(at: snapshotURL)
            throw error
        }
    }

    /// Returns a complete WAV and transfers its cleanup responsibility to the caller.
    func finish() throws -> URL {
        try snapshot()
    }

    private func flush() throws {
        guard !buffered.isEmpty else { return }
        if spillHandle == nil {
            let url = try createPrivateFile(withExtension: "pcm")
            do {
                spillHandle = try FileHandle(forWritingTo: url)
                scratchURL = url
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }

        var bytes = Data(capacity: buffered.count * MemoryLayout<Int16>.stride)
        for sample in buffered {
            var littleEndianSample = sample.littleEndian
            withUnsafeBytes(of: &littleEndianSample) { bytes.append(contentsOf: $0) }
        }
        try spillHandle?.write(contentsOf: bytes)
        buffered.removeAll(keepingCapacity: true)
    }

    /// Copies the unconsumed raw PCM to a new private spill. Until the complete
    /// copy is synced and positioned at EOF, the old file and logical state stay
    /// authoritative, so a read/write failure leaves the phrase recoverable.
    private func compactSpill(
        from oldURL: URL,
        oldHandle: FileHandle,
        byteOffset: Int,
        byteCount: Int,
        remainingSampleCount: Int
    ) throws {
        let newURL = try createPrivateFile(withExtension: "pcm")
        var newHandle: FileHandle?
        do {
            let input = try FileHandle(forReadingFrom: oldURL)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: newURL)
            newHandle = output
            try input.seek(toOffset: UInt64(byteOffset))

            var remainingByteCount = byteCount
            while remainingByteCount > 0 {
                guard let bytes = try input.read(upToCount: min(16_384, remainingByteCount)),
                      !bytes.isEmpty,
                      bytes.count.isMultiple(of: MemoryLayout<Int16>.stride) else {
                    throw LiveTranscriptStreamingError.bufferCreationFailed
                }
                try output.write(contentsOf: bytes)
                remainingByteCount -= bytes.count
            }

            try output.synchronize()
            _ = try output.seekToEnd()
        } catch {
            try? newHandle?.close()
            try? FileManager.default.removeItem(at: newURL)
            throw error
        }

        guard let newHandle else {
            try? FileManager.default.removeItem(at: newURL)
            throw LiveTranscriptStreamingError.bufferCreationFailed
        }

        // Commit only after every remaining byte has been copied successfully.
        spillHandle = newHandle
        scratchURL = newURL
        consumedSampleCount = 0
        sampleCount = remainingSampleCount
        try? oldHandle.close()
        try? FileManager.default.removeItem(at: oldURL)
    }

    private func writeWAVSnapshot(from pcmURL: URL, byteOffset: Int, byteCount: Int, to wavURL: URL) throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: true) else {
            throw LiveTranscriptStreamingError.bufferCreationFailed
        }
        var writer: AVAudioFile? = try AVAudioFile(forWriting: wavURL, settings: format.settings,
                                                   commonFormat: .pcmFormatInt16, interleaved: true)
        do {
            let input = try FileHandle(forReadingFrom: pcmURL)
            defer { try? input.close() }
            try input.seek(toOffset: UInt64(byteOffset))
            var remainingByteCount = byteCount
            while remainingByteCount > 0 {
                guard let bytes = try input.read(upToCount: min(16_384, remainingByteCount)), !bytes.isEmpty else {
                    throw LiveTranscriptStreamingError.bufferCreationFailed
                }
                guard bytes.count.isMultiple(of: MemoryLayout<Int16>.stride),
                      let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                                    frameCapacity: AVAudioFrameCount(bytes.count / MemoryLayout<Int16>.stride)),
                      let channel = buffer.int16ChannelData else {
                    throw LiveTranscriptStreamingError.bufferCreationFailed
                }
                let count = bytes.count / MemoryLayout<Int16>.stride
                buffer.frameLength = AVAudioFrameCount(count)
                for index in 0..<count {
                    let low = UInt16(bytes[index * 2])
                    let high = UInt16(bytes[index * 2 + 1])
                    channel[0][index] = Int16(bitPattern: low | (high << 8))
                }
                try writer?.write(from: buffer)
                remainingByteCount -= bytes.count
            }
            writer = nil
        } catch {
            writer = nil
            throw error
        }
    }

    private func createPrivateFile(withExtension pathExtension: String) throws -> URL {
        let url = directory.appendingPathComponent("live-phrase-\(UUID().uuidString).\(pathExtension)")
        let descriptor = url.path.withCString {
            Darwin.open($0, O_CREAT | O_EXCL | O_WRONLY, mode_t(0o600))
        }
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard Darwin.close(descriptor) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: url)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return url
    }
}
