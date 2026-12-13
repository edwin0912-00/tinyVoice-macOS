import Foundation

/// Makes a half-written recording readable.
///
/// `AVAudioRecorder` fills in the RIFF and data chunk sizes when it stops, so a
/// copy taken mid-take decodes as zero frames. The bytes themselves are fine -
/// only the two length fields are stale - so the live preview patches them
/// against the real file length and decodes the copy.
enum PartialWaveFile {

    /// Returns the same bytes with both length fields set from the actual size,
    /// or nil when this is not a PCM wave file we recognise.
    static func repaired(_ data: Data) -> Data? {
        guard data.count > 44,
              data.prefix(4) == Data("RIFF".utf8),
              data.dropFirst(8).prefix(4) == Data("WAVE".utf8)
        else {
            return nil
        }
        guard let dataChunk = dataChunkOffset(in: data) else { return nil }

        var repaired = data
        let payloadSize = UInt32(data.count - (dataChunk + 8))
        guard payloadSize > 0 else { return nil }
        write(UInt32(data.count - 8), into: &repaired, at: 4)
        write(payloadSize, into: &repaired, at: dataChunk + 4)
        return repaired
    }

    /// Offset of the "data" chunk header, walking the chunk list rather than
    /// assuming the 44-byte layout: this recorder reserves a 4096-byte header.
    static func dataChunkOffset(in data: Data) -> Int? {
        var offset = 12
        while offset + 8 <= data.count {
            let identifier = data.subdata(in: offset..<(offset + 4))
            if identifier == Data("data".utf8) { return offset }
            let size = readUInt32(data, at: offset + 4)
            guard size > 0 else { return nil }
            offset += 8 + Int(size) + (size % 2 == 1 ? 1 : 0)
        }
        return nil
    }

    /// Writes a repaired copy next to the original and returns its URL.
    static func makeDecodableCopy(of url: URL, in directory: URL) -> URL? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let repaired = repaired(data)
        else {
            return nil
        }
        let copy = directory.appendingPathComponent("live-preview.wav")
        do {
            try repaired.write(to: copy, options: .atomic)
            return copy
        } catch {
            return nil
        }
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        return data.subdata(in: offset..<(offset + 4)).withUnsafeBytes { raw in
            raw.loadUnaligned(as: UInt32.self).littleEndian
        }
    }

    private static func write(_ value: UInt32, into data: inout Data, at offset: Int) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { raw in
            data.replaceSubrange(offset..<(offset + 4), with: raw)
        }
    }
}
