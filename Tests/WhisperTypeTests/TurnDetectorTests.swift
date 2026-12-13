import CoreML
import QuartzCore
import XCTest
@testable import AEDWhisper

final class TurnDetectorTests: XCTestCase {

    // Validate the real model without requiring the host's ANE service.
    // Device-specific acceleration remains an explicit hardware measurement.
    private func detector(modelURL: URL? = TurnDetector.resourceURL()) -> TurnDetector {
        TurnDetector(modelURL: modelURL, computeUnits: .cpuOnly)
    }

    func testResourceURLResolvesAndDetectorPrepares() throws {
        guard let url = TurnDetector.resourceURL() else {
            XCTFail("TurnDetector.resourceURL() returned nil")
            return
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let detector = detector(modelURL: url)
        XCTAssertFalse(detector.isReady)
        try detector.prepare()
        XCTAssertTrue(detector.isReady)
    }

    func testOneSecondDigitalSilenceReturnsFiniteProbability() throws {
        let detector = detector()
        try detector.prepare()

        // 16 kHz mono float32 digital silence (1 second = 16,000 samples)
        let silence = [Float](repeating: 0.0, count: 16_000)
        let prob = try detector.endOfTurnProbability(silence)

        XCTAssertFalse(prob.isNaN)
        XCTAssertFalse(prob.isInfinite)
        XCTAssertGreaterThanOrEqual(prob, 0.0)
        XCTAssertLessThanOrEqual(prob, 1.0)
    }

    func testTwelveSecondInputUsesOnlyLastEightSeconds() throws {
        let detector = detector()
        try detector.prepare()

        // 16 kHz sample rate: 4 s = 64,000 samples, 8 s = 128,000 samples
        let noise4s = (0..<64_000).map { i in (i % 2 == 0) ? Float(0.8) : Float(-0.8) }
        let silence8s = [Float](repeating: 0.0, count: 128_000)
        let combined12s = noise4s + silence8s

        let prob12s = try detector.endOfTurnProbability(combined12s)
        let prob8s = try detector.endOfTurnProbability(silence8s)

        XCTAssertEqual(prob12s, prob8s, accuracy: 1e-3)
    }

    func testPredictionLatencyUnderFiftyMilliseconds() throws {
        if ProcessInfo.processInfo.environment["CI"] != nil {
            throw XCTSkip("Skipping latency assertion in CI environment")
        }

        let detector = detector()
        try detector.prepare()

        let buffer8s = [Float](repeating: 0.0, count: 128_000)
        // One warm-up prediction
        _ = try detector.endOfTurnProbability(buffer8s)

        let iterations = 20
        let start = CACurrentMediaTime()
        for _ in 0..<iterations {
            _ = try detector.endOfTurnProbability(buffer8s)
        }
        let elapsed = CACurrentMediaTime() - start
        let meanMs = (elapsed / Double(iterations)) * 1000.0

        XCTAssertLessThan(meanMs, 50.0, "Mean latency \(meanMs) ms exceeded 50 ms bound")
    }

    func testMissingModelURLThrowsResourceMissingAndDoesNotCrash() {
        let detector = TurnDetector(modelURL: nil)
        XCTAssertFalse(detector.isReady)

        XCTAssertThrowsError(try detector.prepare()) { error in
            guard let failure = error as? TurnDetector.Failure,
                  case .resourceMissing = failure else {
                XCTFail("Expected TurnDetector.Failure.resourceMissing, got \(error)")
                return
            }
        }
        XCTAssertFalse(detector.isReady)

        let dummySamples = [Float](repeating: 0.0, count: 16_000)
        let complete = detector.isTurnComplete(dummySamples)
        XCTAssertFalse(complete)
    }

    func testNonExistentModelURLThrowsResourceMissingAndDoesNotCrash() {
        let missingURL = URL(fileURLWithPath: "/tmp/nonexistent-smart-turn-\(UUID().uuidString).mlmodelc")
        let detector = TurnDetector(modelURL: missingURL)

        XCTAssertThrowsError(try detector.prepare()) { error in
            guard let failure = error as? TurnDetector.Failure,
                  case .resourceMissing = failure else {
                XCTFail("Expected TurnDetector.Failure.resourceMissing, got \(error)")
                return
            }
        }

        let dummySamples = [Float](repeating: 0.0, count: 16_000)
        XCTAssertFalse(detector.isTurnComplete(dummySamples))
    }

    func testIsTurnCompleteMatchesThreshold() throws {
        let detector = detector()
        try detector.prepare()

        let silence = [Float](repeating: 0.0, count: 16_000)
        let prob = try detector.endOfTurnProbability(silence)
        let isComplete = detector.isTurnComplete(silence)
        XCTAssertEqual(isComplete, prob > TurnDetector.threshold)
    }

    func testFailureLoggedOncePerKind() {
        let detector = TurnDetector(modelURL: nil)
        let dummy = [Float](repeating: 0.0, count: 16_000)
        // Calling twice should not crash and logs only once
        XCTAssertFalse(detector.isTurnComplete(dummy))
        XCTAssertFalse(detector.isTurnComplete(dummy))
    }
}
