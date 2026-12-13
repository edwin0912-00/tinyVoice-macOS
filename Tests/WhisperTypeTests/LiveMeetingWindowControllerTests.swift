import XCTest
@testable import AEDWhisper

/// Model-level tests for the live meeting window: `LiveMeetingTranscriptModel`
/// (ordering, provisional marking, the partial-to-final swap) and
/// `MeetingConsentState` (which lanes are live). No `NSWindow`/`NSPanel` is
/// ever built here - there is no UI test target, and none of this needs one:
/// both types are plain, `@MainActor`-only-because-their-callers-are model
/// code, the same "model only" split `MeetingBrowser`/`MeetingWindowController`
/// already use.
@MainActor
final class LiveMeetingWindowControllerTests: XCTestCase {

    // MARK: - Fixtures

    private func makeSegment(
        speakerID: String,
        startMs: Int,
        endMs: Int? = nil,
        text: String = "hello",
        isPartial: Bool,
        lane: Lane = .mic,
        ordinal: Int = 0
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: (isPartial ? "partial-" : "") + MeetingSegment.id(meetingID: "m1", lane: lane, ordinal: ordinal),
            meetingID: "m1",
            speakerID: speakerID,
            profileID: nil,
            startMs: startMs,
            endMs: endMs ?? startMs + 500,
            text: text,
            textEdited: nil,
            language: nil,
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: isPartial,
            lane: lane,
            chunkIndex: 0
        )
    }

    // MARK: - LiveMeetingTranscriptModel: ordering

    /// Partials arriving out of wall-clock order - the mic and system lanes
    /// stream independently, so this happens routinely - must still read
    /// back sorted by `startMs`, not by arrival order.
    func testAppendPartialOrdersLinesByStartTimeRegardlessOfArrivalOrder() {
        let model = LiveMeetingTranscriptModel()
        let late = makeSegment(speakerID: "You", startMs: 5_000, isPartial: true, ordinal: 1)
        let early = makeSegment(speakerID: "Speaker", startMs: 1_000, isPartial: true, lane: .system, ordinal: 0)
        let middle = makeSegment(speakerID: "You", startMs: 3_000, isPartial: true, ordinal: 2)

        model.appendPartial(late)
        model.appendPartial(early)
        model.appendPartial(middle)

        XCTAssertEqual(model.lines.map(\.startMs), [1_000, 3_000, 5_000])
    }

    func testRevisedPartialReplacesItsEarlierText() {
        let model = LiveMeetingTranscriptModel()
        model.appendPartial(makeSegment(speakerID: "You", startMs: 0, text: "Find a", isPartial: true, ordinal: 7))
        model.appendPartial(makeSegment(speakerID: "You", startMs: 0, endMs: 2000, text: "Find a cake recipe", isPartial: true, ordinal: 7))
        XCTAssertEqual(model.lines.count, 1)
        XCTAssertEqual(model.lines.last?.text, "Find a cake recipe")
        XCTAssertEqual(model.lines.last?.endMs, 2000)
    }

    // MARK: - LiveMeetingTranscriptModel: provisional marking

    /// Every line `appendPartial` accepts is a partial by construction
    /// (`isPartial == true`) - the model's own `lines` must report that
    /// honestly for the view to render it as provisional.
    func testAppendedPartialsAreMarkedProvisional() {
        let model = LiveMeetingTranscriptModel()
        model.appendPartial(makeSegment(speakerID: "You", startMs: 0, isPartial: true))

        XCTAssertEqual(model.lines.count, 1)
        XCTAssertTrue(model.lines[0].isPartial, "a line the model accepted through appendPartial must read back as provisional")
    }

    /// A non-partial segment handed to `appendPartial` (should never happen
    /// from the real `LiveTranscript` wiring, which only ever emits
    /// `isPartial == true` - but defence in depth costs nothing) is
    /// rejected outright rather than silently accepted as if it were final.
    func testAppendPartialRejectsANonPartialSegment() {
        let model = LiveMeetingTranscriptModel()
        model.appendPartial(makeSegment(speakerID: "You", startMs: 0, isPartial: false))

        XCTAssertTrue(model.lines.isEmpty, "appendPartial must never accept a segment that is not actually partial")
    }

    // MARK: - LiveMeetingTranscriptModel: the final swap

    /// `showFinal` replaces every partial line with the real transcript in
    /// one step - "when the meeting ends they are replaced by the final
    /// transcript", not merged or appended alongside the partials.
    func testShowFinalReplacesEveryPartialLine() {
        let model = LiveMeetingTranscriptModel()
        model.appendPartial(makeSegment(speakerID: "You", startMs: 0, text: "partial one", isPartial: true))
        model.appendPartial(makeSegment(speakerID: "You", startMs: 1_000, text: "partial two", isPartial: true, ordinal: 1))
        XCTAssertEqual(model.lines.count, 2)

        let finalSegments = [
            makeSegment(speakerID: "You", startMs: 0, text: "the real line", isPartial: false)
        ]
        model.showFinal(finalSegments)

        XCTAssertEqual(model.lines.count, 1)
        XCTAssertEqual(model.lines[0].text, "the real line")
        XCTAssertFalse(model.lines[0].isPartial)
        XCTAssertTrue(model.isFinal)
    }

    /// A partial that resolves after `showFinal` has already run - a
    /// straggling recognition that was in flight when the meeting ended -
    /// must never reappear underneath the real transcript.
    func testAppendPartialAfterShowFinalIsDropped() {
        let model = LiveMeetingTranscriptModel()
        model.showFinal([makeSegment(speakerID: "You", startMs: 0, text: "final", isPartial: false)])

        model.appendPartial(makeSegment(speakerID: "You", startMs: 2_000, text: "late partial", isPartial: true))

        XCTAssertEqual(model.lines.count, 1)
        XCTAssertEqual(model.lines[0].text, "final", "a partial arriving after the meeting stopped must be dropped, never shown")
    }

    /// `reset()` clears both the lines and the final flag, so a window kept
    /// open (or reopened) across meetings starts the next one with nothing
    /// left over from the last.
    func testResetClearsLinesAndFinalFlag() {
        let model = LiveMeetingTranscriptModel()
        model.showFinal([makeSegment(speakerID: "You", startMs: 0, isPartial: false)])
        XCTAssertTrue(model.isFinal)

        model.reset()

        XCTAssertTrue(model.lines.isEmpty)
        XCTAssertFalse(model.isFinal)
        // And accepts partials again, now that isFinal is cleared.
        model.appendPartial(makeSegment(speakerID: "You", startMs: 0, isPartial: true))
        XCTAssertEqual(model.lines.count, 1)
    }

    // MARK: - MeetingConsentState

    /// The consent state must say which lanes are actually live - mic-only
    /// and mic-plus-system are different things to consent to, and the
    /// state must never blur them into one generic answer.
    func testConsentStateReportsWhichLanesAreLive() {
        let micOnly = MeetingConsentState(microphoneActive: true, systemAudioActive: false)
        XCTAssertEqual(micOnly.recordingDescription, "Recording microphone")

        let both = MeetingConsentState(microphoneActive: true, systemAudioActive: true)
        XCTAssertEqual(both.recordingDescription, "Recording microphone and system audio")

        let neither = MeetingConsentState(microphoneActive: false, systemAudioActive: false)
        XCTAssertEqual(neither.recordingDescription, "Not recording")
    }

    /// `current(recording:)` never reports a lane as active while nothing
    /// is actually recording, regardless of whether the system tap itself
    /// would otherwise be available on this machine.
    func testConsentStateCurrentReportsNothingActiveWhenNotRecording() {
        let state = MeetingConsentState.current(recording: false)
        XCTAssertFalse(state.microphoneActive)
        XCTAssertFalse(state.systemAudioActive)
        XCTAssertEqual(state.recordingDescription, "Not recording")
    }
}
