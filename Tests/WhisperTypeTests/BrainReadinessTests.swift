import XCTest
@testable import AEDWhisper

final class BrainReadinessTests: XCTestCase {
    @MainActor
    func testMenuConstructionDoesNotStartLiveReadinessProbe() {
        let delegate = AppDelegate()
        delegate.rebuildMenu()
        XCTAssertNil(delegate.brainReadinessProbeTask)
    }

    private struct FakeTransport: BrainProbeTransport {
        var tagsData: Data?
        var psData: Data?
        var shouldThrow: Bool = false
        var versions: [String: String] = [:]

        func get(_ url: URL, timeout: TimeInterval) async throws -> Data {
            if shouldThrow {
                throw URLError(.cannotConnectToHost)
            }
            if url.path.hasSuffix("/api/tags") {
                if let tagsData { return tagsData }
                throw URLError(.fileDoesNotExist)
            }
            if url.path.hasSuffix("/api/ps") {
                if let psData { return psData }
                return Data("{\"models\":[]}".utf8)
            }
            return Data()
        }

        func binaryVersion(_ name: String) async -> String? {
            versions[name]
        }
    }

    func testBothModelsPresentAndE2bWarm() async {
        let tagsJSON = """
        {
          "models": [
            {"name": "gemma4:e2b-it-qat"},
            {"name": "gemma4:12b-it-qat"}
          ]
        }
        """
        let psJSON = """
        {
          "models": [
            {"name": "gemma4:e2b-it-qat"}
          ]
        }
        """
        let transport = FakeTransport(
            tagsData: Data(tagsJSON.utf8),
            psData: Data(psJSON.utf8)
        )
        let probe = BrainReadinessProbe(transport: transport)
        let readiness = await probe.probe(.ollama)

        XCTAssertEqual(readiness.state, .ready)
        XCTAssertEqual(readiness.warmModels, ["gemma4:e2b-it-qat"])
        XCTAssertTrue(readiness.summary.contains("ready"), "Summary must mention ready: \(readiness.summary)")
    }

    func testTwelveBMissing() async {
        let tagsJSON = """
        {
          "models": [
            {"name": "gemma4:e2b-it-qat"}
          ]
        }
        """
        let transport = FakeTransport(
            tagsData: Data(tagsJSON.utf8),
            psData: Data("{\"models\":[]}".utf8)
        )
        let probe = BrainReadinessProbe(transport: transport)
        let readiness = await probe.probe(.ollama)

        XCTAssertEqual(readiness.state, .modelsMissing(["gemma4:12b-it-qat"]))
    }

    func testGetThrowsReportsServerDown() async {
        let transport = FakeTransport(shouldThrow: true)
        let probe = BrainReadinessProbe(transport: transport)
        let readiness = await probe.probe(.ollama)

        XCTAssertEqual(readiness.state, .serverDown)
        XCTAssertTrue(readiness.summary.contains("Ollama is not running"), "Summary must report Ollama is not running: \(readiness.summary)")
    }

    func testClaudeProbeReportsBinaryStatus() async {
        let missingTransport = FakeTransport(versions: [:])
        let missingProbe = BrainReadinessProbe(transport: missingTransport)
        let missing = await missingProbe.probe(.claude)
        XCTAssertEqual(missing.state, .binaryMissing("claude"))

        let readyTransport = FakeTransport(versions: ["claude": "1.2.3"])
        let readyProbe = BrainReadinessProbe(transport: readyTransport)
        let ready = await readyProbe.probe(.claude)
        XCTAssertEqual(ready.state, .ready)
    }

    func testRaceWithOllamaDownAndCodexPresent() async {
        let transport = FakeTransport(
            shouldThrow: true,
            versions: ["codex": "0.1.0"]
        )
        let probe = BrainReadinessProbe(transport: transport)
        let readiness = await probe.probe(.race)

        XCTAssertEqual(readiness.state, .ready)
        XCTAssertTrue(readiness.summary.contains("Codex"), "Summary must name Codex: \(readiness.summary)")
    }

    func testSummaryIsNeverLongerThanSixtyCharacters() async {
        let states: [BrainReadiness.State] = [
            .ready,
            .modelsMissing(["gemma4:e2b-it-qat", "gemma4:12b-it-qat", "extra-model:latest"]),
            .serverDown,
            .binaryMissing("some-very-long-binary-name-that-could-exceed-bounds"),
            .unknown
        ]
        let choices: [MeetingBrain.Choice] = [.ollama, .claude, .codex, .race]
        let warmModelOptions: [[String]] = [
            [],
            ["gemma4:e2b-it-qat"],
            ["gemma4:e2b-it-qat", "gemma4:12b-it-qat"],
            ["Local 12B", "Claude Code", "Codex"]
        ]

        for choice in choices {
            for state in states {
                for warm in warmModelOptions {
                    let readiness = BrainReadiness(choice: choice, state: state, warmModels: warm)
                    XCTAssertLessThanOrEqual(
                        readiness.summary.count,
                        60,
                        "Summary exceeds 60 characters for choice \(choice), state \(state), warm \(warm): \(readiness.summary) (len: \(readiness.summary.count))"
                    )
                }
            }
        }
    }
}
