import XCTest
@testable import AEDWhisper

/// `ChunkBoundary`: pure arithmetic over a synthetic level series, nothing
/// else - no audio, no `AVFoundation`, no `MeetingRecorder`. Every test uses
/// its own small, readable thresholds (via `ChunkBoundary.init`) rather than
/// the real 8/30/45 s defaults, purely so a test series is a few dozen
/// samples instead of hundreds; the rules being proved are identical either
/// way, since the defaults are just a choice of numbers plugged into the
/// same four rules.
final class ChunkBoundaryTests: XCTestCase {

    /// Feeds `samples` (level, elapsed) in order and returns the first
    /// non-nil `Decision`, or `nil` if every sample returned nil. Also
    /// asserts every earlier sample answered `nil` up to that point, so a
    /// test that captures "the first qualifying decision" is also, for
    /// free, a test that nothing fired early.
    @discardableResult
    private func firstDecision(
        _ boundary: inout ChunkBoundary,
        _ samples: [(level: Double, elapsed: TimeInterval)],
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> ChunkBoundary.Decision? {
        for sample in samples {
            if let decision = boundary.record(level: sample.level, at: sample.elapsed) {
                return decision
            }
        }
        return nil
    }

    // MARK: - 1. Speech throughout, no silence anywhere

    func testSpeechThroughoutCutsAtCeilingAndSaysSo() {
        var boundary = ChunkBoundary(
            minimumChunkDuration: 2,
            targetChunkDuration: 5,
            maximumChunkDuration: 8,
            quietLevelThreshold: 0.1,
            minimumSilenceDuration: 0.5
        )
        // Loud (0.6, well above the 0.1 quiet bar) from the very start of
        // the chunk straight through the ceiling. Never once dips.
        let samples = stride(from: 0.0, through: 8.0, by: 0.25).map { (level: 0.6, elapsed: $0) }

        let decision = firstDecision(&boundary, samples)

        XCTAssertEqual(decision, ChunkBoundary.Decision(cutAt: 8.0, reason: .ceiling))
    }

    // MARK: - 2. A silence just after the floor

    func testSilenceJustAfterFloorCutsThereNotAtTarget() {
        var boundary = ChunkBoundary(
            minimumChunkDuration: 2,
            targetChunkDuration: 5,
            maximumChunkDuration: 8,
            quietLevelThreshold: 0.1,
            minimumSilenceDuration: 0.5
        )
        var samples = stride(from: 0.0, through: 2.0, by: 0.25).map { (level: 0.6, elapsed: $0) }
        // Quiet (0.05) starting right after the floor at 2.0; the run
        // qualifies (>= 0.5 s) at 2.75, well short of the 5 s target.
        samples += [2.25, 2.5, 2.75].map { (level: 0.05, elapsed: $0) }

        let decision = firstDecision(&boundary, samples)

        XCTAssertEqual(decision, ChunkBoundary.Decision(cutAt: 2.75, reason: .silence))
        XCTAssertLessThan(decision?.cutAt ?? .infinity, 5.0)
    }

    // MARK: - 3. A silence before the floor

    func testSilenceBeforeFloorDoesNotCutThere() {
        var boundary = ChunkBoundary(
            minimumChunkDuration: 2,
            targetChunkDuration: 5,
            maximumChunkDuration: 8,
            quietLevelThreshold: 0.1,
            minimumSilenceDuration: 0.5
        )
        // Quiet (0.02) from 0 to 1.0 - long enough to satisfy
        // minimumSilenceDuration on its own by 0.5, but the floor (2.0)
        // has not been reached yet, so no decision may fire on it. Speech
        // resumes at 1.25 (breaking the run) and stays loud with no
        // further dip all the way past the ceiling.
        var samples = stride(from: 0.0, through: 1.0, by: 0.25).map { (level: 0.02, elapsed: $0) }
        samples += stride(from: 1.25, through: 8.0, by: 0.25).map { (level: 0.6, elapsed: $0) }

        // At 0.5 s the pre-floor run has already run long enough to
        // qualify on length alone - explicitly confirm it still answers
        // nil, since a two-second chunk is worse than a late boundary.
        var probe = boundary
        XCTAssertNil(probe.record(level: 0.02, at: 0.0))
        XCTAssertNil(probe.record(level: 0.02, at: 0.25))
        XCTAssertNil(probe.record(level: 0.02, at: 0.5))

        let decision = firstDecision(&boundary, samples)

        // The early, pre-floor silence is never revisited: with nothing
        // else to cut on, this still resolves - it does not stall - by
        // falling through to the ceiling.
        XCTAssertEqual(decision, ChunkBoundary.Decision(cutAt: 8.0, reason: .ceiling))
    }

    // MARK: - 4. Speech past the target with no silence: the quietest point wins

    func testPastTargetWithNoSilenceCutsAtTheActualMinimum() {
        var boundary = ChunkBoundary(
            minimumChunkDuration: 2,
            targetChunkDuration: 5,
            maximumChunkDuration: 8,
            quietLevelThreshold: 0.1,
            minimumSilenceDuration: 0.5
        )
        var samples = stride(from: 0.0, through: 2.0, by: 0.25).map { (level: 0.6, elapsed: $0) }
        // Two isolated dips, each surrounded by loud samples so neither
        // run ever reaches the 0.5 s minimumSilenceDuration (each is a
        // single 0.25 s sample): a shallower one first (0.09, at 2.25),
        // then a deeper one later (0.02, at 2.75) - the actual minimum.
        samples += [(level: 0.09, elapsed: 2.25), (level: 0.6, elapsed: 2.5)]
        samples += [(level: 0.02, elapsed: 2.75), (level: 0.6, elapsed: 3.0)]
        samples += stride(from: 3.25, through: 5.0, by: 0.25).map { (level: 0.6, elapsed: $0) }

        let decision = firstDecision(&boundary, samples)

        // Cuts at 2.75 - the deeper dip's own timestamp, not at 5.0 where
        // the clock (having just crossed the target) actually landed, and
        // not at 2.25, the shallower dip that merely came first.
        XCTAssertEqual(decision, ChunkBoundary.Decision(cutAt: 2.75, reason: .minCut))
    }

    // MARK: - 5. Several silences: the first that qualifies, not the deepest

    func testTakesFirstQualifyingSilenceNotTheDeepest() {
        var boundary = ChunkBoundary(
            minimumChunkDuration: 2,
            targetChunkDuration: 5,
            maximumChunkDuration: 8,
            quietLevelThreshold: 0.1,
            minimumSilenceDuration: 0.5
        )
        var samples = stride(from: 0.0, through: 2.0, by: 0.25).map { (level: 0.6, elapsed: $0) }
        // A shallow (0.09) run that qualifies at 2.75, followed by a
        // deeper, longer run later that would win on depth alone if
        // waiting for a better one were how this worked.
        samples += [2.25, 2.5, 2.75].map { (level: 0.09, elapsed: $0) }
        samples += stride(from: 3.0, through: 3.6, by: 0.2).map { (level: 0.01, elapsed: $0) }

        var probe = boundary
        for sample in samples {
            let decision = probe.record(level: sample.level, at: sample.elapsed)
            if sample.elapsed < 2.75 {
                XCTAssertNil(decision)
            } else if sample.elapsed == 2.75 {
                XCTAssertEqual(decision, ChunkBoundary.Decision(cutAt: 2.75, reason: .silence))
            } else {
                // Already decided - the later, deeper run must never
                // surface a second, "better" answer.
                XCTAssertNil(decision)
            }
        }

        let decision = firstDecision(&boundary, samples)
        XCTAssertEqual(decision, ChunkBoundary.Decision(cutAt: 2.75, reason: .silence))
    }

    // MARK: - 6. A muted mic: never rises, still cuts, does not stall

    func testMutedMicStillCutsAndDoesNotStall() {
        var boundary = ChunkBoundary(
            minimumChunkDuration: 2,
            targetChunkDuration: 5,
            maximumChunkDuration: 8,
            quietLevelThreshold: 0.1,
            minimumSilenceDuration: 0.5
        )
        // Silent (level 0) for the entire series - the mic never once
        // reads above the quiet threshold.
        let samples = stride(from: 0.0, through: 8.0, by: 0.25).map { (level: 0.0, elapsed: $0) }

        let decision = firstDecision(&boundary, samples)

        // Cuts as soon as it is legally allowed to - right at the floor,
        // since the silence has already run far longer than
        // minimumSilenceDuration by the time the floor passes - rather
        // than waiting all the way to the target or the ceiling.
        XCTAssertEqual(decision, ChunkBoundary.Decision(cutAt: 2.0, reason: .silence))
    }

    // MARK: - 7. End of turn beats a merely quiet moment in min-cut

    func testEndOfTurnNoteBeatsMerelyQuietMoment() {
        var boundary = ChunkBoundary(
            minimumChunkDuration: 2,
            targetChunkDuration: 5,
            maximumChunkDuration: 8,
            quietLevelThreshold: 0.1,
            minimumSilenceDuration: 0.5
        )
        var samples = stride(from: 0.0, through: 2.0, by: 0.25).map { (level: 0.6, elapsed: $0) }
        // End of turn noted at 2.25 (quiet level threshold is 0.1)
        boundary.noteEndOfTurn(at: 2.25)
        samples += [(level: 0.6, elapsed: 2.25), (level: 0.6, elapsed: 2.5)]
        // A very quiet level sample at 2.75 (0.02 is well below threshold 0.1)
        samples += [(level: 0.02, elapsed: 2.75), (level: 0.6, elapsed: 3.0)]
        samples += stride(from: 3.25, through: 5.0, by: 0.25).map { (level: 0.6, elapsed: $0) }

        let decision = firstDecision(&boundary, samples)

        // End-of-turn note at 2.25 beats the 0.02 quiet moment at 2.75
        XCTAssertEqual(decision, ChunkBoundary.Decision(cutAt: 2.25, reason: .minCut))
    }

    // MARK: - 8. End of turn before floor does not cut; ceiling still cuts

    func testEndOfTurnBeforeFloorDoesNotCutAndCeilingStillCuts() {
        var boundary = ChunkBoundary(
            minimumChunkDuration: 2,
            targetChunkDuration: 5,
            maximumChunkDuration: 8,
            quietLevelThreshold: 0.1,
            minimumSilenceDuration: 0.5
        )
        // End of turn noted before minimumChunkDuration (2.0)
        boundary.noteEndOfTurn(at: 1.0)

        // Loud speech throughout (level 0.6) with no qualifying quiet samples
        let samples = stride(from: 0.0, through: 8.0, by: 0.25).map { (level: 0.6, elapsed: $0) }

        let decision = firstDecision(&boundary, samples)

        // Pre-floor end-of-turn does not trigger an early cut; ceiling cuts at 8.0
        XCTAssertEqual(decision, ChunkBoundary.Decision(cutAt: 8.0, reason: .ceiling))
    }

    // MARK: - 9. One decision per instance preserved with end-of-turn

    func testEndOfTurnAfterDecidedDoesNotYieldSecondDecision() {
        var boundary = ChunkBoundary(
            minimumChunkDuration: 2,
            targetChunkDuration: 5,
            maximumChunkDuration: 8,
            quietLevelThreshold: 0.1,
            minimumSilenceDuration: 0.5
        )
        boundary.noteEndOfTurn(at: 2.5)
        var samples = stride(from: 0.0, through: 5.0, by: 0.25).map { (level: 0.6, elapsed: $0) }
        let decision = firstDecision(&boundary, samples)
        XCTAssertEqual(decision, ChunkBoundary.Decision(cutAt: 2.5, reason: .minCut))

        // Subsequent noteEndOfTurn and record calls must yield nil
        boundary.noteEndOfTurn(at: 6.0)
        XCTAssertNil(boundary.record(level: 0.01, at: 6.5))
    }
}

