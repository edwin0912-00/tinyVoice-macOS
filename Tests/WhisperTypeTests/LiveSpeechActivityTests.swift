import Foundation
import XCTest
@testable import AEDWhisper

final class LiveSpeechActivityTests: XCTestCase {
    private actor ProbabilityLog {
        private var probabilities: [Float]
        private(set) var blocks: [[Float]] = []
        private(set) var lanes: [Lane] = []

        init(_ probabilities: [Float] = []) { self.probabilities = probabilities }

        func predict(_ samples: [Float], lane: Lane) -> Float {
            blocks.append(samples)
            lanes.append(lane)
            return probabilities.isEmpty ? 0.1 : probabilities.removeFirst()
        }
    }

    private actor SuspendedProbability {
        private(set) var callCount = 0
        private(set) var firstSampleValue: Float?
        private var firstStarted: CheckedContinuation<Void, Never>?
        private var firstRelease: CheckedContinuation<Void, Never>?

        func predict(_ samples: [Float], lane: Lane) async -> Float {
            callCount += 1
            if callCount == 1 {
                firstSampleValue = samples.first
                firstStarted?.resume()
                await withCheckedContinuation { firstRelease = $0 }
            }
            return 0.1
        }

        func waitForFirstCall() async {
            if callCount > 0 { return }
            await withCheckedContinuation { firstStarted = $0 }
        }

        func release() {
            firstRelease?.resume()
            firstRelease = nil
        }
    }

    func testArbitraryAppendsAssembleOnlyCompleteVADBlocks() async throws {
        let wholeLog = ProbabilityLog()
        let splitLog = ProbabilityLog()
        let whole = LiveSpeechActivityDetector(probability: { samples, lane in
            await wholeLog.predict(samples, lane: lane)
        })
        let split = LiveSpeechActivityDetector(probability: { samples, lane in
            await splitLog.predict(samples, lane: lane)
        })
        let audio = [Int16](repeating: 1_000, count: 8_192) + [Int16](repeating: 2_000, count: 453)

        let wholeSnapshot = try await whole.append(audio, lane: .mic)
        var splitSnapshot: LiveSpeechActivitySnapshot?
        var offset = 0
        for size in [1, 159, 3_840, 37, 4_096, 512] {
            splitSnapshot = try await split.append(Array(audio[offset..<(offset + size)]), lane: .mic)
            offset += size
        }

        XCTAssertEqual(offset, audio.count)
        XCTAssertEqual(splitSnapshot, wholeSnapshot)
        XCTAssertEqual(wholeSnapshot.sampleCount, audio.count)
        XCTAssertEqual(wholeSnapshot.analyzedSampleCount, 8_192)
        XCTAssertEqual(wholeSnapshot.lastEnergySpeechSample, audio.count, "A partial frame above the unvoiced floor remains potential speech")
        let wholeBlocks = await wholeLog.blocks
        let splitBlocks = await splitLog.blocks
        XCTAssertEqual(wholeBlocks, splitBlocks)
        XCTAssertEqual(wholeBlocks.map(\.count), [4_096, 4_096])
    }

    func testDigitalSilenceDoesNotExtendVADHangover() async throws {
        let detector = LiveSpeechActivityDetector(probability: { _, _ in 0.9 })
        let voiceAndSilence = [Int16](repeating: 1_000, count: 1_600)
            + [Int16](repeating: 0, count: 2_496)
        let first = try await detector.append(voiceAndSilence, lane: .system)
        XCTAssertEqual(first.lastVADSpeechSample, 1_600, "Trailing digital zeros cannot be voiced samples")
        let quiet = try await detector.append([Int16](repeating: 0, count: 4_096), lane: .system)
        XCTAssertEqual(quiet.lastVADSpeechSample, 1_600, "Recurrent model hangover cannot create speech in zeros")
    }

    func testMicrophoneAndSystemMaintainIndependentState() async throws {
        let log = ProbabilityLog([0.1, 0.6, 0.6])
        let detector = LiveSpeechActivityDetector(probability: { samples, lane in
            await log.predict(samples, lane: lane)
        })

        let mic = try await detector.append([Int16](repeating: 400, count: 4_096), lane: .mic)
        let system = try await detector.append([Int16](repeating: 800, count: 8_192), lane: .system)
        let micAgain = try await detector.append([], lane: .mic)

        XCTAssertEqual(mic.sampleCount, 4_096)
        XCTAssertEqual(micAgain.sampleCount, mic.sampleCount)
        XCTAssertEqual(micAgain.analyzedSampleCount, 4_096)
        XCTAssertNil(mic.lastVADSpeechSample)
        XCTAssertEqual(system.sampleCount, 8_192)
        XCTAssertEqual(system.lastVADSpeechSample, 8_192)
        let lanes = await log.lanes
        XCTAssertEqual(lanes, [.mic, .system, .system])
    }

    func testProvisionalUnvoicedNoiseDoesNotClaimACalibratedProfile() async throws {
        let detector = LiveSpeechActivityDetector(probability: { _, _ in 0.2 })
        let snapshot = try await detector.append([Int16](repeating: 328, count: 4_096), lane: .system)
        XCTAssertNil(snapshot.noisePower, "Uncertain VAD is not a calibrated noise profile")
        XCTAssertNil(snapshot.lastVADSpeechSample)
        XCTAssertNil(snapshot.lastEnergySpeechSample, "Measured unvoiced noise cannot keep a pause open forever")
    }

    func testThreeLowVADBlocksCalibrateAndRejectStableNoise() async throws {
        let detector = LiveSpeechActivityDetector(probability: { _, _ in 0.1 })
        let noise = [Int16](repeating: 328, count: 4_096 * 3)

        let snapshot = try await detector.append(noise, lane: .mic)

        let amplitude = Float(328) / 32_768
        XCTAssertEqual(snapshot.noisePower ?? -1, amplitude * amplitude, accuracy: 0.000001)
        XCTAssertNil(snapshot.lastEnergySpeechSample, "Re-evaluation with the calibrated floor should reject stable noise")
    }

    func testQuietSpeechAboveTheCalibratedFloorRemainsActivity() async throws {
        let log = ProbabilityLog([0.1, 0.1, 0.1, 0.6])
        let detector = LiveSpeechActivityDetector(probability: { samples, lane in
            await log.predict(samples, lane: lane)
        })
        _ = try await detector.append([Int16](repeating: 328, count: 4_096 * 3), lane: .mic)

        let speech = try await detector.append([Int16](repeating: 410, count: 4_096), lane: .mic)

        XCTAssertEqual(speech.lastEnergySpeechSample, 16_384)
        XCTAssertEqual(speech.lastVADSpeechSample, 16_384)
        XCTAssertGreaterThan(speech.noisePower ?? 1, 0)
    }

    func testSameLaneAppendsStayFIFOWhilePredictionSuspends() async throws {
        let gate = SuspendedProbability()
        let detector = LiveSpeechActivityDetector(probability: { samples, lane in
            await gate.predict(samples, lane: lane)
        })
        let first = Task { try await detector.append([Int16](repeating: 100, count: 4_096), lane: .mic) }
        await gate.waitForFirstCall()
        let second = Task { try await detector.append([Int16](repeating: 200, count: 4_096), lane: .mic) }
        try await Task.sleep(nanoseconds: 30_000_000)

        let callsWhileSuspended = await gate.callCount
        XCTAssertEqual(callsWhileSuspended, 1, "The next block must wait for the active prediction")
        await gate.release()
        let firstSnapshot = try await first.value
        let secondSnapshot = try await second.value
        let callsAfterRelease = await gate.callCount
        let firstSample = await gate.firstSampleValue

        XCTAssertEqual(firstSnapshot.sampleCount, 4_096)
        XCTAssertEqual(secondSnapshot.sampleCount, 8_192)
        XCTAssertEqual(callsAfterRelease, 2)
        XCTAssertEqual(firstSample, Float(100) / 32_768)
    }

    func testPredictionFailurePropagatesWithoutReturningSilence() async throws {
        enum Failure: Error { case unavailable }
        let detector = LiveSpeechActivityDetector(probability: { _, _ in throw Failure.unavailable })

        do {
            _ = try await detector.append([Int16](repeating: 1, count: 4_096), lane: .mic)
            XCTFail("Failed inference must not produce an activity snapshot")
        } catch is Failure {
            // Expected: callers can disable activity for this stream epoch.
        }
    }

    func testInvalidPredictionsThrowAndInvalidateTheirLane() async throws {
        for invalid in [Float.nan, -0.01, 1.01] {
            let log = ProbabilityLog([invalid])
            let detector = LiveSpeechActivityDetector(probability: { samples, lane in
                await log.predict(samples, lane: lane)
            })

            do {
                _ = try await detector.append([Int16](repeating: 1, count: 4_096), lane: .mic)
                XCTFail("Non-finite and out-of-range predictions must be rejected")
            } catch {}

            do {
                _ = try await detector.append([Int16](repeating: 1, count: 4_096), lane: .mic)
                XCTFail("A lane with invalid prediction state must reject later appends")
            } catch {}

            let evaluatedBlocks = await log.blocks
            XCTAssertEqual(evaluatedBlocks.count, 1, "The invalidated lane must not invoke inference again")
        }
    }

    func testProductionFactoryIsDisabledUnderXCTest() {
        XCTAssertNil(LiveSpeechActivityDetector.productionFactory())
    }

    func testMissingLocalModelFailsClosedWhenAppended() async throws {
        let detector = LiveSpeechActivityDetector.localFactory(modelURL: nil)()

        do {
            _ = try await detector.append([Int16](repeating: 1, count: 4_096), lane: .mic)
            XCTFail("A missing local model must fail inference")
        } catch {}
    }

    func testInvalidLocalModelFailsClosedWhenAppended() async throws {
        let invalidURL = URL(fileURLWithPath: "/this/local/model/does/not/exist.mlmodelc")
        let detector = LiveSpeechActivityDetector.localFactory(modelURL: invalidURL)()

        do {
            _ = try await detector.append([Int16](repeating: 1, count: 4_096), lane: .mic)
            XCTFail("An invalid local model must fail inference")
        } catch {}
    }
}
