import XCTest
@testable import AEDWhisper

@MainActor
final class MeetingDialogueTests: XCTestCase {

    private func turn(_ speaker: String, _ start: Double, _ end: Double) -> MeetingDiarizer.Turn {
        MeetingDiarizer.Turn(speaker: speaker, start: start, end: end)
    }

    /// The diarizer splits on breaths. A reader wants turns, so neighbouring
    /// pieces of one person talking become one line.
    func testAdjacentTurnsFromOneSpeakerBecomeOne() {
        let tidied = MeetingDiarizer.tidy([
            turn("a", 0, 4),
            turn("a", 4.3, 9),
            turn("b", 9.5, 14)
        ])
        XCTAssertEqual(tidied.count, 2)
        XCTAssertEqual(tidied.first?.start, 0)
        XCTAssertEqual(tidied.first?.end, 9)
        XCTAssertEqual(tidied.last?.speaker, "b")
    }

    /// A gap long enough to be a real handover is not merged, even for the same
    /// voice returning later.
    func testALongGapKeepsTurnsApart() {
        let tidied = MeetingDiarizer.tidy([turn("a", 0, 4), turn("a", 30, 36)])
        XCTAssertEqual(tidied.count, 2)
    }

    /// Scraps shorter than a second are a cough or an overlap, and asking the
    /// recogniser for them costs a second each.
    func testScrapsAreDropped() {
        let tidied = MeetingDiarizer.tidy([
            turn("a", 0, 0.4),
            turn("b", 1, 8)
        ])
        XCTAssertEqual(tidied.map(\.speaker), ["b"])
    }

    /// Labels are stable and follow who spoke first, because the diarizer's own
    /// ids are arbitrary strings.
    func testLabelsFollowFirstHeardOrder() {
        let order = ["cluster_7", "cluster_2"]
        XCTAssertEqual(MeetingDiarizer.label(for: "cluster_7", in: order), "Speaker 1")
        XCTAssertEqual(MeetingDiarizer.label(for: "cluster_2", in: order), "Speaker 2")
        XCTAssertEqual(MeetingDiarizer.label(for: "unknown", in: order), "unknown")
    }

    /// The record has to carry the sections a meeting is read for, and must say
    /// out loud that suggestions are the model's own.
    func testSummaryPromptAsksForEverySectionAndForbidsInvention() {
        let prompt = MeetingCoordinator.summaryPrompt(body: "…", speakerCount: 3)
        for section in ["What this was about", "Key points", "Decisions", "Commitments",
                        "My actions", "Team actions", "Suggested next steps", "Open questions"] {
            XCTAssertTrue(prompt.contains(section), "missing section: \(section)")
        }
        XCTAssertTrue(prompt.contains("Do not invent facts, names, numbers or commitments"))
        XCTAssertTrue(prompt.contains("Speaker 1"), "a multi-voice meeting must explain the labels")
        // The record is read by a person, not a markdown renderer.
        XCTAssertTrue(prompt.contains("No markdown"))
    }

    /// The prompt already said "use the language the meeting was held in" and
    /// the model answered in English anyway: English section headings pull the
    /// whole answer into English. So the language is named, and its headings
    /// are given in it.
    func testAUkrainianMeetingIsAskedForUkrainianFirstThenEnglish() {
        let prompt = MeetingCoordinator.summaryPrompt(
            body: "треба зробити це сьогодні",
            speakerCount: 2,
            language: .ukrainian
        )
        XCTAssertTrue(prompt.contains("in Ukrainian"), "the language has to be named, not implied")
        XCTAssertTrue(prompt.contains("Про що це було"), "its headings must be in its own words")
        XCTAssertTrue(prompt.contains("again in English"))
    }

    /// An English meeting gets one record, not the same text twice.
    func testAnEnglishMeetingIsNotAskedToRepeatItself() {
        let prompt = MeetingCoordinator.summaryPrompt(
            body: "we should ship on friday",
            speakerCount: 1,
            language: .latin
        )
        XCTAssertFalse(prompt.contains("Write the record TWICE"))
        XCTAssertTrue(prompt.contains("What this was about"))
    }

    func testASingleVoiceMeetingIsNotToldAboutSpeakerLabels() {
        let prompt = MeetingCoordinator.summaryPrompt(body: "…", speakerCount: 1)
        XCTAssertTrue(prompt.contains("one person speaking"))
        XCTAssertFalse(prompt.contains("Speaker 2"))
    }
}
