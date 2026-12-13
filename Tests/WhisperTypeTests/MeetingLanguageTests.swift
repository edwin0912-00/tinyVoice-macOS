import XCTest
@testable import AEDWhisper

/// `LiveLanguageLock` on its own, without the `LiveTranscript`/`MeetingStore`
/// scaffolding: an explicit choice pins every window and never moves; Auto
/// forms a lock from agreeing votes and breaks it only on a real run of
/// disagreement. See the type's own doc comment in `MeetingLanguage.swift`
/// for the two measured failures (never locking, locking forever) this
/// balances, and decisions 66/74/87 for the history. Integration-level
/// proof that `LiveTranscript` actually hands the recognizer the code this
/// struct produces lives in `LiveTranscriptTests.swift`.
final class LiveLanguageLockTests: XCTestCase {

    // MARK: - Explicit choice

    func testAnExplicitChoiceIsLockedFromTheFirstWindow() {
        let lock = LiveLanguageLock(explicit: "uk")
        XCTAssertEqual(lock.current, "uk")
    }

    /// An explicit choice is not merely a starting value Auto's votes could
    /// later overrule - it is never even asked to vote. Feeding it text in
    /// two other languages, repeatedly, must not move it a single step.
    func testExplicitChoiceIgnoresVotesAndNeverBreaks() {
        var lock = LiveLanguageLock(explicit: "ru")
        for text in [
            "ми сьогодні говоримо про запуск",
            "GitHub or if it is an important task",
            "мы это сделаем после встречи",
            "this is clearly an english sentence",
            "we should finish this today",
            "please send the final report"
        ] {
            lock.castVote(recognizedText: text)
            XCTAssertEqual(lock.current, "ru", "an explicit choice must never move, whatever the recognised text says")
        }
    }

    // MARK: - Auto: forming a lock

    /// Three agreeing votes lock the lane; one or two do not - the exact
    /// bar decision 74 measured and decision 87 later removed only because
    /// the lock could not yet break. Forming the lock is unchanged here.
    func testAutoLocksAfterThreeAgreeingVotesAndNotBefore() {
        var lock = LiveLanguageLock(explicit: nil)
        XCTAssertNil(lock.current)

        lock.castVote(recognizedText: "ми сьогодні говоримо про запуск")
        XCTAssertNil(lock.current, "one vote is not agreement")

        lock.castVote(recognizedText: "треба перенести його на пʼятницю")
        XCTAssertNil(lock.current, "two votes still are not three")

        lock.castVote(recognizedText: "і ще подивитись на іменування")
        XCTAssertEqual(lock.current, "uk", "three agreeing votes lock the lane")
    }

    /// One vote apiece for three different languages is not agreement on
    /// any of them - the lane must stay unpinned exactly as it does today
    /// while nothing has been decided yet.
    func testAutoStaysUnlockedWhenVotesNeverAgree() {
        var lock = LiveLanguageLock(explicit: nil)
        for text in [
            "ми сьогодні говоримо про запуск",
            "GitHub or if it is an important task",
            "мы это сделаем после встречи"
        ] {
            lock.castVote(recognizedText: text)
        }
        XCTAssertNil(lock.current, "one vote apiece for three languages is not agreement")
    }

    // MARK: - Auto: holding through noise

    /// The ordinary case: a single stray window that disagrees with an
    /// established lock - exactly the shape of the real flapping session
    /// (`meeting-2026-09-03-113154`, `uk` five times then one `es` slip)
    /// this lock exists to survive. One odd window must never cost the pin.
    func testTwoConsecutiveDisagreeingVotesDoNotBreakALock() {
        var lock = LiveLanguageLock(explicit: nil)
        for text in [
            "ми сьогодні говоримо про запуск",
            "треба перенести його на пʼятницю",
            "і ще подивитись на іменування"
        ] {
            lock.castVote(recognizedText: text)
        }
        XCTAssertEqual(lock.current, "uk")

        lock.castVote(recognizedText: "this is clearly an english sentence")
        XCTAssertEqual(lock.current, "uk", "one disagreeing window must not break the lock")

        lock.castVote(recognizedText: "we should finish this today")
        XCTAssertEqual(lock.current, "uk", "two disagreeing windows must still not break the lock")
    }

    // MARK: - Auto: breaking on a real switch

    /// The other real failure: three genuinely English windows in a row
    /// while pinned to Ukrainian (decision 87's "forced through Ukrainian"
    /// case). The third consecutive agreeing disagreement breaks the lock,
    /// which then re-votes from nothing - two more English windows are not
    /// yet three fresh votes, so it takes a full new count to re-lock, this
    /// time onto the language the room actually switched to.
    func testThreeConsecutiveDisagreeingVotesBreakALockAndItReVotesFromEmpty() {
        var lock = LiveLanguageLock(explicit: nil)
        for text in [
            "ми сьогодні говоримо про запуск",
            "треба перенести його на пʼятницю",
            "і ще подивитись на іменування"
        ] {
            lock.castVote(recognizedText: text)
        }
        XCTAssertEqual(lock.current, "uk")

        lock.castVote(recognizedText: "this is clearly an english sentence")
        XCTAssertEqual(lock.current, "uk")
        lock.castVote(recognizedText: "we should finish this today")
        XCTAssertEqual(lock.current, "uk")
        lock.castVote(recognizedText: "please send the final report")
        XCTAssertNil(lock.current, "a real run of three consecutive disagreeing windows breaks the lock")

        lock.castVote(recognizedText: "today the release finally shipped")
        XCTAssertNil(lock.current, "re-voting from empty - one fresh vote is not three")
        lock.castVote(recognizedText: "the team is happy with progress")
        XCTAssertNil(lock.current, "still only two fresh votes")
        lock.castVote(recognizedText: "everyone agreed on the plan")
        XCTAssertEqual(lock.current, "en", "three fresh agreeing votes re-lock, this time to the new language")
    }

    /// The break needs a run, not a total: a window that agrees with the
    /// lock resets any disagreement building against it, so a meeting that
    /// wanders back and forth without ever repeating the same alternative
    /// three times running never loses its pin.
    func testAnAgreeingVoteResetsAPartialDisagreementStreak() {
        var lock = LiveLanguageLock(explicit: nil)
        for text in [
            "ми сьогодні говоримо про запуск",
            "треба перенести його на пʼятницю",
            "і ще подивитись на іменування"
        ] {
            lock.castVote(recognizedText: text)
        }
        XCTAssertEqual(lock.current, "uk")

        lock.castVote(recognizedText: "this is clearly an english sentence")
        lock.castVote(recognizedText: "we should finish this today")
        // Back to Ukrainian for one window - the two-long English streak
        // must not carry through it.
        lock.castVote(recognizedText: "ми сьогодні говоримо про запуск")
        XCTAssertEqual(lock.current, "uk", "an agreeing window resets the disagreement streak")

        lock.castVote(recognizedText: "this is clearly an english sentence")
        lock.castVote(recognizedText: "we should finish this today")
        XCTAssertEqual(lock.current, "uk", "the restarted streak is only two long again, still not enough to break")
    }

    // MARK: - The setting itself

    func testTheSettingDefaultsToAutoAndRoundTrips() {
        let name = "meeting-language-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        XCTAssertEqual(MeetingLanguageSettings.choice(defaults: defaults), .auto)
        XCTAssertNil(MeetingLanguageSettings.Choice.auto.explicitCode)
        MeetingLanguageSettings.setChoice(.russian, defaults: defaults)
        XCTAssertEqual(MeetingLanguageSettings.choice(defaults: defaults), .russian)
        XCTAssertEqual(MeetingLanguageSettings.choice(defaults: defaults).explicitCode, "ru")
        defaults.removePersistentDomain(forName: name)
    }
}
