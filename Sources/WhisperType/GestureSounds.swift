import AVFoundation
import Foundation

/// One voice per gesture, synthesised in memory so no asset can go missing.
///
/// The recording open/close cues belong to the theme the user picked; these are
/// deliberately quieter and simpler, because a gesture is a confirmation, not an
/// event. The triple-tap pair is ambient on purpose - it appears out of silence
/// and sinks back into it, marking the start and the end of the model's work.
enum GestureSound: String, CaseIterable {
    /// Single tap after a paste: the Return went out. A short dry whip.
    case submit
    /// Double tap: the text was pasted again. A small two-note lift.
    case success
    /// Triple tap accepted: the model started thinking. A soft swell.
    case refineBegin
    /// The improved text just landed. A longer, resolving swell.
    case refineEnd

    /// (frequencies, duration, peak position 0...1, amplitude)
    var recipe: (partials: [Double], seconds: Double, peak: Double, amplitude: Double) {
        switch self {
        case .submit:      return ([],                0.095, 0.48, 0.75)
        case .success:     return ([523.25, 783.99],  0.28, 0.20, 0.60)
        case .refineBegin: return ([220, 330, 440],   1.10, 0.45, 0.42)
        // The same pad as the beginning, one breath lower: the start is the
        // inhale, the end the exhale. The bright major chord that was here first
        // read as a notification, not as work finishing.
        case .refineEnd:   return ([196, 294, 392],    1.60, 0.18, 0.40)
        }
    }
}

enum GestureSoundSynth {

    static let sampleRate = 44_100.0

    /// A complete WAV file for the given gesture, ready for AVAudioPlayer.
    static func waveData(for sound: GestureSound) -> Data {
        let recipe = sound.recipe
        let frames = Int(recipe.seconds * sampleRate)
        var samples = [Int16]()
        samples.reserveCapacity(frames)
        var noiseSeed: UInt32 = 0xA3C59AC3
        var noiseLowpass = 0.0

        for frame in 0..<frames {
            let time = Double(frame) / sampleRate
            let progress = Double(frame) / Double(max(1, frames - 1))
            var value = 0.0
            if sound == .submit {
                noiseSeed = noiseSeed &* 1_664_525 &+ 1_013_904_223
                let white = Double(Int32(bitPattern: noiseSeed)) / Double(Int32.max)
                noiseLowpass += (white - noiseLowpass) * 0.13
                let hiss = white - noiseLowpass
                let swishPosition = min(1, progress / 0.70)
                let swish = progress < 0.70 ? sin(.pi * swishPosition) * swishPosition : 0
                let snapTime = recipe.seconds * recipe.peak
                let snap = time >= snapTime ? exp(-(time - snapTime) / 0.006) : 0
                value = (hiss * (0.25 * swish + 0.39 * snap)
                    + sin(2 * .pi * 2_400 * time) * 0.18 * snap) * recipe.amplitude
            } else {
                for (index, frequency) in recipe.partials.enumerated() {
                    // Later partials arrive slightly later and quieter.
                    let entry = min(1, progress * (3.0 + Double(index)))
                    value += sin(2 * .pi * frequency * time) * entry / Double(index + 1)
                }
                value = value / Double(recipe.partials.count)
                    * envelope(progress, peak: recipe.peak) * recipe.amplitude
            }
            samples.append(Int16(max(-1, min(1, value * Double(soundFeedbackLinearGain))) * 32_767))
        }
        return wrapAsWave(samples)
    }

    /// Rises to `peak`, then falls away - sin² on both slopes, so the sound has
    /// no edges: it fades in from silence and dissolves back into it.
    static func envelope(_ progress: Double, peak: Double) -> Double {
        let clamped = min(1, max(0, progress))
        if clamped < peak {
            let up = clamped / max(0.001, peak)
            return sin(up * .pi / 2) * sin(up * .pi / 2)
        }
        let down = (clamped - peak) / max(0.001, 1 - peak)
        let fall = cos(down * .pi / 2)
        return fall * fall
    }

    static func wrapAsWave(_ samples: [Int16]) -> Data {
        var data = Data()
        let byteCount = samples.count * 2
        data.append(contentsOf: Array("RIFF".utf8))
        appendUInt32(UInt32(36 + byteCount), to: &data)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendUInt32(16, to: &data)
        appendUInt16(1, to: &data)                        // PCM
        appendUInt16(1, to: &data)                        // mono
        appendUInt32(UInt32(sampleRate), to: &data)
        appendUInt32(UInt32(sampleRate) * 2, to: &data)   // byte rate
        appendUInt16(2, to: &data)                        // block align
        appendUInt16(16, to: &data)                       // bits
        data.append(contentsOf: Array("data".utf8))
        appendUInt32(UInt32(byteCount), to: &data)
        for sample in samples {
            var little = sample.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
}
