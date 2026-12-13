import AppKit
import XCTest
@testable import AEDWhisper

/// F4 (31 October): "Голос збігся з відомим відбитком: стрічка питає «це
/// Оля?» одним кліком." The hints are the naming window's own.
final class NotchNameHintTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("notch-name-hint-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
    }

    private func segment(_ meetingID: String, lane: Lane, ordinal: Int, speakerID: String, startMs: Int, profileID: String? = nil) -> MeetingSegment {
        MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: lane, ordinal: ordinal),
            meetingID: meetingID, speakerID: speakerID, profileID: profileID,
            startMs: startMs, endMs: startMs + 3_000, text: "привіт", textEdited: nil, language: "uk",
            sttConfidence: nil, diarizationConfidence: nil, isPartial: false, lane: lane, chunkIndex: 0
        )
    }

    private func voice(_ seed: Float, noise: Float = 0) -> [Float] {
        (0..<32).map { index in sin(Float(index) * seed) + noise * sin(Float(index) * 7.3) }
    }

    private func speaker(_ id: String, name: String?, _ embedding: [Float]) -> SpeakerDirectory.Speaker {
        SpeakerDirectory.Speaker(id: id, name: name, embedding: embedding, firstHeard: now, lastHeard: now, totalSeconds: 30, sampleFile: nil)
    }

    func testAConfidentMatchForAnUnnamedGuestBecomesAHintAndNamedOnesDoNot() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-2026-10-31-020000"
        try store.writeSegments([
            segment(meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0),
            segment(meetingID, lane: .system, ordinal: 1, speakerID: "Speaker 2", startMs: 3_000, profileID: "p-ivan"),
            segment(meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 6_000),
        ], for: meetingID)
        try store.writeVoicePrints(["Speaker 1": voice(1.0, noise: 0.05), "Speaker 2": voice(2.0, noise: 0.05)], for: meetingID)
        var directory = SpeakerDirectory()
        directory.speakers = [speaker("p-olya", name: "Оля", voice(1.0)), speaker("p-ivan", name: "Іван", voice(2.0))]

        let hints = NotchNameHint.hints(meetingID: meetingID, store: store, directory: directory, language: .ukrainian)

        XCTAssertEqual(hints.map(\.speakerID), ["Speaker 1"])
        XCTAssertEqual(hints.first?.profileName, "Оля")
        XCTAssertEqual(hints.first?.profileID, "p-olya")
        XCTAssertGreaterThanOrEqual(hints.first?.score ?? 0, SpeakerDirectory.matchThreshold)
    }

    func testAProfileWithoutANameIsNoHint() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-2026-10-31-020100"
        try store.writeSegments([segment(meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0)], for: meetingID)
        try store.writeVoicePrints(["Speaker 1": voice(1.0, noise: 0.05)], for: meetingID)
        var directory = SpeakerDirectory()
        directory.speakers = [speaker("p-unknown", name: nil, voice(1.0))]
        XCTAssertEqual(NotchNameHint.hints(meetingID: meetingID, store: store, directory: directory, language: .ukrainian), [])
    }

    func testTheLinesFollowTheLanguage() {
        let hint = NotchNameHint(meetingID: "m", speakerID: "Speaker 1", profileID: "p", profileName: "Оля", score: 0.82, language: .ukrainian)
        let lines = NotchNameHintWording.lines(for: hint)
        XCTAssertEqual(lines.primary, "Speaker 1 схожий на голос «Оля». Це Оля?")
        XCTAssertEqual(lines.secondary, "збіг 82% · так = підписати в конспекті")
        XCTAssertEqual([lines.yes, lines.no], ["Так", "Ні"])
        let english = NotchNameHintWording.lines(for: NotchNameHint(meetingID: "m", speakerID: "Speaker 2", profileID: "p", profileName: "Maya", score: 0.7, language: .unknown))
        XCTAssertEqual(english.primary, "Speaker 2 sounds like Maya. Is it Maya?")
        XCTAssertEqual([english.yes, english.no], ["Yes", "No"])
    }

    @MainActor
    func testTheDrawnHintOffersYesAndNoAndReportsTheDecision() throws {
        let controller = NotchAssistantPanelController()
        var decisions: [(String, Bool)] = []
        controller.onNameHintDecided = { decisions.append(($0.speakerID, $1)) }
        let hint = NotchNameHint(meetingID: "m", speakerID: "Speaker 1", profileID: "p", profileName: "Оля", score: 0.82, language: .ukrainian)
        controller.present(.nameHint(hint))
        defer { controller.present(.hidden) }
        let view = try XCTUnwrap(controller.contentViewForTesting)
        let buttons = Self.allViews(in: view).compactMap { $0 as? NSButton }.map(\.title)
        XCTAssertTrue(buttons.contains("Так") && buttons.contains("Ні"), "\(buttons)")
        let texts = Self.allViews(in: view).compactMap { $0 as? NSTextField }.map { $0.attributedStringValue.string.isEmpty ? $0.stringValue : $0.attributedStringValue.string }
        XCTAssertTrue(texts.contains { $0.hasSuffix("Speaker 1 схожий на голос «Оля». Це Оля?") }, "\(texts)")
        controller.decideNameHintForTesting(true)
        XCTAssertEqual(decisions.map(\.0), ["Speaker 1"])
        XCTAssertEqual(decisions.map(\.1), [true])
    }

    private static func allViews(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allViews(in: $0) }
    }
}
