import XCTest
@testable import AEDWhisper

/// Two source-scan contracts from the same pass, both proved by reading
/// `Sources/WhisperType` back rather than by trusting a comment:
///
/// - A. One violet: `SpeakerColorAssigner.you`
///   (`MeetingWindowController.swift:18`), `AppDelegate.meetingRecordTint`
///   and the deleted `AppDelegate.meetingSummaryTint` were three
///   independently-tuned "You" violets for one concept. Each now reads
///   `DesignTokens.Color.accentIdentity` (or its one documented
///   exception, `accentIdentityGlyph`, for the sub-8pt transcript dot) -
///   the literal itself must be spelled exactly once in the whole
///   codebase, at its own token declaration.
/// - B. Dead code: `OverlayTransitionCurve` and
///   `OverlayMath.interpolatedTransition(progress:curve:)`
///   (`loop/evidence/audit-function-20260904.md`, finding 6) had zero
///   references anywhere outside their own declarations. Deleted rather
///   than wired up, so both identifiers should now be entirely absent.
final class OneVioletTests: XCTestCase {

    // MARK: - A. One violet

    /// `DesignTokens.swift` is where the token is actually declared, and
    /// `NotchAssistantPanel.swift` is the one file `DesignTokens.swift`'s
    /// own top doc comment names as "not changed... the audit that led
    /// here treats it as 'do not change'" - the approved original these
    /// colours were read out of, already pinned by
    /// `DesignTokensTests.testAccentIdentityIsTheApprovedPanelsOwnValue`
    /// rather than asked to give up its own literal. Every other file is
    /// fair game: the violet must be spelled once.
    func testNoIndependentVioletLiteralSurvivesOutsideItsOneToken() throws {
        let bannedLiterals = [
            "calibratedRed: 0.62, green: 0.42",
            "calibratedRed: 0.80, green: 0.50",
            "calibratedRed: 0.72, green: 0.64"
        ]
        let sources = try Self.codeOnlySources(excluding: ["DesignTokens.swift", "NotchAssistantPanel.swift"])
        for (name, code) in sources {
            for literal in bannedLiterals {
                XCTAssertFalse(
                    code.contains(literal),
                    "\(name) still spells out the violet literal `\(literal)` directly instead of " +
                    "referencing DesignTokens.Color.accentIdentity/accentIdentityGlyph"
                )
            }
        }
    }

    // MARK: - B. Dead code

    /// Both symbols should now be entirely absent - not merely unreferenced,
    /// since their own declarations are the two things being deleted.
    func testDeadOverlayTransitionIdentifiersAreFullyRemoved() throws {
        let bannedIdentifiers = ["OverlayTransitionCurve", "interpolatedTransition"]
        let sources = try Self.codeOnlySources()
        for (name, code) in sources {
            for identifier in bannedIdentifiers {
                XCTAssertFalse(code.contains(identifier), "\(name) still references dead identifier `\(identifier)`")
            }
        }
    }

    // MARK: - Fixture

    /// Every `.swift` file directly in `Sources/WhisperType`, found the
    /// same way `DesignTokensTests` and `AssistantSessionTests` already
    /// find their own single file - three directories up from this file
    /// (`WhisperTypeTests` -> `Tests` -> repo root), back down into
    /// `Sources/WhisperType` - with `///` doc-comment lines stripped
    /// first, the same exclusion those two tests already apply before
    /// scanning, so a file's own prose explaining what it removed cannot
    /// trip the very scan that prose is describing.
    private static func codeOnlySources(
        excluding excludedFileNames: Set<String> = []
    ) throws -> [(name: String, code: String)] {
        let sourcesDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType")

        let urls = try FileManager.default
            .contentsOfDirectory(at: sourcesDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .filter { !excludedFileNames.contains($0.lastPathComponent) }
        XCTAssertFalse(urls.isEmpty, "expected .swift files in \(sourcesDirectory.path)")

        return try urls.map { url in
            let fullSource = try String(contentsOf: url, encoding: .utf8)
            let codeOnly = fullSource
                .split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("///") }
                .joined(separator: "\n")
            return (url.lastPathComponent, codeOnly)
        }
    }
}
