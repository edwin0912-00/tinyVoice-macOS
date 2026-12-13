import XCTest
@testable import AEDWhisper

/// Dictation and meetings polish at their own rungs.
///
/// They used to share one switch. The glossary alone is right for dictation,
/// which was tuned for it and cannot wait; a meeting has already waited and
/// can afford the model. The owner asked for the two apart, and "apart" has to
/// mean the meeting lane actually reads its own setting - not merely that a
/// second key exists in UserDefaults.
final class MeetingPolishTests: XCTestCase {

    private func isolatedDefaults() -> UserDefaults {
        let name = "meeting-polish-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testDefaultIsGlossaryOnlySoNothingChangedWhenTheSettingAppeared() {
        XCTAssertEqual(MeetingPolishSettings.mode(defaults: isolatedDefaults()), .fastCorrect)
    }

    func testTheMeetingRungIsStoredUnderItsOwnKeyAndReadBack() {
        let defaults = isolatedDefaults()
        MeetingPolishSettings.setMode(.fastCorrectModelFull, defaults: defaults)
        XCTAssertEqual(MeetingPolishSettings.mode(defaults: defaults), .fastCorrectModelFull)
        // And dictation's switches are untouched by it - that is the whole point.
        XCTAssertNil(defaults.object(forKey: "autocorrect.enabled"))
        XCTAssertNil(defaults.object(forKey: "glossary.enabled"))
    }

    func testGarbageInTheStoreFallsBackToTheDefault() {
        let defaults = isolatedDefaults()
        defaults.set("not-a-mode", forKey: MeetingPolishSettings.key)
        XCTAssertEqual(MeetingPolishSettings.mode(defaults: defaults), .fastCorrect)
    }

    /// The rung a meeting runs at is the meeting's, whatever dictation is set
    /// to. `TextCorrector.correct(_:language:mode:)` with the model off is a
    /// pure function of the glossary, so this is checkable without Ollama:
    /// `.fast` must leave text alone, `.fastCorrect` must run the glossary.
    @MainActor
    func testThePolisherRunsAtTheMeetingRungNotDictations() async {
        let defaults = isolatedDefaults()
        let corrector = TextCorrector()

        MeetingPolishSettings.setMode(.fast, defaults: defaults)
        let raw = await MeetingPolisher(corrector: corrector, defaults: defaults)
            .correct("  hello there  ", language: nil)
        XCTAssertEqual(raw, "hello there", "at .fast the meeting lane must only trim")

        // Dictation's own rung, whatever it is, is not consulted: flip the
        // meeting rung alone and the behaviour follows it.
        MeetingPolishSettings.setMode(.fastCorrect, defaults: defaults)
        let glossaried = await MeetingPolisher(corrector: corrector, defaults: defaults)
            .correct("  hello there  ", language: nil)
        XCTAssertEqual(glossaried, corrector.glossaryOnly("hello there"),
                       "at .fastCorrect the meeting lane must run the glossary and nothing more")
    }
}
