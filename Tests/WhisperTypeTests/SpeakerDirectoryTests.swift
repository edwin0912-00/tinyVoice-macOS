import XCTest
@testable import AEDWhisper

final class SpeakerDirectoryTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func voice(_ seed: Float, noise: Float = 0) -> [Float] {
        (0..<32).map { index in
            let base = sin(Float(index) * seed)
            return base + noise * sin(Float(index) * 7.3)
        }
    }

    func testTheSameVoiceIsRecognisedAgain() {
        var directory = SpeakerDirectory()
        let first = directory.observe(embedding: voice(0.3), seconds: 40, at: now)
        // The same person on another day: same voice, slightly different room.
        let second = directory.observe(embedding: voice(0.3, noise: 0.05), seconds: 25, at: now)

        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(directory.speakers.count, 1)
        XCTAssertEqual(directory.speakers.first?.totalSeconds, 65)
    }

    /// Merging two people under one name is the failure that matters, so the
    /// threshold is cautious and a clearly different voice becomes a new entry.
    func testADifferentVoiceBecomesItsOwnEntry() {
        var directory = SpeakerDirectory()
        directory.observe(embedding: voice(0.3), seconds: 10, at: now)
        directory.observe(embedding: voice(1.9), seconds: 10, at: now)
        XCTAssertEqual(directory.speakers.count, 2)
    }

    /// A name given once carries into every later meeting, which is the whole
    /// point of keeping the voice print.
    func testANamedVoiceIsNamedInLaterMeetings() {
        var directory = SpeakerDirectory()
        let speaker = directory.observe(embedding: voice(0.75), seconds: 30, at: now)
        directory.name(speaker.id, to: "Оля")

        let later = directory.observe(embedding: voice(0.75, noise: 0.04), seconds: 12, at: now)
        XCTAssertEqual(later.name, "Оля")
    }

    func testAnEmptyNameClearsRatherThanStoringBlank() {
        var directory = SpeakerDirectory()
        let speaker = directory.observe(embedding: voice(0.5), seconds: 5, at: now)
        directory.name(speaker.id, to: "Ім'я")
        directory.name(speaker.id, to: "   ")
        XCTAssertNil(directory.speakers.first?.name)
    }

    func testSimilarityIsBoundedAndSafeOnMismatchedInput() {
        let a = voice(0.4)
        XCTAssertEqual(SpeakerDirectory.cosineSimilarity(a, a), 1, accuracy: 0.0001)
        XCTAssertEqual(SpeakerDirectory.cosineSimilarity(a, []), 0)
        XCTAssertEqual(SpeakerDirectory.cosineSimilarity([], []), 0)
        XCTAssertEqual(SpeakerDirectory.cosineSimilarity(a, Array(repeating: 0, count: 32)), 0)
    }

    /// The longest turn is the cleanest sample of someone talking, so that is the
    /// one kept as their voice print.
    func testVoicePrintComesFromTheLongestTurn() {
        let turns = [
            MeetingDiarizer.Turn(speaker: "a", start: 0, end: 2, embedding: [1, 0]),
            MeetingDiarizer.Turn(speaker: "a", start: 5, end: 30, embedding: [0, 1]),
            MeetingDiarizer.Turn(speaker: "b", start: 31, end: 40, embedding: [1, 1])
        ]
        let prints = MeetingDiarizer.voicePrints(from: turns)
        XCTAssertEqual(prints["a"], [0, 1])
        XCTAssertEqual(prints["b"], [1, 1])
    }
}
