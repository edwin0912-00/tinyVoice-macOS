import XCTest
@testable import AEDWhisper

/// The person watching a meeting used to be told nothing when the system
/// lane was not capturing: the header read a flat "Recording microphone"
/// whether the other side of the call was never going to be heard at all
/// (no permission) or a lane that had been working simply gave up mid-call -
/// either way, no reason. These tests exercise `MeetingConsentState` and the
/// window's rewritten hint text directly, at the model layer -
/// `LiveMeetingWindowControllerTests`'s own doc comment already establishes
/// that this file's tests never build a real `NSWindow`/`NSPanel` ("no UI
/// test target, and none of this needs one"), so these follow the same
/// split rather than introducing a different testing style for the same
/// controller.
@MainActor
final class LiveMeetingLaneVisibilityTests: XCTestCase {

    // MARK: - The failure state actually renders

    /// The core of the fix: when the system lane is not active but a reason
    /// is known, the header must say so - not read identically to the plain
    /// "Recording microphone" a person would also see if everything were
    /// fine except that lane was simply never turned on.
    func testRecordingDescriptionStatesTheReasonWhenSystemAudioIsInactive() {
        let plain = MeetingConsentState(microphoneActive: true, systemAudioActive: false)
        let withReason = MeetingConsentState(
            microphoneActive: true,
            systemAudioActive: false,
            systemAudioUnavailableReason: "turn on Screen Recording access to also capture the other side of the call"
        )

        XCTAssertNotEqual(
            plain.recordingDescription, withReason.recordingDescription,
            "a known reason must change what the person reads, not sit unused on the model"
        )
        XCTAssertTrue(
            withReason.recordingDescription.contains("turn on Screen Recording"),
            "the reason itself must actually appear in the rendered sentence"
        )
    }

    /// Back-compat, and the reason the default exists at all: with no known
    /// reason, the description must still read exactly as it always did -
    /// this is also, incidentally, what keeps every pre-existing call in
    /// `LiveMeetingWindowControllerTests` (all of them two-argument) compiling
    /// and passing unchanged.
    func testRecordingDescriptionUnchangedWhenNoReasonIsKnown() {
        let state = MeetingConsentState(microphoneActive: true, systemAudioActive: false)
        XCTAssertNil(state.systemAudioUnavailableReason)
        XCTAssertEqual(state.recordingDescription, "Recording microphone")
    }

    /// `current(recording:)` must never produce a lane marked inactive with
    /// no reason attached, or active with a leftover reason still attached -
    /// environment-agnostic: it holds whatever this machine's own Screen
    /// Recording permission happens to be, on any machine.
    func testCurrentAlwaysPairsAReasonWithExactlyAnInactiveSystemLane() {
        let state = MeetingConsentState.current(recording: true)
        XCTAssertEqual(
            state.systemAudioActive, state.systemAudioUnavailableReason == nil,
            "a reason must be present exactly when the lane is inactive, never both or neither"
        )
    }

    /// While not recording there is nothing to explain, and nothing to
    /// probe for either - preserved exactly from before this change.
    func testCurrentReportsNothingActiveAndNoReasonWhenNotRecording() {
        let state = MeetingConsentState.current(recording: false)
        XCTAssertFalse(state.microphoneActive)
        XCTAssertFalse(state.systemAudioActive)
        XCTAssertNil(state.systemAudioUnavailableReason)
        XCTAssertEqual(state.recordingDescription, "Not recording")
    }

    /// Plain words, not engineering vocabulary - the reason this window
    /// shows must never leak `SystemAudioTap.TapAvailability`'s own case
    /// names or a raw `OSStatus`, whatever this machine's real permission
    /// state happens to be.
    func testCurrentsReasonNeverLeaksEngineeringVocabulary() {
        let state = MeetingConsentState.current(recording: true)
        guard let reason = state.systemAudioUnavailableReason else { return }
        for jargon in ["OSStatus", "permissionDenied", "unsupported(", "TapAvailability", "Core Audio"] {
            XCTAssertFalse(
                reason.contains(jargon),
                "the reason \"\(reason)\" must not contain engineering vocabulary (\"\(jargon)\")"
            )
        }
    }

    // MARK: - The two rewrites

    /// "the mic lane" is engineering vocabulary; a person watching this
    /// window reads it as their own microphone.
    func testHeadphonesHintIsRewrittenInPlainWords() {
        XCTAssertTrue(LiveMeetingWindowController.headphonesHintText.contains("your microphone"))
        XCTAssertFalse(LiveMeetingWindowController.headphonesHintText.lowercased().contains("mic lane"))
    }

    /// "Partial lines are provisional" is a word a transcript uses about
    /// itself, not a sentence a person would say about what they are reading.
    func testPartialLinesHintIsRewrittenInPlainWords() {
        XCTAssertTrue(LiveMeetingWindowController.partialLinesHintText.lowercased().contains("can still change"))
        XCTAssertFalse(LiveMeetingWindowController.partialLinesHintText.lowercased().contains("provisional"))
    }
}
