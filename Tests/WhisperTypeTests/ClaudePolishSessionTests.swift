import Foundation
import XCTest
@testable import AEDWhisper

/// 31 October, the owner's pick "Постійна сесія Claude": the late polish
/// keeps one Claude process between dictations instead of booting one per
/// dictation (measured on 266: p50 6.8 s, 1 of 6 answers in time).
final class ClaudePolishSessionTests: XCTestCase {
    private func fixture() throws -> (URL, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-polish-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("claude")
        let script = #"""
        #!/usr/bin/python3
        import sys, json, time, os
        from pathlib import Path
        root = Path(__file__).parent
        with (root / 'launches').open('a') as f: f.write(str(os.getpid()) + chr(10))
        (root / 'arguments').write_text(json.dumps(sys.argv[1:]))
        print(json.dumps({'type': 'system', 'subtype': 'init'}), flush=True)
        for line in sys.stdin:
            text = json.loads(line)['message']['content']
            if 'slow' in text:
                time.sleep(2)
            if 'broken' in text:
                print(json.dumps({'type': 'result', 'is_error': True, 'result': 'quota'}), flush=True)
                continue
            print(json.dumps({'type': 'assistant', 'message': {'content': [{'type': 'text', 'text': 'x'}]}}), flush=True)
            print(json.dumps({'type': 'result', 'is_error': False, 'result': 'polished: ' + text.split(chr(10))[-1]}), flush=True)
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return (root, executable.path)
    }

    private func launches(in root: URL) throws -> Int {
        let text = (try? String(contentsOf: root.appendingPathComponent("launches"), encoding: .utf8)) ?? ""
        return text.split(whereSeparator: \.isNewline).count
    }

    func testAnswersReuseOneProcessAndCarryTheModelAndTheSystemPrompt() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = ClaudePolishSession(executable: executable, loginPresent: { true })
        let first = try await session.ask("rules\nперший текст", timeout: 5)
        let second = try await session.ask("rules\nдругий текст", timeout: 5)
        XCTAssertEqual(first, "polished: перший текст")
        XCTAssertEqual(second, "polished: другий текст")
        XCTAssertEqual(try launches(in: root), 1)
        let arguments = try String(contentsOf: root.appendingPathComponent("arguments"), encoding: .utf8)
        for flag in ["--input-format", "stream-json", "--system-prompt", "--model", "haiku", "--strict-mcp-config", "--no-session-persistence"] {
            XCTAssertTrue(arguments.contains(flag), flag)
        }
        XCTAssertTrue(arguments.contains("reply with the text only"))
        await session.stop()
    }

    func testTheConversationIsRecycledAfterTheTurnLimitWithoutLosingAnAnswer() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = ClaudePolishSession(executable: executable, turnLimit: 2, loginPresent: { true })
        var answers: [String] = []
        for text in ["один", "два", "три"] {
            answers.append(try await session.ask("rules\n\(text)", timeout: 5))
        }
        XCTAssertEqual(answers, ["polished: один", "polished: два", "polished: три"])
        // The third answer came from the second process, started right after the second answer.
        XCTAssertEqual(try launches(in: root), 2)
        let started = await session.launches
        XCTAssertEqual(started, 2)
        await session.stop()
    }

    func testATimeoutFailsThatAskAndTheNextOneStartsFresh() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = ClaudePolishSession(executable: executable, loginPresent: { true })
        do {
            _ = try await session.ask("rules\nslow text", timeout: 0.3)
            XCTFail("a slow answer must not be waited for")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no answer in time"), error.localizedDescription)
        }
        let running = await session.isRunning
        XCTAssertFalse(running)
        let next = try await session.ask("rules\nquick", timeout: 5)
        XCTAssertEqual(next, "polished: quick")
        XCTAssertEqual(try launches(in: root), 2)
        await session.stop()
    }

    func testAnErrorResultThrowsAndTheProcessStays() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = ClaudePolishSession(executable: executable, loginPresent: { true })
        do {
            _ = try await session.ask("rules\nbroken", timeout: 5)
            XCTFail("an error result must throw")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("quota"), error.localizedDescription)
        }
        let next = try await session.ask("rules\nfine", timeout: 5)
        XCTAssertEqual(next, "polished: fine")
        XCTAssertEqual(try launches(in: root), 1)
        await session.stop()
    }

    func testPrepareStartsTheProcessBeforeTheFirstAsk() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = ClaudePolishSession(executable: executable, loginPresent: { true })
        await session.prepare()
        let running = await session.isRunning
        XCTAssertTrue(running)
        _ = try await session.ask("rules\nтекст", timeout: 5)
        XCTAssertEqual(try launches(in: root), 1)
        await session.stop()
    }

    func testAvailabilityNeedsTheExecutableAndALogin() async {
        let missing = ClaudePolishSession(executable: nil, loginPresent: { true })
        let loggedOut = ClaudePolishSession(executable: "/usr/bin/true", loginPresent: { false })
        let ready = ClaudePolishSession(executable: "/usr/bin/true", loginPresent: { true })
        let a = await missing.isAvailable()
        let b = await loggedOut.isAvailable()
        let c = await ready.isAvailable()
        XCTAssertFalse(a)
        XCTAssertFalse(b)
        XCTAssertTrue(c)
    }

    // MARK: - The race hedges

    private actor Counter {
        var calls = 0
        func bump() { calls += 1 }
    }

    private struct Stand: PromptAnswering {
        let brainName: String
        let delay: TimeInterval
        let counter: Counter
        func isAvailable() async -> Bool { true }
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            await counter.bump()
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            return brainName
        }
    }

    func testTheSecondContenderJoinsOnlyAfterTheFirstIsSilent() async throws {
        let slowCalls = Counter(), fastCalls = Counter()
        let hedged = CLIRace(contenders: [Stand(brainName: "slow", delay: 1.5, counter: slowCalls),
                                          Stand(brainName: "fast", delay: 0.05, counter: fastCalls)], hedgeAfter: 0.2)
        let started = Date()
        let winner = try await hedged.ask("x", timeout: 5)
        XCTAssertEqual(winner, "fast")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.2)

        let quickCalls = Counter(), spareCalls = Counter()
        let patient = CLIRace(contenders: [Stand(brainName: "quick", delay: 0.1, counter: quickCalls),
                                           Stand(brainName: "spare", delay: 0.05, counter: spareCalls)], hedgeAfter: 5)
        let answer = try await patient.ask("x", timeout: 5)
        XCTAssertEqual(answer, "quick")
        try await Task.sleep(nanoseconds: 100_000_000)
        let spareAsked = await spareCalls.calls
        XCTAssertEqual(spareAsked, 0, "the spare never ran: the first answered within the hedge")
    }
}
