import XCTest
@testable import AEDWhisper

/// `DesignTokens.swift`'s own contract - the pass that read a design audit
/// of `Sources/WhisperType` (10 hardcoded chromatic colours, three of them
/// separately-tuned "You" violets for one concept, 5 corner radii, 10 type
/// sizes, 10 stack spacings) into one named vocabulary, and applied it to
/// `LiveMeetingWindowController.swift` and `AssistantPanelView.swift` - the
/// surface a person has open for the entire length of every meeting, and
/// the audit's own worst offender.
///
/// Three things are asserted, and asserted separately:
///
/// - The identity colour is one value, with exactly one named, documented
///   exception - not three independently-tuned violets for "this is you".
/// - `DesignTokens`' own copies of the approved panel's values
///   (`NotchAssistantPanelController.youColour`/`guestColour`/
///   `bottomRadius`/`calloutGap`, and `SpeakerColorAssigner.you`) agree
///   with it exactly, so the token file and the surfaces it was read out
///   of can never quietly drift apart.
/// - The two applied files contain no hardcoded `systemFont(ofSize:` /
///   `monospacedDigitSystemFont(ofSize:` numeric literal and no raw
///   `calibratedRed:` literal - the same source-scanning technique
///   `AssistantPanelTests.testFileContainsNoPollingMechanism` and
///   `AssistantSessionTests.testFileNamesNoSendCapableSymbol` already use
///   for their own files.
final class DesignTokensTests: XCTestCase {

    // MARK: - 1. One identity colour, one documented exception

    /// Pinned to the approved panel's own literal
    /// (`NotchAssistantPanel.swift:148`) - a change here is a change to
    /// the app's one "this is you" colour, not something that should
    /// happen by editing some other call site.
    func testIdentityColourIsOneValue() {
        XCTAssertEqual(DesignTokens.Color.accentIdentity.redComponent, 0.72, accuracy: 0.0001)
        XCTAssertEqual(DesignTokens.Color.accentIdentity.greenComponent, 0.64, accuracy: 0.0001)
        XCTAssertEqual(DesignTokens.Color.accentIdentity.blueComponent, 1.00, accuracy: 0.0001)
        XCTAssertEqual(DesignTokens.Color.accentIdentity.alphaComponent, 1.0, accuracy: 0.0001)
    }

    func testAccentIdentityIsTheApprovedPanelsOwnValue() {
        XCTAssertEqual(DesignTokens.Color.accentIdentity, NotchAssistantPanelController.youColour)
    }

    func testAccentGuestIsTheApprovedPanelsOwnValue() {
        XCTAssertEqual(DesignTokens.Color.accentGuest, NotchAssistantPanelController.guestColour)
    }

    /// The one sanctioned second violet - `SpeakerColorAssigner.you`'s own
    /// literal (`MeetingWindowController.swift:18`) - must read as
    /// distinct from `accentIdentity`, or there would be nothing left to
    /// except: two names for the identical value is exactly the
    /// undocumented-duplicate problem this token file exists to end.
    /// "You" is the identity violet everywhere now (5 September, one violet
    /// instead of four); the glyph shade survives only as the value a dot
    /// under about 8 pt draws in. The earlier version of this test pinned
    /// `SpeakerColorAssigner.you` to the glyph shade - the pre-consolidation
    /// state, not the rule.
    func testAccentIdentityGlyphIsTheOnlyDocumentedException() {
        XCTAssertEqual(SpeakerColorAssigner.you, DesignTokens.Color.accentIdentity)
        XCTAssertNotEqual(DesignTokens.Color.accentIdentityGlyph, DesignTokens.Color.accentIdentity)
    }

    /// The audit's own count was three separately-tuned violets for one
    /// concept. Naming them does nothing if two of the three names
    /// silently point at the same value by accident, or if "identity" and
    /// "guest" - which must read apart at a glance in the transcript -
    /// ever converge.
    /// The teaching gold is pinned to the notch's own honey gold, at the
    /// full energy `amberFor()` reaches during a pass - rgb 255/208/116 in
    /// `overlay-core.js`. The menu row and the notch light are one colour
    /// or they are two colours, and two is what this pass removed.
    func testAccentTeachingIsTheNotchesOwnHoneyGold() {
        XCTAssertEqual(DesignTokens.Color.accentTeaching.redComponent, 255.0 / 255.0, accuracy: 0.0001)
        XCTAssertEqual(DesignTokens.Color.accentTeaching.greenComponent, 208.0 / 255.0, accuracy: 0.0001)
        XCTAssertEqual(DesignTokens.Color.accentTeaching.blueComponent, 116.0 / 255.0, accuracy: 0.0001)
        XCTAssertEqual(DesignTokens.Color.accentTeaching.alphaComponent, 1.0, accuracy: 0.0001)
    }

    func testTheThreeNamedAccentColoursStayDistinct() {
        let named = [
            DesignTokens.Color.accentIdentity,
            DesignTokens.Color.accentIdentityGlyph,
            DesignTokens.Color.accentGuest,
            DesignTokens.Color.accentTeaching
        ]
        for i in 0..<named.count {
            for j in (i + 1)..<named.count {
                XCTAssertNotEqual(named[i], named[j], "accent tokens at index \(i) and \(j) must stay distinct")
            }
        }
    }

    // MARK: - 2. The panel's own constants agree with the tokens

    func testRadiusLargeMatchesTheApprovedPanelsBottomRadius() {
        XCTAssertEqual(DesignTokens.Radius.large, NotchAssistantPanelController.bottomRadius)
    }

    func testSpacingSMatchesTheApprovedPanelsCalloutGap() {
        XCTAssertEqual(DesignTokens.Spacing.s, NotchAssistantPanelController.calloutGap)
    }

    // MARK: - 3. No hardcoded literal survives in the two applied files

    func testLiveMeetingWindowControllerHasNoHardcodedFontOrColourLiteral() throws {
        try assertNoHardcodedFontOrColourLiteral(inSourceNamed: "LiveMeetingWindowController.swift")
    }

    func testAssistantPanelViewHasNoHardcodedFontOrColourLiteral() throws {
        try assertNoHardcodedFontOrColourLiteral(inSourceNamed: "AssistantPanelView.swift")
    }

    // MARK: - Fixture

    /// Reads `Sources/WhisperType/<fileName>` the same way
    /// `AssistantPanelTests.testFileContainsNoPollingMechanism` and
    /// `AssistantSessionTests.testFileNamesNoSendCapableSymbol` already
    /// read their own file - `#filePath`, three directories up (this file
    /// -> `WhisperTypeTests` -> `Tests` -> repo root), back down into
    /// `Sources/WhisperType`. Doc-comment lines (`///`) are excluded before
    /// scanning, the same reasoning both of those tests already state for
    /// their own scan: this file's own comments freely name
    /// `systemFont(ofSize:`/`calibratedRed:` in prose to explain what was
    /// removed, which would fail a scan of itself and prove nothing.
    private func assertNoHardcodedFontOrColourLiteral(
        inSourceNamed fileName: String,
        callerFile: StaticString = #filePath,
        callerLine: UInt = #line
    ) throws {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/\(fileName)")
        let fullSource = try String(contentsOf: path, encoding: .utf8)
        let codeLines = fullSource
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("///") }

        for rawLine in codeLines {
            // A hardcoded call reads `systemFont(ofSize: 11` or
            // `monospacedDigitSystemFont(ofSize: 18` - a digit right after
            // the label. A token-driven call reads `ofSize: DesignTokens
            // .Font.captionSize` (or a local `...Size` constant) - never a
            // digit there. Checking for "ofSize:" followed by a digit
            // therefore catches both spellings of the audit's "hardcoded
            // systemFont(ofSize:" defect without tripping on the identical
            // AppKit API called correctly, through a token.
            if let range = rawLine.range(of: "ofSize:") {
                let rest = rawLine[range.upperBound...].drop(while: { $0 == " " })
                if let first = rest.first, first.isNumber {
                    XCTFail(
                        "\(fileName) has a hardcoded font size: \(rawLine.trimmingCharacters(in: .whitespaces))",
                        file: callerFile,
                        line: callerLine
                    )
                }
            }
            XCTAssertFalse(
                rawLine.contains("calibratedRed:"),
                "\(fileName) has a hardcoded colour literal: \(rawLine.trimmingCharacters(in: .whitespaces))",
                file: callerFile,
                line: callerLine
            )
        }
    }
}
