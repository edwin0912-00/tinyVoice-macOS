import AppKit
import XCTest
@testable import AEDWhisper

final class CometLifecycleTests: XCTestCase {
    func testThinkingProgressApproachesButNeverReachesTheEnd() {
        let samples = stride(from: 0.0, through: 120.0, by: 0.25).map {
            BurstOutlineController.thinkingProgress(elapsed: $0)
        }
        XCTAssertEqual(samples.first, 0)
        XCTAssertTrue(zip(samples, samples.dropFirst()).allSatisfy { $0 <= $1 })
        XCTAssertTrue(samples.allSatisfy { $0 < 1 })
        XCTAssertGreaterThan(samples.last ?? 0, 0.8)
    }

    func testFinishUsesSixteenPositionsAndEndsExactlyAtOne() {
        let values = BurstOutlineController.finishProgressValues(from: 0.42)
        XCTAssertEqual(values.count, 16)
        XCTAssertEqual(values.first ?? -1, 0.42, accuracy: 0.0001)
        XCTAssertEqual(values.last ?? -1, 1, accuracy: 0.0001)
        XCTAssertTrue(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @MainActor
    func testOnlyTripleTapRefinementRunsTheComet() {
        var started: [OverlayState] = []
        var finished: [OverlayState] = []
        var cancellations = 0
        let controller = OverlayController(
            onFullScreenBurst: { finished.append($0) },
            onLongWorkStart: { started.append($0) },
            onLongWorkCancel: { cancellations += 1 }
        )

        func freshController() -> OverlayController {
            OverlayController(
                onFullScreenBurst: { finished.append($0) },
                onLongWorkStart: { started.append($0) },
                onLongWorkCancel: { cancellations += 1 }
            )
        }

        controller.show(state: .processing)
        controller.show(state: .processing)
        XCTAssertTrue(started.isEmpty, "dictation processing must stay in the notch")
        controller.burst(then: 0)
        XCTAssertTrue(finished.isEmpty)

        let learning = freshController()
        learning.showLearning()
        learning.finishLearning()
        XCTAssertTrue(started.isEmpty)
        XCTAssertTrue(finished.isEmpty)

        let meeting = freshController()
        meeting.showMeetingSummarizing()
        meeting.finishMeeting(shouldBurst: true)
        XCTAssertTrue(started.isEmpty)
        XCTAssertTrue(finished.isEmpty)

        let refining = freshController()
        refining.showRefining(message: nil)
        XCTAssertEqual(started, [.refining], "one thinking phase starts one comet")
        refining.burst(then: 0)
        XCTAssertEqual(finished, [.refining], "completion speeds up that comet")

        let cancelled = freshController()
        cancelled.showRefining(message: nil)
        cancelled.hide(force: true)
        XCTAssertEqual(started, [.refining, .refining])
        XCTAssertEqual(cancellations, 1)
    }

    func testProductionUsesTheCometAndNoRadialController() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let appDelegate = try String(
            contentsOf: root.appendingPathComponent("Sources/WhisperType/AppDelegate.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(appDelegate.contains("BurstWaveController()"))
        XCTAssertTrue(appDelegate.contains("burstOutline.start("))
        XCTAssertTrue(appDelegate.contains("burstOutline.finish("))
        XCTAssertTrue(appDelegate.contains("burstOutline.cancel()"))
    }
}
