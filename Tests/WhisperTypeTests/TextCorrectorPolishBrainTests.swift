import XCTest
@testable import AEDWhisper

/// 20 October, the owner: "треба через cli codex + claude". A CLI brain
/// cannot hold the paste, so the paste is glossary-only and the CLI's answer
/// comes back through `polishLate`, under the same guards as the Ollama
/// stage. Local Ollama stays the default.
final class TextCorrectorPolishBrainTests: XCTestCase {
    private struct StandIn: PromptAnswering {
        let brainName = "stand-in"
        let answer: String
        let available: Bool
        func isAvailable() async -> Bool { available }
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String { answer }
    }

    /// Ollama is not reachable in these tests; the CLI stand-in is the brain.
    private struct OfflineTransport: TextCorrectorTransport {
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            throw URLError(.cannotConnectToHost)
        }
    }

    private func makeCorrector(brain: TextCorrector.PolishBrain) -> TextCorrector {
        let defaults = UserDefaults(suiteName: "PolishBrainTests-\(UUID().uuidString)")!
        defaults.set(brain.rawValue, forKey: TextCorrector.PolishBrain.key)
        defaults.set(true, forKey: "autocorrect.enabled")
        return TextCorrector(defaults: defaults, transport: OfflineTransport())
    }

    func testLocalOllamaIsTheDefaultBrain() {
        let defaults = UserDefaults(suiteName: "PolishBrainTests-default-\(UUID().uuidString)")!
        let corrector = TextCorrector(defaults: defaults, transport: OfflineTransport())
        XCTAssertEqual(corrector.polishBrain, .ollama)
        XCTAssertFalse(TextCorrector.PolishBrain.ollama.isLate)
        XCTAssertTrue(TextCorrector.PolishBrain.race.isLate)
    }

    func testACLIBrainPastesGlossaryOnlyAtOnce() async {
        let corrector = makeCorrector(brain: .claude)
        let text = "привіт це тест"
        let pasted = await corrector.correct(text, language: nil)
        XCTAssertEqual(pasted, text)
        guard case .glossaryOnly(let reason) = corrector.status else {
            return XCTFail("expected glossary-only status, got \(corrector.status)")
        }
        XCTAssertTrue(reason.contains("after the paste"), reason)
        XCTAssertFalse(reason.contains("not installed"), "a chosen CLI is not a missing model")
    }

    func testLatePolishReturnsAVettedAnswerFromTheCLI() async {
        let corrector = makeCorrector(brain: .race)
        corrector.lateAnswererStandIn = StandIn(answer: "Привіт, це тест.", available: true)
        let answer = await corrector.polishLate("привіт це тест", language: nil)
        XCTAssertEqual(answer?.text, "Привіт, це тест.")
        XCTAssertEqual(answer?.brain, "stand-in")
    }

    func testLatePolishRefusesATranslationAndAnUnchangedAnswer() async {
        let corrector = makeCorrector(brain: .codex)
        corrector.lateAnswererStandIn = StandIn(answer: "Hello, this is a test.", available: true)
        let translated = await corrector.polishLate("привіт це тест", language: nil)
        XCTAssertNil(translated, "a translation fails the script guard")
        corrector.lateAnswererStandIn = StandIn(answer: "привіт це тест", available: true)
        let unchanged = await corrector.polishLate("привіт це тест", language: nil)
        XCTAssertNil(unchanged, "nothing to replace when the answer equals the paste")
        corrector.lateAnswererStandIn = StandIn(answer: "Привіт, це тест.", available: false)
        let offline = await corrector.polishLate("привіт це тест", language: nil)
        XCTAssertNil(offline, "no CLI, no polish")
    }

    func testTheLocalBrainNeverPolishesLate() async {
        let corrector = makeCorrector(brain: .ollama)
        corrector.lateAnswererStandIn = StandIn(answer: "Привіт, це тест.", available: true)
        let answer = await corrector.polishLate("привіт це тест", language: nil)
        XCTAssertNil(answer)
    }
}
