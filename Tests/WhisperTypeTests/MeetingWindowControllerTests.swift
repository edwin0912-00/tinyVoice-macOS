import XCTest
import AppKit
@testable import AEDWhisper

/// Model-level coverage for the pure pieces `MeetingWindowController` uses
/// to draw the transcript-as-conversation list and the meeting list's gist
/// line: `SpeakerColorAssigner`, `MeetingGist`, and `MeetingSummaryAbsence`.
/// None of these touch `NSTableView` or open a window - there is no UI test
/// target in this project, so this is the level everything here is
/// verifiable at.
final class MeetingWindowControllerTests: XCTestCase {

    // MARK: - SpeakerColorAssigner

    func testYouIsAlwaysTheMeetingViolet() {
        var assigner = SpeakerColorAssigner()
        XCTAssertEqual(assigner.color(for: "You"), SpeakerColorAssigner.you)
    }

    func testTwoDifferentSpeakersGetTwoDifferentColors() {
        var assigner = SpeakerColorAssigner()
        let first = assigner.color(for: "speaker-a")
        let second = assigner.color(for: "speaker-b")
        XCTAssertNotEqual(first, second)
    }

    func testSameSpeakerGetsSameColorAcrossTwoCalls() {
        var assigner = SpeakerColorAssigner()
        let first = assigner.color(for: "speaker-a")
        // Interleave another speaker in between - the memoisation must key
        // off the speaker id, not off call order.
        _ = assigner.color(for: "speaker-b")
        let secondLookup = assigner.color(for: "speaker-a")
        XCTAssertEqual(first, secondLookup)
    }

    func testSpeakerColorsAreAssignedByOrderOfFirstAppearance() {
        var firstMeeting = SpeakerColorAssigner()
        let a1 = firstMeeting.color(for: "alex")
        let b1 = firstMeeting.color(for: "bianca")

        // A second meeting where the same two people speak in the opposite
        // order still assigns colours by *that meeting's* first-appearance
        // order, not some cross-meeting identity - there is no such
        // identity here, only a speaker id.
        var secondMeeting = SpeakerColorAssigner()
        let b2 = secondMeeting.color(for: "bianca")
        let a2 = secondMeeting.color(for: "alex")

        XCTAssertEqual(a1, b2)
        XCTAssertEqual(b1, a2)
    }

    // MARK: - MeetingGist.firstSentence

    func testGistIsFirstSentenceOfSummary() {
        let summary = "The team agreed on the new pricing tiers. Next steps were assigned to Alex."
        XCTAssertEqual(MeetingGist.firstSentence(of: summary), "The team agreed on the new pricing tiers.")
    }

    func testGistWithNoSentenceEndingPunctuationStillYieldsSomething() {
        let summary = "just a fragment with no period at the end"
        let gist = MeetingGist.firstSentence(of: summary)
        XCTAssertFalse(gist.isEmpty)
        XCTAssertEqual(gist, summary)
    }

    func testGistOfMultilineTextWithNoPunctuationUsesFirstLine() {
        let summary = "Quick sync notes\nDiscussed budget and timeline"
        XCTAssertEqual(MeetingGist.firstSentence(of: summary), "Quick sync notes")
    }

    func testGistOfEmptySummaryIsEmpty() {
        XCTAssertEqual(MeetingGist.firstSentence(of: "   \n  "), "")
    }

    // MARK: - MeetingSummaryAbsence

    private func makeRow(
        meetingID: String,
        startedAt: Date,
        segmentCount: Int
    ) -> MeetingSummaryRow {
        MeetingSummaryRow(
            meetingID: meetingID,
            startedAt: startedAt,
            duration: 600,
            segmentCount: segmentCount,
            speakerCount: segmentCount > 0 ? 1 : 0,
            hasSummary: false,
            hasSystemLane: false
        )
    }

    func testAbsenceIsNobodySpokeWhenNoOlderThanNewestTranscript() {
        let now = Date()
        let transcribed = makeRow(meetingID: "with-transcript", startedAt: now.addingTimeInterval(-1000), segmentCount: 5)
        let silent = makeRow(meetingID: "silent", startedAt: now, segmentCount: 0)

        let reason = MeetingSummaryAbsence.reason(for: silent, among: [transcribed, silent])
        XCTAssertEqual(reason, .nobodySpoke)
        XCTAssertEqual(reason.listReason, "no transcript")
        XCTAssertEqual(reason.emptyStateHeading, "Nobody spoke during this meeting")
    }

    func testAbsenceIsBeforeTranscriptsWhenOlderThanNewestTranscript() {
        let now = Date()
        let old = makeRow(meetingID: "old", startedAt: now.addingTimeInterval(-100_000), segmentCount: 0)
        let recentWithTranscript = makeRow(meetingID: "recent", startedAt: now, segmentCount: 5)

        let reason = MeetingSummaryAbsence.reason(for: old, among: [old, recentWithTranscript])
        XCTAssertEqual(reason, .beforeTranscripts)
        XCTAssertEqual(reason.listReason, "recorded before transcripts existed")
        XCTAssertEqual(reason.emptyStateHeading, "Recorded before transcripts existed")
    }

    func testAbsenceIsNeutralWhenNoMeetingHasATranscriptAtAll() {
        let now = Date()
        let onlyMeeting = makeRow(meetingID: "only", startedAt: now, segmentCount: 0)

        let reason = MeetingSummaryAbsence.reason(for: onlyMeeting, among: [onlyMeeting])
        XCTAssertEqual(reason, .neutral)
        XCTAssertEqual(reason.listReason, "no transcript")
        XCTAssertEqual(reason.emptyStateHeading, "No transcript for this meeting")
    }

    func testAMeetingWithNoSummaryYieldsTheRightAbsentReasonString() {
        // "No summary" and "no transcript" coincide in this codebase:
        // `MeetingStore.writeSegments` never writes `segments.jsonl` for an
        // empty transcript, so a meeting with nothing said in it has
        // neither a transcript nor anything to summarise. This is exactly
        // the case `MeetingSummaryAbsence` exists to explain.
        let now = Date()
        let transcribed = makeRow(meetingID: "has-one", startedAt: now.addingTimeInterval(-1), segmentCount: 3)
        let noSummaryMeeting = makeRow(meetingID: "no-summary", startedAt: now, segmentCount: 0)

        let reason = MeetingSummaryAbsence.reason(for: noSummaryMeeting, among: [transcribed, noSummaryMeeting])
        XCTAssertEqual(reason.listReason, "no transcript")
    }

    // MARK: - LibrarySection

    /// Rooted in a scratch directory, never `~/Library/Application Support/AED
    /// Whisper` - same fixture pattern as `MeetingBrowserTests`. Nothing here
    /// calls `reloadMeetings()` (via `show()` or `libraryDidBecomeVisible()`),
    /// so the store is never actually read; a temp root is used anyway so
    /// that stays true even if that changes later.
    @MainActor
    private func makeController() -> MeetingWindowController {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-window-controller-\(UUID().uuidString)", isDirectory: true)
        let browser = MeetingBrowser(store: MeetingStore(rootDirectory: root))
        return MeetingWindowController(browser: browser)
    }

    /// `libraryContentView()` builds the content view once and hands back the
    /// same instance on every later call - the section is not rebuilt each
    /// time the library sidebar switches back to it.
    @MainActor
    func testLibraryContentViewReturnsTheSameInstanceOnASecondCall() {
        let controller = makeController()
        let first = controller.libraryContentView()
        let second = controller.libraryContentView()
        XCTAssertTrue(first === second)
    }

    // Whatever this controller's own tests prove about its content, reached
    // through `libraryContentView()` instead of through a window: nothing.
    // Every test above this section exercises `SpeakerColorAssigner`,
    // `MeetingGist` and `MeetingSummaryAbsence` directly - plain value types
    // with no dependency on `MeetingWindowController`, its table views, or any
    // view it builds. None of them ever touch `libraryContentView()`, `show()`,
    // or the panel, so there is no existing content-level coverage for this
    // change to carry forward through the new entry point; the class doc
    // comment above already says as much ("there is no UI test target in this
    // project"). `testLibraryContentViewReturnsTheSameInstanceOnASecondCall`
    // above is new coverage of the seam this task adds, not a port of
    // anything that existed before it.
}
