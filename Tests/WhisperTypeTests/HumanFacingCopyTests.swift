import XCTest
import AppKit
@testable import AEDWhisper

/// The specific class of leak this task exists to remove: an internal
/// detail - a backend runtime's brand name, an operator symbol, a model
/// catalogue's own identifier - shown to a person as if it were the whole
/// message, rather than translated into what it means for them. Reported
/// 4 September against `AppDelegate.swift`, `GlossaryProposals.swift` and
/// `WhisperEngine.TranscriptionModel.label`.
///
/// Every check here builds the real, rendered `NSMenuItem` tree the app
/// itself constructs (`polishMenuItem()`, `transcriptionMenuItem()`,
/// `GlossaryProposalsMenu.items(pending:onAccept:onReject:)`) rather than
/// grepping this project's source text, so a title assembled at runtime
/// from an interpolated technical value - an Ollama model tag inside a
/// hint, say - is caught exactly like a hardcoded one would be, and a
/// grep over source would not catch it at all.
final class HumanFacingCopyTests: XCTestCase {

    // MARK: - Glossary proposals read as sentences, not code

    /// The exact case this task's brief cited: `GlossaryProposals.swift`
    /// used to render a keep proposal as `"<word> == keep  (seen 4x)"` -
    /// Swift's own equality operator, shown to a person who reads Ukrainian
    /// or Russian, not Swift.
    @MainActor
    func testKeepProposalRendersAsASentenceNotAComparison() throws {
        let proposal = GlossaryProposals.Proposal(
            source: "Кульчицький",
            replacement: "Кульчицький",
            kind: .keep,
            sightings: 4,
            example: "приклад",
            proposedAt: Date()
        )
        let items = GlossaryProposalsMenu.items(pending: [proposal], onAccept: { _ in }, onReject: { _ in })
        let title = try XCTUnwrap(items.first?.title)

        XCTAssertFalse(title.contains("=="), "leaked operator in: \(title)")
        XCTAssertTrue(title.contains("Кульчицький"), title)
        XCTAssertTrue(
            title.lowercased().contains("leave") || title.lowercased().contains("alone"),
            "should read as a sentence about protecting the word, not a comparison: \(title)"
        )
    }

    /// The alias sibling of the same bug: `"<source> -> <replacement>"` is
    /// how this file and `GlossaryTeacher` talk about a respelling to each
    /// other, not a sentence.
    @MainActor
    func testAliasProposalRendersAsASentenceNotAnArrow() throws {
        let proposal = GlossaryProposals.Proposal(
            source: "розробка",
            replacement: "розробки",
            kind: .alias,
            sightings: 4,
            example: "приклад",
            proposedAt: Date()
        )
        let items = GlossaryProposalsMenu.items(pending: [proposal], onAccept: { _ in }, onReject: { _ in })
        let title = try XCTUnwrap(items.first?.title)

        XCTAssertFalse(title.contains("->"), "leaked operator in: \(title)")
        XCTAssertFalse(title.contains("=="), title)
        XCTAssertTrue(title.contains("розробка") && title.contains("розробки"), title)
        XCTAssertTrue(title.contains(" to "), "should read as a sentence: change one word to the other: \(title)")
    }

    // MARK: - No backend brand name or operator in what Polish actually shows

    /// `Ollama` is the local runtime that powers text correction - never a
    /// choice a person makes, unlike a model name in the transcription
    /// picker below (see `TranscriptionModel.label`'s own doc comment for
    /// why that one is allowed to keep its technical name in parentheses).
    /// Its brand naming a Settings row is exactly what this task's brief
    /// reported: "Ollama did not answer - list may be incomplete" when
    /// nothing is installed, and "Missing: ollama pull <model>" when the
    /// bound model is not. A bare `AppDelegate()` has a nil `textCorrector`,
    /// so `installedModels` reads as empty - exactly the first condition -
    /// which is what makes this provable without touching Ollama or real
    /// `UserDefaults.standard` (see this suite's sibling
    /// `SettingsWindowControllerTests`' own doc comment on that rule).
    @MainActor
    func testPolishMenuNeverNamesTheCorrectionRuntimeOrUsesAnOperator() {
        let appDelegate = AppDelegate()
        let titles = allMenuItemTitles(in: appDelegate.polishMenuItem())

        XCTAssertFalse(titles.isEmpty)
        for title in titles {
            XCTAssertFalse(title.lowercased().contains("ollama"), "leaked runtime brand name: \(title)")
            XCTAssertFalse(title.contains("=="), "leaked operator: \(title)")
        }
    }

    // MARK: - Transcription models say what they mean, not their catalogue name

    /// The third case this task's brief cited: the transcription submenu
    /// used to print the model catalogue's own names verbatim - "Parakeet
    /// TDT v3 (Local, Fast)", "Distil Whisper Large v3", "Whisper Large v3
    /// Optimized" among them. This locks in that those exact three strings
    /// do not come back; `TranscriptionModel.label`'s own doc comment
    /// carries the rest of the reasoning.
    @MainActor
    func testTranscriptionLabelsNoLongerLeakTheModelCatalogueVerbatim() {
        let previouslyShipped: Set<String> = [
            "Parakeet TDT v3 (Local, Fast)",
            "Distil Whisper Large v3",
            "Whisper Large v3 Optimized",
            "ElevenLabs Scribe v2 Realtime"
        ]
        let currentLabels = Set(TranscriptionModel.allCases.map(\.label))
        XCTAssertTrue(
            currentLabels.isDisjoint(with: previouslyShipped),
            "a technical catalogue name came back verbatim as a label: \(currentLabels.intersection(previouslyShipped))"
        )
    }

    @MainActor
    func testTranscriptionMenuNamesNoBackendRuntime() {
        let appDelegate = AppDelegate()
        let titles = allMenuItemTitles(in: appDelegate.transcriptionMenuItem())

        XCTAssertFalse(titles.isEmpty)
        for title in titles {
            XCTAssertFalse(title.lowercased().contains("ollama"), title)
        }
        XCTAssertEqual(
            Set(TranscriptionModel.allCases.map(\.label)).count,
            TranscriptionModel.allCases.count,
            "every model's label must stay distinct, or the picker cannot tell two choices apart"
        )
    }
}

/// An `NSMenuItem`'s own title plus every title reachable through its
/// submenu, depth-first - what a person actually sees when they open this
/// item, the same shape `SettingsWindowControllerTests.allTitles(in:)`
/// walks for a whole `NSMenu`.
private func allMenuItemTitles(in item: NSMenuItem) -> [String] {
    var titles = [item.title]
    if let submenu = item.submenu {
        titles.append(contentsOf: submenu.items.flatMap(allMenuItemTitles(in:)))
    }
    return titles
}
