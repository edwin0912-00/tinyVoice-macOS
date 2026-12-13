import AVFoundation

/// Audio surgery for meetings: one continuous file out of the recorded chunks,
/// and short cuts out of it again.
///
/// Diarization has to see the whole meeting at once. Run per chunk it would
/// invent a fresh set of speakers every thirty seconds, and "Speaker 1" in one
/// chunk would have nothing to do with "Speaker 1" in the next.
enum MeetingAudio {

    struct LoudnessPlan: Equatable {
        let measuredLUFS: Double
        let inputPeakDB: Double
        let gainDB: Double

        var outputPeakDB: Double { inputPeakDB + gainDB }
    }

    /// Samples per second every meeting is recorded at.
    static let sampleRate: Double = 16_000

    /// Writes all chunks end to end into one file and returns it.
    static func joinChunks(_ urls: [URL], into destination: URL) throws -> URL? {
        guard !urls.isEmpty else { return nil }
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: true
        ) else {
            return nil
        }

        try? FileManager.default.removeItem(at: destination)
        // `settings` alone, deliberately: it fixes what lands on disk - 16 kHz
        // mono 16-bit - while leaving `processingFormat` at AppKit's standard
        // deinterleaved float32, which is exactly what `AVAudioFile(forReading:)`
        // hands back below.
        //
        // Forcing `commonFormat: .pcmFormatInt16, interleaved: true` here made
        // the write format disagree with the read format, and `write(from:)`
        // does not refuse that - it produced audio 16 dB louder than it was
        // given, with forty thousand samples pinned flat at full scale.
        // Measured on a real call: the system lane went in at -26.9 dB mean and
        // -1.6 dB peak and came out at -10.7 dB mean and 0.0 dB peak. The
        // diarizer found no speech in the wreckage and the entire other side of
        // the conversation was dropped, while the file kept the right name, the
        // right length and every one of its frames.
        let output = try AVAudioFile(forWriting: destination, settings: format.settings)

        var wrote = false
        for url in urls {
            guard let input = try? AVAudioFile(forReading: url) else { continue }
            let frames = AVAudioFrameCount(input.length)
            guard frames > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: frames)
            else {
                continue
            }
            try input.read(into: buffer)
            try output.write(from: buffer)
            wrote = true
        }
        return wrote ? destination : nil
    }

    /// Cuts one time range out of a file. Used to hand a single speaker's turn to
    /// the recogniser, which is what turns a transcript into a dialogue.
    static func slice(
        _ source: URL,
        from start: TimeInterval,
        to end: TimeInterval,
        into destination: URL
    ) throws -> URL? {
        let input = try AVAudioFile(forReading: source)
        let rate = input.processingFormat.sampleRate
        let startFrame = AVAudioFramePosition(max(0, start) * rate)
        let endFrame = min(AVAudioFramePosition(max(0, end) * rate), input.length)
        let frames = AVAudioFrameCount(max(0, endFrame - startFrame))
        guard frames > 0 else { return nil }

        input.framePosition = startFrame
        guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: frames) else {
            return nil
        }
        try input.read(into: buffer, frameCount: frames)

        try? FileManager.default.removeItem(at: destination)
        // Same rule as `joinChunks`, and it mattered just as much: every
        // speaker turn reaches the recogniser through this cut, so a slice that
        // clips is a transcript made from clipped audio.
        let output = try AVAudioFile(forWriting: destination, settings: input.fileFormat.settings)
        try output.write(from: buffer)
        return destination
    }

    static func duration(of url: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    /// One static gain for a whole joined lane, measured with the gated
    /// K-weighted BS.1770 calculation used by EBU R128. The source file is
    /// inspected only. A lane below the recognizer's existing silence gate is
    /// deliberately left alone, so normalization cannot turn room noise into
    /// speech.
    static func loudnessPlan(
        for url: URL,
        targetLUFS: Double = -18,
        peakLimitDB: Double = -2,
        maximumBoostDB: Double = 18
    ) throws -> LoudnessPlan? {
        guard !WhisperEngine.isAudioSilent(url: url) else { return nil }
        let measurement = try measureLoudness(of: url)
        guard let measuredLUFS = measurement.integratedLUFS, measurement.peak > 0 else { return nil }
        let peakDB = 20 * log10(Double(measurement.peak))
        let desired = targetLUFS - measuredLUFS
        let peakCapped = peakLimitDB - peakDB
        let gain = min(desired, peakCapped, maximumBoostDB)
        return LoudnessPlan(measuredLUFS: measuredLUFS, inputPeakDB: peakDB, gainDB: gain)
    }

    static func integratedLoudness(of url: URL) throws -> Double? {
        try measureLoudness(of: url).integratedLUFS
    }

    /// Writes a scratch copy with one lane-derived gain. The recorded source
    /// is never opened for writing.
    static func writeApplyingGain(_ source: URL, gainDB: Double, to destination: URL) throws {
        let input = try AVAudioFile(forReading: source)
        try? FileManager.default.removeItem(at: destination)
        let output = try AVAudioFile(forWriting: destination, settings: input.fileFormat.settings)
        let capacity: AVAudioFrameCount = 65_536
        let multiplier = Float(pow(10, gainDB / 20))

        while input.framePosition < input.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: capacity) else {
                throw NSError(domain: "MeetingAudio", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Could not allocate loudness buffer"
                ])
            }
            try input.read(into: buffer, frameCount: min(capacity, AVAudioFrameCount(input.length - input.framePosition)))
            guard let channels = buffer.floatChannelData else {
                throw NSError(domain: "MeetingAudio", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Loudness input is not float PCM"
                ])
            }
            for channelIndex in 0..<Int(buffer.format.channelCount) {
                let channel = channels[channelIndex]
                for sampleIndex in 0..<Int(buffer.frameLength) {
                    channel[sampleIndex] = max(-1, min(1, channel[sampleIndex] * multiplier))
                }
            }
            try output.write(from: buffer)
        }
    }

    private struct LoudnessMeasurement {
        let integratedLUFS: Double?
        let peak: Float
    }

    private struct Biquad {
        let b0: Double
        let b1: Double
        let b2: Double
        let a1: Double
        let a2: Double
        var z1 = 0.0
        var z2 = 0.0

        mutating func process(_ input: Double) -> Double {
            let output = b0 * input + z1
            z1 = b1 * input - a1 * output + z2
            z2 = b2 * input - a2 * output
            return output
        }
    }

    private static func highShelf(sampleRate: Double) -> Biquad {
        let frequency = 1_681.974450955533
        let gain = 3.999843853973347
        let q = 0.7071752369554196
        let k = tan(.pi * frequency / sampleRate)
        let vh = pow(10, gain / 20)
        let vb = pow(vh, 0.4996667741545416)
        let a0 = 1 + k / q + k * k
        return Biquad(
            b0: (vh + vb * k / q + k * k) / a0,
            b1: 2 * (k * k - vh) / a0,
            b2: (vh - vb * k / q + k * k) / a0,
            a1: 2 * (k * k - 1) / a0,
            a2: (1 - k / q + k * k) / a0
        )
    }

    private static func highPass(sampleRate: Double) -> Biquad {
        let frequency = 38.13547087602444
        let q = 0.5003270373238773
        let k = tan(.pi * frequency / sampleRate)
        let a0 = 1 + k / q + k * k
        return Biquad(
            b0: 1 / a0,
            b1: -2 / a0,
            b2: 1 / a0,
            a1: 2 * (k * k - 1) / a0,
            a2: (1 - k / q + k * k) / a0
        )
    }

    private static func measureLoudness(of url: URL) throws -> LoudnessMeasurement {
        let file = try AVAudioFile(forReading: url)
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0 else { return LoudnessMeasurement(integratedLUFS: nil, peak: 0) }
        var shelf = highShelf(sampleRate: sampleRate)
        var pass = highPass(sampleRate: sampleRate)
        let blockSize = max(1, Int((sampleRate * 0.4).rounded()))
        let hop = max(1, Int((sampleRate * 0.1).rounded()))
        var ring = [Double](repeating: 0, count: blockSize)
        var ringIndex = 0
        var ringCount = 0
        var ringEnergy = 0.0
        var sinceBlock = 0
        var energies: [Double] = []
        var peak: Float = 0
        let capacity: AVAudioFrameCount = 65_536

        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else {
                throw NSError(domain: "MeetingAudio", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "Could not allocate loudness measurement buffer"
                ])
            }
            try file.read(into: buffer, frameCount: min(capacity, AVAudioFrameCount(file.length - file.framePosition)))
            guard let samples = buffer.floatChannelData?[0] else {
                throw NSError(domain: "MeetingAudio", code: 5, userInfo: [
                    NSLocalizedDescriptionKey: "Loudness input is not readable float PCM"
                ])
            }
            for index in 0..<Int(buffer.frameLength) {
                let sample = samples[index]
                peak = max(peak, abs(sample))
                let weighted = pass.process(shelf.process(Double(sample)))
                let energy = weighted * weighted
                if ringCount == blockSize {
                    ringEnergy -= ring[ringIndex]
                } else {
                    ringCount += 1
                }
                ring[ringIndex] = energy
                ringEnergy += energy
                ringIndex = (ringIndex + 1) % blockSize
                sinceBlock += 1
                if ringCount == blockSize, sinceBlock >= hop {
                    energies.append(ringEnergy / Double(blockSize))
                    sinceBlock = 0
                }
            }
        }

        if energies.isEmpty, ringCount > 0 {
            energies.append(ringEnergy / Double(ringCount))
        }
        return LoudnessMeasurement(integratedLUFS: gatedLoudness(energies), peak: peak)
    }

    private static func gatedLoudness(_ energies: [Double]) -> Double? {
        func loudness(_ energy: Double) -> Double {
            -0.691 + 10 * log10(max(energy, 1e-15))
        }
        let absolute = energies.filter { loudness($0) >= -70 }
        guard !absolute.isEmpty else { return nil }
        let preliminary = loudness(absolute.reduce(0, +) / Double(absolute.count))
        let relativeGate = preliminary - 10
        let gated = absolute.filter { loudness($0) >= relativeGate }
        guard !gated.isEmpty else { return nil }
        return loudness(gated.reduce(0, +) / Double(gated.count))
    }

}
