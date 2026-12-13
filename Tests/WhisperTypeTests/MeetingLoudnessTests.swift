import XCTest
import AVFoundation
@testable import AEDWhisper

final class MeetingLoudnessTests: XCTestCase {
    private let rate = 16_000.0

    private func workspace() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-loudness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func writeTone(
        to url: URL,
        seconds: Double,
        amplitude: Float,
        leadingSilence: Double = 0
    ) throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: rate,
            channels: 1,
            interleaved: true
        ))
        let frames = AVAudioFrameCount(rate * seconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.int16ChannelData?[0])
        let silenceFrames = Int(rate * leadingSilence)
        for index in 0..<Int(frames) {
            let value: Float = index < silenceFrames
                ? 0
                : amplitude * sin(2 * .pi * 440 * Float(index - silenceFrames) / Float(rate))
            samples[index] = Int16(value * Float(Int16.max))
        }
        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )
        try file.write(from: buffer)
    }

    private func peakDB(of url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: buffer)
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        let peak = (0..<Int(buffer.frameLength)).reduce(Float.zero) { max($0, abs(samples[$1])) }
        return 20 * log10(max(Double(peak), 1e-9))
    }

    func testLaneWidePlanReachesTargetWithoutRewritingSourceOrClipping() throws {
        let dir = try workspace()
        let source = dir.appendingPathComponent("lane.wav")
        let output = dir.appendingPathComponent("normalized.wav")
        try writeTone(to: source, seconds: 4, amplitude: 0.04, leadingSilence: 1)
        let sourceData = try Data(contentsOf: source)

        let plan = try XCTUnwrap(MeetingAudio.loudnessPlan(for: source))
        XCTAssertGreaterThan(plan.gainDB, 0)
        XCTAssertLessThanOrEqual(plan.outputPeakDB, -1.95)

        try MeetingAudio.writeApplyingGain(source, gainDB: plan.gainDB, to: output)
        let outputLoudness = try XCTUnwrap(MeetingAudio.integratedLoudness(of: output))

        XCTAssertEqual(outputLoudness, -18, accuracy: 0.6)
        XCTAssertLessThanOrEqual(try peakDB(of: output), -1.95)
        XCTAssertEqual(try Data(contentsOf: source), sourceData, "normalization must never rewrite recorded audio")
    }

    func testMinusFiftySixDBNoiseStaysBelowTheExistingSilenceGate() throws {
        let dir = try workspace()
        let source = dir.appendingPathComponent("noise.wav")
        try writeTone(to: source, seconds: 2, amplitude: pow(10, -56 / 20))

        XCTAssertTrue(WhisperEngine.isAudioSilent(url: source))
        XCTAssertNil(try MeetingAudio.loudnessPlan(for: source))
    }

    func testPeakCapWinsWhenTargetLoudnessWouldClip() throws {
        let dir = try workspace()
        let source = dir.appendingPathComponent("peaky.wav")
        try writeTone(to: source, seconds: 2, amplitude: 0.9, leadingSilence: 1.5)

        let plan = try XCTUnwrap(MeetingAudio.loudnessPlan(for: source))
        XCTAssertLessThan(plan.gainDB, 0)
        XCTAssertLessThanOrEqual(plan.outputPeakDB, -1.95)
    }

    func testProbeExistingLaneForFFmpegComparison() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let inputPath = environment["TINYVOICE_LOUDNESS_INPUT"],
              let outputPath = environment["TINYVOICE_LOUDNESS_OUTPUT"]
        else { throw XCTSkip("set TINYVOICE_LOUDNESS_INPUT and TINYVOICE_LOUDNESS_OUTPUT") }

        let input = URL(fileURLWithPath: inputPath)
        let output = URL(fileURLWithPath: outputPath)
        let plan = try XCTUnwrap(MeetingAudio.loudnessPlan(for: input))
        try MeetingAudio.writeApplyingGain(input, gainDB: plan.gainDB, to: output)
        let measuredOutput = try XCTUnwrap(MeetingAudio.integratedLoudness(of: output))
        print(String(
            format: "LOUDNESS input=%.3f gain=%.3f output=%.3f peak=%.3f",
            plan.measuredLUFS, plan.gainDB, measuredOutput, plan.outputPeakDB
        ))
    }
}
