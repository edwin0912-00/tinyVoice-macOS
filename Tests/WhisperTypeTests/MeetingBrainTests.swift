import XCTest
@testable import AEDWhisper

/// The meeting's model is raced, parsed and fallen back on without a
/// process ever being spawned.
final class MeetingBrainTests: XCTestCase {

    private struct Stub: PromptAnswering {
        let brainName: String
        var available = true
        var delayMs: UInt64 = 0
        var answer: String? = "ok"
        func isAvailable() async -> Bool { available }
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            if delayMs > 0 { try await Task.sleep(nanoseconds: delayMs * 1_000_000) }
            guard let answer else { throw MeetingBrainError(message: "\(brainName) failed") }
            return answer
        }
    }

    private func defaults(_ choice: MeetingBrainSettings.Choice) -> UserDefaults {
        let name = "brain-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        MeetingBrainSettings.setChoice(choice, defaults: d)
        return d
    }

    /// Local by default: the cloud backends are a choice, never the fallback.
    func testTheDefaultIsTheLocalModel() {
        let name = "brain-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        XCTAssertEqual(MeetingBrainSettings.choice(defaults: d), .ollama)
    }

    func testTheRaceIsWonByTheFastestAnswer() async throws {
        var seen: [MeetingBrain.Outcome] = []
        let lock = NSLock()
        let brain = MeetingBrain(
            ollama: Stub(brainName: "ollama", delayMs: 300, answer: "slow local"),
            claude: Stub(brainName: "claude", delayMs: 20, answer: "quick cloud"),
            codex: Stub(brainName: "codex", delayMs: 200, answer: "medium"),
            defaults: defaults(.race),
            onOutcome: { o in lock.lock(); seen.append(o); lock.unlock() }
        )
        let answer = try await brain.ask("q", timeout: 5)
        XCTAssertEqual(answer, "quick cloud")
        XCTAssertEqual(seen.first?.winner, "claude")
    }

    func testAFailingContenderDoesNotSpoilTheRace() async throws {
        let brain = MeetingBrain(
            ollama: Stub(brainName: "ollama", delayMs: 100, answer: "local"),
            claude: Stub(brainName: "claude", delayMs: 10, answer: nil),
            codex: Stub(brainName: "codex", available: false),
            defaults: defaults(.race), onOutcome: nil
        )
        let answer = try await brain.ask("q", timeout: 5)
        XCTAssertEqual(answer, "local")
    }

    func testAnUnavailableSingleChoiceFallsBackToLocal() async throws {
        let brain = MeetingBrain(
            ollama: Stub(brainName: "ollama", answer: "local"),
            claude: Stub(brainName: "claude", available: false, answer: "cloud"),
            codex: Stub(brainName: "codex", answer: "codex"),
            defaults: defaults(.claude), onOutcome: nil
        )
        let names = await brain.contenders().map(\.brainName)
        XCTAssertEqual(names, ["ollama"])
        let answer = try await brain.ask("q", timeout: 5)
        XCTAssertEqual(answer, "local")
    }

    func testASingleChoiceAsksOnlyThatBackend() async {
        let brain = MeetingBrain(
            ollama: Stub(brainName: "ollama"), claude: Stub(brainName: "claude"), codex: Stub(brainName: "codex"),
            defaults: defaults(.codex), onOutcome: nil
        )
        let names = await brain.contenders().map(\.brainName)
        XCTAssertEqual(names, ["codex"])
    }

    func testEveryBrainFailingIsOneError() async {
        let brain = MeetingBrain(
            ollama: Stub(brainName: "ollama", answer: nil), claude: Stub(brainName: "claude", answer: nil),
            codex: Stub(brainName: "codex", answer: nil), defaults: defaults(.race), onOutcome: nil
        )
        do { _ = try await brain.ask("q", timeout: 5); XCTFail("should throw") } catch {
            XCTAssertTrue(error.localizedDescription.contains("every brain failed"))
        }
    }

    func testClaudeJSONIsParsedAndErrorsAreErrors() throws {
        XCTAssertEqual(try ClaudeCodeBrain.parse(#"{"type":"result","is_error":false,"result":"Київ"}"#), "Київ")
        XCTAssertThrowsError(try ClaudeCodeBrain.parse(#"{"type":"result","is_error":true,"result":"rate limited"}"#))
        XCTAssertThrowsError(try ClaudeCodeBrain.parse("not json"))
        XCTAssertThrowsError(try ClaudeCodeBrain.parse(#"{"result":""}"#))
    }

    func testCodexOutputIsTrimmedAndEmptyIsAnError() throws {
        XCTAssertEqual(try CodexBrain.parse("\n  Київ \n"), "Київ")
        XCTAssertThrowsError(try CodexBrain.parse("   \n"))
    }

    func testCodexModelListKeepsOnlyVisibleModels() {
        let response = #"{"id":6,"result":{"data":[{"model":"gpt-6-luna","hidden":false,"inputModalities":["text"]},{"model":"internal","hidden":true},{"model":"image-only","hidden":false,"inputModalities":["image"]},{"model":"gpt-6-sol","hidden":false}]}}"#
        XCTAssertEqual(CodexModelCatalog.parse(response), ["gpt-6-luna", "gpt-6-sol"])
    }

    func testLiveCodexModelListWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_MODEL_PROBE"] == "1" else {
            throw XCTSkip("live signed-in Codex CLI probe is opt-in")
        }
        let models = await CodexModelCatalog.fetch()
        XCTAssertFalse(models.isEmpty)
    }

    func testCodexUsesTheSelectedLearningModel() async throws {
        final class Recorder: ProcessRunning, @unchecked Sendable {
            var args: [String] = []
            func run(executable: String, arguments: [String], stdin: String?, timeout: TimeInterval) async throws -> String {
                args = arguments
                let output = arguments[arguments.firstIndex(of: "-o")! + 1]
                try "fine".write(toFile: output, atomically: true, encoding: .utf8)
                return ""
            }
        }
        let recorder = Recorder()
        let codex = CodexBrain(model: "gpt-6-luna", runner: recorder, executable: "/usr/bin/true")
        let answer = try await codex.ask("learning prompt", timeout: 5)
        XCTAssertEqual(answer, "fine")
        let index = try XCTUnwrap(recorder.args.firstIndex(of: "-m"))
        XCTAssertEqual(recorder.args[index + 1], "gpt-6-luna")
    }

    /// The CLI is asked with the prompt on stdin and the JSON flag, never
    /// with the prompt in argv where a long meeting would overflow it.
    func testClaudeIsInvokedWithJSONOutputAndPromptOnStdin() async throws {
        final class Recorder: ProcessRunning, @unchecked Sendable {
            var args: [String] = []; var stdin: String?
            func run(executable: String, arguments: [String], stdin: String?, timeout: TimeInterval) async throws -> String {
                args = arguments; self.stdin = stdin
                return #"{"is_error":false,"result":"fine"}"#
            }
        }
        let recorder = Recorder()
        var claude = ClaudeCodeBrain(runner: recorder, executable: "/usr/bin/true")
        claude.loginPresent = { true }
        let out = try await claude.ask("a long meeting prompt", timeout: 5)
        XCTAssertEqual(out, "fine")
        XCTAssertEqual(recorder.stdin, "a long meeting prompt")
        XCTAssertTrue(recorder.args.contains("--output-format") && recorder.args.contains("json"))
        let modelIndex = try XCTUnwrap(recorder.args.firstIndex(of: "--model"))
        XCTAssertEqual(recorder.args[modelIndex + 1], "haiku")
        XCTAssertFalse(recorder.args.contains("a long meeting prompt"))
        XCTAssertTrue(recorder.args.contains("--strict-mcp-config"), "Text inference must not connect unrelated MCP services")
        let denyIndex = try XCTUnwrap(recorder.args.firstIndex(of: "--disallowedTools"))
        XCTAssertEqual(recorder.args[denyIndex + 1], "mcp__*")
        XCTAssertTrue(recorder.args.contains("--disable-slash-commands"), "Speech data must not invoke coding skills")
        XCTAssertTrue(recorder.args.contains("--no-session-persistence"), "One-shot speech prompts do not need a saved coding session")
        XCTAssertFalse(recorder.args.contains("--bare"), "Keep subscription OAuth and the user's security hooks")
        XCTAssertFalse(recorder.args.contains("--safe-mode"))
        XCTAssertFalse(recorder.args.contains("--setting-sources"))

        let selected = ClaudeCodeBrain(model: "sonnet", runner: recorder, executable: "/usr/bin/true")
        _ = try await selected.ask("learning prompt", timeout: 5)
        let selectedIndex = try XCTUnwrap(recorder.args.firstIndex(of: "--model"))
        XCTAssertEqual(recorder.args[selectedIndex + 1], "sonnet")
    }

    func testClaudeCanUseItsCLIConfiguredModel() async throws {
        final class Recorder: ProcessRunning, @unchecked Sendable {
            var args: [String] = []
            func run(executable: String, arguments: [String], stdin: String?, timeout: TimeInterval) async throws -> String {
                args = arguments
                return #"{"is_error":false,"result":"fine"}"#
            }
        }
        let recorder = Recorder()
        let claude = ClaudeCodeBrain(model: nil, runner: recorder, executable: "/usr/bin/true")

        let answer = try await claude.ask("prompt", timeout: 5)
        XCTAssertEqual(answer, "fine")
        XCTAssertFalse(recorder.args.contains("--model"))
    }
}
