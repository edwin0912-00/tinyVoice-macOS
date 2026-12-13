import XCTest
@testable import AEDWhisper

/// `AssistantModes`: C2, the policy that answers "is this allowed right
/// now" - see that file's own doc comment for the guarantees under test
/// here. Every test builds its own `UserDefaults(suiteName:)` and tears
/// it down; none of them ever touches `UserDefaults.standard`.
final class AssistantModesTests: XCTestCase {

    /// A fresh, empty suite - torn down in `tearDown`. Mirrors
    /// `SoundFeedbackTests.testControllerLoadsEveryProvidedSoundAndPersistsSelection`
    /// and `WhisperTypeTests.testRecordingStoreRetainsFailureAndKeepsAudioAfterSuccess`.
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "AEDWhisper.AssistantModesTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
    }

    // MARK: - 1. The default is really off

    func testDefaultIsOffOnAnEmptyStoreAndPermitsNothing() {
        let policy = AssistantModePolicy(defaults: defaults)

        XCTAssertEqual(policy.state, .offDefault)
        XCTAssertEqual(policy.state.level, .off)

        for action in AssistantAction.allCases {
            XCTAssertFalse(policy.permits(action), "off must refuse \(action)")
        }
    }

    func testMissingKeyReadsBackOff() {
        // Nothing written at all.
        let policy = AssistantModePolicy(defaults: defaults)
        XCTAssertEqual(policy.state, .offDefault)
    }

    func testUnknownLevelStringReadsBackOff() {
        defaults.set("supersonicMode", forKey: "assistant.level")

        let policy = AssistantModePolicy(defaults: defaults)
        XCTAssertEqual(policy.state, .offDefault, "a level string this build recognises neither as current nor as a legacy value must read back off")
    }

    func testFutureVersionLevelStringReadsBackOff() {
        // A level this build has never heard of, exactly the shape a
        // newer build might write - not garbage, just unknown here.
        defaults.set("collaborative", forKey: "assistant.level")

        let policy = AssistantModePolicy(defaults: defaults)
        XCTAssertEqual(policy.state, .offDefault)
    }

    // MARK: - 2. permits matches the table, exhaustively

    func testPermitsMatchesTableExhaustively() {
        for level in AssistantLevel.allCases {
            let state = AssistantModeState(level: level)
            for action in AssistantAction.allCases {
                let expected = Self.expectedPermits(level: level, action: action)
                XCTAssertEqual(
                    state.permits(action),
                    expected,
                    "level=\(level) action=\(action): expected \(expected)"
                )
            }
        }
    }

    /// The table from this file's own doc comment, written out again by
    /// hand rather than derived from `AssistantModeState.permits(_:)` -
    /// so a mistake in that switch has something independent to disagree
    /// with.
    private static func expectedPermits(level: AssistantLevel, action: AssistantAction) -> Bool {
        let order: [AssistantLevel] = [.off, .watching, .answering]
        guard let index = order.firstIndex(of: level) else { return false }

        switch action {
        case .showLiveTranscript: return index >= 1 // watching
        case .showObservations: return index >= 1 // watching
        case .answerWhenAsked: return index >= 2 // answering
        case .writeDraft: return index >= 2 // answering
        case .translate: return index >= 2 // answering
        }
    }

    // MARK: - 3. Migration from the old four-rung ladder

    func testMigratesListenOnlyToOff() {
        defaults.set("listenOnly", forKey: "assistant.level")
        let policy = AssistantModePolicy(defaults: defaults)
        XCTAssertEqual(policy.state, AssistantModeState(level: .off))
    }

    func testMigratesLiveTranscriptToWatching() {
        defaults.set("liveTranscript", forKey: "assistant.level")
        let policy = AssistantModePolicy(defaults: defaults)
        XCTAssertEqual(policy.state, AssistantModeState(level: .watching))
    }

    func testMigratesAssistToAnswering() {
        defaults.set("assist", forKey: "assistant.level")
        let policy = AssistantModePolicy(defaults: defaults)
        XCTAssertEqual(policy.state, AssistantModeState(level: .answering))
    }

    func testMigratesProactiveToAnswering() {
        defaults.set("proactive", forKey: "assistant.level")
        let policy = AssistantModePolicy(defaults: defaults)
        XCTAssertEqual(policy.state, AssistantModeState(level: .answering), "proactive already permitted everything answering permits, so it maps to the same level as assist")
    }

    func testOldExtrasArrayIsIgnoredWithoutErrorDuringMigration() {
        // A leftover from the old model, sitting under a key this file
        // never reads any more - it must neither crash nor change the
        // migrated level.
        defaults.set("assist", forKey: "assistant.level")
        defaults.set(["draft", "translate", "mindReading"], forKey: "assistant.extras")

        let policy = AssistantModePolicy(defaults: defaults)
        XCTAssertEqual(policy.state, AssistantModeState(level: .answering), "an old extras array must be dropped silently, not poison the migrated level")
    }

    // MARK: - 4. Lowering the level removes what it permitted

    /// Proved through `permits(_:)`, not through an internal field - see
    /// `AssistantModes.swift`'s own doc comment, "Raising is explicit,
    /// taking away is not a separate mechanism".
    func testLoweringLevelRemovesWhatItPermittedProvenThroughPermits() {
        let policy = AssistantModePolicy(defaults: defaults)

        policy.setLevel(.answering)
        for action in AssistantAction.allCases {
            XCTAssertTrue(policy.permits(action), "answering must permit \(action)")
        }

        policy.setLevel(.watching)
        XCTAssertTrue(policy.permits(.showLiveTranscript))
        XCTAssertTrue(policy.permits(.showObservations))
        XCTAssertFalse(policy.permits(.answerWhenAsked), "watching must no longer permit answerWhenAsked once the level drops from answering")
        XCTAssertFalse(policy.permits(.writeDraft))
        XCTAssertFalse(policy.permits(.translate))

        policy.setLevel(.off)
        for action in AssistantAction.allCases {
            XCTAssertFalse(policy.permits(action), "off must refuse \(action)")
        }
    }

    func testRaisingLevelAgainRestoresExactlyWhatThatLevelPermitsNoMoreNoLess() {
        let policy = AssistantModePolicy(defaults: defaults)
        policy.setLevel(.answering)
        policy.setLevel(.off)
        policy.setLevel(.watching)

        XCTAssertTrue(policy.permits(.showLiveTranscript))
        XCTAssertTrue(policy.permits(.showObservations))
        XCTAssertFalse(policy.permits(.answerWhenAsked), "raising back only to watching must never resurrect answering's own permissions")
    }

    // MARK: - 5. Nothing can send

    /// This reads `AssistantModes.swift` from disk and checks that none of
    /// the symbols capable of putting text or data outside this file
    /// appear in its source. Stated honestly: this proves the file has no
    /// *direct reference* to any of them. It cannot prove anything about a
    /// type this file might one day be handed by a caller and could call
    /// itself - that is a limit of what a source-text scan can show, not a
    /// gap this test is pretending to close.
    func testFileNamesNoSendCapableSymbol() throws {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/AssistantModes.swift")
        let fullSource = try String(contentsOf: path, encoding: .utf8)

        // This file's own doc comment names every one of these symbols on
        // purpose, to explain the rule - scanning that prose back against
        // itself would fail regardless of what the code does, and prove
        // nothing. Only code lines are checked; `///` doc-comment lines
        // are excluded from the scan.
        let source = fullSource
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("///") }
            .joined(separator: "\n")

        let forbidden = [
            "NSPasteboard",
            "FocusedTextReplacer",
            "URLSession",
            "CGEvent",
            "NSWorkspace",
            "Process",
            "NSSharingService",
            "write(to:",
            "Data(contentsOf:",
        ]
        for symbol in forbidden {
            XCTAssertFalse(source.contains(symbol), "AssistantModes.swift must not reference \(symbol)")
        }
    }

    // MARK: - 6. Round-tripping through the store changes nothing

    func testRoundTrippingThroughStoreChangesNothingAndLevelNeverRises() {
        let writer = AssistantModePolicy(defaults: defaults)
        writer.setLevel(.answering)
        let written = writer.state

        // A fresh instance over the same suite - not the same object.
        let reader = AssistantModePolicy(defaults: UserDefaults(suiteName: suiteName)!)
        let readBack = reader.state

        XCTAssertEqual(readBack, written)
        XCTAssertEqual(readBack.level, written.level)
        XCTAssertFalse(readBack.level > written.level, "reading back must never raise the level")

        // Reading again, through either instance, must not itself mutate
        // anything - a second read is identical to the first.
        XCTAssertEqual(reader.state, readBack)
        XCTAssertEqual(writer.state, written)
    }

    // A test for a "hints in the notch" setting stood here. The setting is
    // gone: it was written and displayed and nothing ever read it, because
    // nothing renders an observation under the notch yet. Testing that a
    // switch wired to nothing stays independent of the level proved only that
    // two unrelated things were unrelated.

}
