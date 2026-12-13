import XCTest
@testable import AEDWhisper

final class GestureSoundTests: XCTestCase {

    func testSubmitIsOneShortDryTransient() {
        let data = GestureSoundSynth.waveData(for: .submit)
        XCTAssertEqual(data, GestureSoundSynth.waveData(for: .submit), "the gesture must render identically each time")
        let samples = data.dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let seconds = Double(samples.count) / GestureSoundSynth.sampleRate
        XCTAssertGreaterThan(seconds, 0.07)
        XCTAssertLessThan(seconds, 0.12)
        XCTAssertEqual(samples.first, 0)
        XCTAssertLessThan(abs(Int(samples.last ?? 999)), 50)
        XCTAssertGreaterThan(samples.map { abs(Int($0)) }.max() ?? 0, 500)
        let signChanges = zip(samples, samples.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        XCTAssertGreaterThan(signChanges, 350, "the dry 'хт' needs a noise transient, not the old pure tone")
    }

    func testWriteSubmitPreviewWhenRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["TINYVOICE_SOUND_PREVIEW_OUT"] else {
            throw XCTSkip("set TINYVOICE_SOUND_PREVIEW_OUT to render the submit sound")
        }
        try GestureSoundSynth.waveData(for: .submit).write(to: URL(fileURLWithPath: path))
    }

    func testEveryGestureProducesAPlayableWaveFile() {
        for sound in GestureSound.allCases {
            let data = GestureSoundSynth.waveData(for: sound)
            XCTAssertGreaterThan(data.count, 44, "\(sound.rawValue) is empty")
            XCTAssertEqual(data.prefix(4), Data("RIFF".utf8))
            XCTAssertEqual(data.dropFirst(8).prefix(4), Data("WAVE".utf8))
            // The declared payload length must match the actual bytes.
            let declared = data.subdata(in: 40..<44).withUnsafeBytes {
                $0.loadUnaligned(as: UInt32.self).littleEndian
            }
            XCTAssertEqual(Int(declared), data.count - 44, sound.rawValue)
        }
    }

    /// The ambient pair must appear out of silence and sink back into it: the
    /// first and last samples are silent, the middle is not.
    func testAmbientSoundsFadeInAndOut() {
        for sound in [GestureSound.refineBegin, .refineEnd] {
            let data = GestureSoundSynth.waveData(for: sound)
            let samples = data.dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            XCTAssertEqual(samples.first, 0, sound.rawValue)
            XCTAssertLessThan(abs(Int(samples.last ?? 999)), 60, sound.rawValue)
            XCTAssertGreaterThan(samples.map { abs(Int($0)) }.max() ?? 0, 800, sound.rawValue)
        }
    }

    func testEnvelopeRisesToThePeakAndDissolves() {
        XCTAssertEqual(GestureSoundSynth.envelope(0, peak: 0.4), 0, accuracy: 0.001)
        XCTAssertEqual(GestureSoundSynth.envelope(0.4, peak: 0.4), 1, accuracy: 0.001)
        XCTAssertEqual(GestureSoundSynth.envelope(1, peak: 0.4), 0, accuracy: 0.001)
        XCTAssertGreaterThan(GestureSoundSynth.envelope(0.2, peak: 0.4),
                             GestureSoundSynth.envelope(0.1, peak: 0.4))
    }
}
