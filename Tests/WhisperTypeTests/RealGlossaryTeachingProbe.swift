import XCTest
@testable import AEDWhisper

/// A probe against the real transcript log and the real Ollama model, not a
/// regression test - same shape as the diarizer's `TINYVOICE_PROBE` probes
/// (see CLAUDE.md's "`say` is not a stand-in..." note): gated behind the env
/// var so it never runs in CI or a normal `swift test`, useful the next time
/// someone wants to see what the teacher actually proposes off real dictation
/// rather than fixtures.
final class RealGlossaryTeachingProbe: XCTestCase {
    func testRunRealPassAndPrintProposals() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1")
        let corrector = TextCorrector()
        // This machine's UserDefaults carries a stale full-tier model
        // ("gemma4:e2b", pre-migration) that Ollama no longer serves - the
        // one-time migration in TextCorrector.migrateLegacyModelDefaults()
        // already ran on an earlier install and will not run again. Point it
        // at CLAUDE.md's documented current default so the probe can run at
        // all; this corrects a stale setting, it does not invent one.
        corrector.setModel("gemma4:12b-it-qat", for: .full)

        let result = await GlossaryTeacher.runPass(
            corrector: corrector,
            since: Date().addingTimeInterval(-14 * 24 * 3600)
        )
        print("PROBE RESULT: \(result)")
        print("PROBE SUMMARY: \(result.summary)")
        for proposal in GlossaryProposals.pending() {
            print("PROBE PROPOSAL: \(proposal)")
        }
    }
}
