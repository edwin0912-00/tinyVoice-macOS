import XCTest
@testable import AEDWhisper

/// The rules of the panel under the notch, enumerated with no view in reach.
final class NotchAssistantPanelModelTests: XCTestCase {

    private let lines = [
        NotchTranscriptRow(segmentID: "s1", speaker: "You", text: "one"),
        NotchTranscriptRow(segmentID: "s2", speaker: "Speaker 1", text: "two"),
        NotchTranscriptRow(segmentID: "s3", speaker: "You", text: "three")
    ]
    private let observed: AssistantPanelContent = .rows([
        AssistantPanelRow(kind: .topic, text: "the launch", source: "rolling summary", isGuess: false, anchorSegmentID: "s2")
    ])

    func testHiddenWhenTheLevelIsOff() {
        XCTAssertEqual(
            NotchAssistantPanelModel.state(level: .off, panelEnabled: true, isRecording: true, transcript: lines, observations: observed),
            .hidden
        )
    }

    func testHiddenWhenThePreferenceIsOffWhateverElseIsTrue() {
        // The quiet mode the owner asked for: notch glows, nothing under it.
        XCTAssertEqual(
            NotchAssistantPanelModel.state(level: .answering, panelEnabled: false, isRecording: true, transcript: lines, observations: observed),
            .hidden
        )
    }

    func testHiddenWhenNotRecording() {
        XCTAssertEqual(
            NotchAssistantPanelModel.state(level: .answering, panelEnabled: true, isRecording: false, transcript: lines, observations: observed),
            .hidden
        )
    }

    func testWatchingShowsTheTranscript() {
        XCTAssertEqual(
            NotchAssistantPanelModel.state(level: .watching, panelEnabled: true, isRecording: true, transcript: lines, observations: observed),
            .transcript(lines)
        )
    }

    func testAnsweringKeepsTheTranscriptAndAnchoredCalloutsTogether() {
        guard case .rows(let rows) = observed else { return XCTFail() }
        XCTAssertEqual(
            NotchAssistantPanelModel.state(level: .answering, panelEnabled: true, isRecording: true, transcript: lines, observations: observed),
            .answers(transcript: lines, callouts: rows)
        )
    }

    /// Answers with nothing to say is still Answers. The old rule showed the
    /// transcript instead, and the two modes became indistinguishable.
    func testAnsweringWithNothingYetIsStillAnswersNotTheTranscript() {
        for empty in [AssistantPanelContent.empty, .off, .rows([])] {
            XCTAssertEqual(
                NotchAssistantPanelModel.state(level: .answering, panelEnabled: true, isRecording: true, transcript: lines, observations: empty),
                .answers(transcript: lines, callouts: []),
                "\(empty)"
            )
        }
    }

    func testWatchesAndAnswersNeverLookTheSame() {
        let watches = NotchAssistantPanelModel.state(level: .watching, panelEnabled: true, isRecording: true, transcript: lines, observations: .empty)
        let answers = NotchAssistantPanelModel.state(level: .answering, panelEnabled: true, isRecording: true, transcript: lines, observations: .empty)
        XCTAssertNotEqual(watches, answers)
    }

    func testTheTranscriptIsCappedToTheNewestLines() {
        let many = (0..<20).map { NotchTranscriptRow(speaker: "You", text: "line \($0)") }
        let state = NotchAssistantPanelModel.state(level: .watching, panelEnabled: true, isRecording: true, transcript: many, observations: .empty)
        guard case .transcript(let shown) = state else { return XCTFail("expected a transcript") }
        XCTAssertEqual(shown.count, NotchAssistantPanelModel.transcriptRowLimit)
        XCTAssertEqual(shown.last?.text, "line 19", "the newest line is kept, the oldest dropped")
    }

    func testCalloutResolvesToTheNewestVisibleMatchingSegment() throws {
        let callouts = [
            AssistantPanelRow(kind: .topic, text: "old", source: "memory", isGuess: false, anchorSegmentID: "s1"),
            AssistantPanelRow(kind: .contradiction, text: "new", source: "27 August", isGuess: false, anchorSegmentID: "s3"),
            AssistantPanelRow(kind: .answerStatement, text: "unanchored", source: "guess", isGuess: true)
        ]

        let resolved = try XCTUnwrap(NotchAnchoredCallout.resolve(transcript: lines, callouts: callouts))
        XCTAssertEqual(resolved.transcriptRow.segmentID, "s3")
        XCTAssertEqual(resolved.callout.text, "new")
    }

    func testCalloutDoesNotAttachByTextWhenTheSegmentIDDoesNotMatch() {
        let sameTextWrongID = AssistantPanelRow(
            kind: .topic,
            text: "three",
            source: "memory",
            isGuess: false,
            anchorSegmentID: "different-id"
        )

        XCTAssertNil(NotchAnchoredCallout.resolve(transcript: lines, callouts: [sameTextWrongID]))
    }

    func testPreviewExercisesTheAnchoredCalloutState() {
        guard case .answers(let transcript, let callouts) = NotchAssistantPanelModel.previewState() else {
            return XCTFail("preview must exercise Answers and its callout")
        }
        XCTAssertNotNil(NotchAnchoredCallout.resolve(transcript: transcript, callouts: callouts))
    }

    func testThePreferenceDefaultsToVisible() {
        let name = "notch-panel-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        XCTAssertTrue(NotchAssistantPanelSettings.isVisible(defaults: defaults))
        NotchAssistantPanelSettings.setVisible(false, defaults: defaults)
        XCTAssertFalse(NotchAssistantPanelSettings.isVisible(defaults: defaults))
        defaults.removePersistentDomain(forName: name)
    }
}

/// The controller follows the state it is given and moves by fading.
@MainActor
final class NotchAssistantPanelControllerTests: XCTestCase {

    func testPresentingTheSameStateTwiceIsANoOp() {
        let controller = NotchAssistantPanelController()
        controller.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        let rows = [NotchTranscriptRow(speaker: "You", text: "hello")]
        controller.present(.transcript(rows))
        XCTAssertEqual(controller.presented, .transcript(rows))
        controller.present(.transcript(rows))
        XCTAssertEqual(controller.presented, .transcript(rows))
    }

    func testHiddenIsAStateTheControllerRecords() {
        let controller = NotchAssistantPanelController()
        controller.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        controller.present(.transcript([NotchTranscriptRow(speaker: "You", text: "hi")]))
        controller.present(.hidden)
        XCTAssertEqual(controller.presented, .hidden)
    }

    /// Motion is asserted by its constants being real motion, not jumps: a
    /// zero here is a jump, and a jump was the complaint. The panel grows out
    /// of the notch and retracts into it; retract is quicker than reveal on
    /// purpose, because closing should feel lighter than opening.
    func testTransitionsAreMotionNotJumps() {
        XCTAssertGreaterThanOrEqual(NotchAssistantPanelController.revealSeconds, 0.3)
        XCTAssertGreaterThanOrEqual(NotchAssistantPanelController.retractSeconds, 0.2)
        XCTAssertLessThan(NotchAssistantPanelController.retractSeconds, NotchAssistantPanelController.revealSeconds)
        XCTAssertGreaterThanOrEqual(NotchAssistantPanelController.rowRiseSeconds, 0.3)
    }

    /// No sharp corners anywhere: the glass is the system's own rounded
    /// shape, and the radius is generous. The owner's verdict on the masked
    /// version was "Windows 95"; the mask is gone and this pins that.
    func testTheGlassHasRoundCornersAndNoMask() {
        XCTAssertGreaterThanOrEqual(NotchAssistantPanelController.bottomRadius, 24)
        XCTAssertEqual(NotchAssistantPanelController.shoulderDrop, 8, "the tuck under the notch, not a shoulder")
    }

    func testAnswersControllerConsumesTheResolvedAnchoredCallout() throws {
        let controller = NotchAssistantPanelController()
        controller.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        let transcript = [
            NotchTranscriptRow(segmentID: "s1", speaker: "You", text: "ship Friday")
        ]
        let callout = AssistantPanelRow(
            kind: .contradiction,
            text: "Earlier decision says Monday",
            source: "27 August",
            isGuess: false,
            anchorSegmentID: "s1"
        )

        controller.present(.answers(transcript: transcript, callouts: [callout]))

        XCTAssertEqual(controller.presentedCallout?.transcriptRow.segmentID, "s1")
        XCTAssertEqual(controller.presentedCallout?.callout, callout)
    }

    func testCalloutFrameStaysRightOfThePanelAndTracksTheAnchor() {
        let panel = CGRect(x: 460, y: 700, width: 520, height: 180)
        let anchor = CGRect(x: 24, y: 62, width: 220, height: 42)
        let size = CGSize(width: NotchAssistantPanelController.calloutWidth, height: 96)
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

        let frame = NotchAssistantPanelController.calloutFrame(
            panelFrame: panel,
            anchorFrame: anchor,
            calloutSize: size,
            screenFrame: screen
        )

        XCTAssertEqual(frame.minX, panel.maxX + NotchAssistantPanelController.calloutGap)
        XCTAssertEqual(frame.midY, panel.minY + anchor.midY)
        XCTAssertLessThanOrEqual(frame.maxX, screen.maxX - NotchAssistantPanelController.calloutScreenInset)
    }

    func testRowsWithoutIDsAreNeverUnderlinedAsAnAnchor() {
        XCTAssertFalse(NotchAssistantPanelController.shouldUnderline(segmentID: nil, anchorSegmentID: nil))
        XCTAssertFalse(NotchAssistantPanelController.shouldUnderline(segmentID: "s1", anchorSegmentID: nil))
        XCTAssertTrue(NotchAssistantPanelController.shouldUnderline(segmentID: "s1", anchorSegmentID: "s1"))
    }

    func testStaleRetractionCannotOrderOutANewerVisibleState() {
        XCTAssertTrue(
            NotchAssistantPanelController.shouldFinishRetraction(
                startedGeneration: 4,
                currentGeneration: 4,
                isStillHidden: true
            )
        )
        XCTAssertFalse(
            NotchAssistantPanelController.shouldFinishRetraction(
                startedGeneration: 4,
                currentGeneration: 5,
                isStillHidden: false
            )
        )
    }

    func testApertureSelectsItsOwnSecondaryScreen() {
        let screens = [
            CGRect(x: 0, y: 0, width: 1728, height: 1117),
            CGRect(x: 1728, y: 0, width: 1512, height: 982)
        ]
        let secondaryNotch = CGRect(x: 2390, y: 950, width: 185, height: 32)

        XCTAssertEqual(
            NotchAssistantPanelController.screenIndex(containing: secondaryNotch, screenFrames: screens),
            1
        )
    }
}

/// Sample lines for the render probe and the callout test. Test-only since
/// 5 September: a production preview hook had put these words on the
/// owner's real screen.
extension NotchAssistantPanelModel {
    static func previewState() -> NotchPanelState {
        let transcript = [
            NotchTranscriptRow(segmentID: "preview-1", speaker: "Надя", text: "давай перенесемо запуск на пʼятницю"),
            NotchTranscriptRow(segmentID: "preview-2", speaker: "You", text: "іменування зроблю до четверга"),
            NotchTranscriptRow(segmentID: "preview-3", speaker: "Надя", text: "а клієнтам показуємо коли?"),
            NotchTranscriptRow(segmentID: "preview-4", speaker: "You", text: "клієнтам покажемо у пʼятницю")
        ]
        let callout = AssistantPanelRow(
            kind: .contradiction,
            text: "Клієнтам покажемо у пʼятницю",
            source: "You at 0:48 - contradicts an earlier claim: \"клієнтам показуємо у четвер\"",
            isGuess: false,
            anchorSegmentID: "preview-4"
        )
        return .answers(transcript: transcript, callouts: [callout])
    }

}
