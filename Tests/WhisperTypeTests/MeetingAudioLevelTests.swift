import XCTest
import AVFoundation
@testable import AEDWhisper

/// Joining and slicing must not change how loud the audio is.
///
/// This is here because they did. A real call on 31 August produced sixteen
/// system-lane chunks carrying speech at -26.9 dB mean and -1.6 dB peak; the
/// app joined them and the result measured -10.7 dB mean and 0.0 dB peak with
/// forty thousand samples pinned flat against full scale. The diarizer was
/// then handed that, found no speech in it, and the whole other side of the
/// conversation was dropped - the meeting produced fourteen segments, every
/// one of them the microphone, every one of them labelled "You".
///
/// Nothing upstream was wrong: the tap captured, the chunks were sound, the
/// join lost zero frames and reported exactly the right duration. A file of
/// the right length and the right name held ruined audio, which is the
/// project's own oldest lesson arriving one more time.
///
/// A sine of known amplitude goes in and its amplitude has to come out. That
/// is the whole test, and it fails on the code that shipped.
final class MeetingAudioLevelTests: XCTestCase {

    private let rate: Double = 16000
    private let amplitude: Float = 0.25

    private func makeTone(at url: URL, seconds: Double, amplitude overrideAmplitude: Float? = nil) throws {
        let toneAmplitude = overrideAmplitude ?? amplitude
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true
        ) else {
            XCTFail("could not build the tone's format"); return
        }
        let frames = AVAudioFrameCount(rate * seconds)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            XCTFail("could not allocate the tone buffer"); return
        }
        buffer.frameLength = frames
        guard let samples = buffer.int16ChannelData?[0] else {
            XCTFail("no int16 channel data"); return
        }
        for i in 0..<Int(frames) {
            let value = toneAmplitude * sin(2 * .pi * 440 * Float(i) / Float(rate))
            samples[i] = Int16(value * Float(Int16.max))
        }
        let file = try AVAudioFile(
            forWriting: url, settings: format.settings,
            commonFormat: .pcmFormatInt16, interleaved: true
        )
        try file.write(from: buffer)
    }

    /// Peak of a file, read the way every consumer downstream reads it.
    private func peak(of url: URL) throws -> Float {
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)
        ) else {
            XCTFail("could not allocate a read buffer"); return 0
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0] else {
            XCTFail("joined file has no float channel data"); return 0
        }
        var highest: Float = 0
        for i in 0..<Int(buffer.frameLength) { highest = max(highest, abs(channel[i])) }
        return highest
    }

    private func workspace() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("meeting-audio-level-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testJoiningChunksKeepsTheirLevel() throws {
        let dir = try workspace()
        let first = dir.appendingPathComponent("a.wav")
        let second = dir.appendingPathComponent("b.wav")
        try makeTone(at: first, seconds: 0.5)
        try makeTone(at: second, seconds: 0.5)

        XCTAssertEqual(try peak(of: first), amplitude, accuracy: 0.01, "the fixture itself is wrong")

        let joined = try MeetingAudio.joinChunks(
            [first, second], into: dir.appendingPathComponent("joined.wav")
        )
        let url = try XCTUnwrap(joined)

        let result = try AVAudioFile(forReading: url)
        XCTAssertEqual(result.length, 16000, "the join must keep every frame")
        XCTAssertEqual(
            try peak(of: url), amplitude, accuracy: 0.01,
            "joining changed the level - a quarter-scale tone in must be a quarter-scale tone out"
        )
    }

    func testSlicingKeepsTheLevel() throws {
        let dir = try workspace()
        let source = dir.appendingPathComponent("source.wav")
        try makeTone(at: source, seconds: 2.0)

        let cut = try MeetingAudio.slice(
            source, from: 0.5, to: 1.5, into: dir.appendingPathComponent("cut.wav")
        )
        let url = try XCTUnwrap(cut)

        let result = try AVAudioFile(forReading: url)
        XCTAssertEqual(result.length, 16000, "a one second cut is sixteen thousand frames")
        XCTAssertEqual(
            try peak(of: url), amplitude, accuracy: 0.01,
            "slicing changed the level - every speaker turn goes to the recogniser through this"
        )
    }

    /// The specific shape of the damage, asserted on its own so a future
    /// regression says what it is rather than only that a number moved:
    /// nothing may come back pinned against full scale.
    func testJoiningDoesNotClip() throws {
        let dir = try workspace()
        let loud = dir.appendingPathComponent("loud.wav")
        try makeTone(at: loud, seconds: 0.5)

        let joined = try MeetingAudio.joinChunks([loud], into: dir.appendingPathComponent("j.wav"))
        let url = try XCTUnwrap(joined)
        XCTAssertLessThan(
            try peak(of: url), 0.99,
            "the join clipped a signal that was nowhere near full scale"
        )
    }

}
