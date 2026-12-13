import Foundation
import Darwin
import XCTest
@testable import AEDWhisper

final class ClaudePhraseSessionTests: XCTestCase {
    private func fixture() throws -> (URL, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-phrase-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("claude")
        let script = #"""
        #!/usr/bin/python3
        import sys,json,time,os,signal
        from pathlib import Path
        root=Path(__file__).parent
        with (root/'launches').open('a') as f: f.write(str(os.getpid())+chr(10))
        (root/'arguments').write_text(json.dumps(sys.argv[1:]))
        for line in sys.stdin:
            text=json.loads(line)['message']['content']
            if 'stubborn' in text:
                signal.signal(signal.SIGTERM,signal.SIG_IGN)
                (root/'waiting').write_text('yes')
                time.sleep(15)
            if 'wait' in text:
                (root/'waiting').write_text('yes')
                time.sleep(2)
            value='incomplete' if 'unfinished' in text else 'complete'
            result='not json' if 'malformed' in text else json.dumps({'verdict':value})
            print(json.dumps({'type':'result','is_error':'error' in text,'result':result}),flush=True)
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return (root, executable.path)
    }

    func testReusesProcessAndStopStartsFreshContext() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let verifier = ClaudePhraseSession(executable: executable)
        let first = await verifier.verify(text: "a finished thought")
        let second = await verifier.verify(text: "an unfinished thought")
        XCTAssertEqual(first, .complete)
        XCTAssertEqual(second, .incomplete)
        let launches = try String(contentsOf: root.appendingPathComponent("launches"), encoding: .utf8)
        XCTAssertEqual(launches.split(whereSeparator: \.isNewline).count, 1)
        let arguments = try String(contentsOf: root.appendingPathComponent("arguments"), encoding: .utf8)
        XCTAssertTrue(arguments.contains("--strict-mcp-config"))
        XCTAssertTrue(arguments.contains("--no-session-persistence"))
        XCTAssertFalse(arguments.contains("--bare"))
        await verifier.stop()
        let fresh = await verifier.verify(text: "a new meeting")
        XCTAssertEqual(fresh, .complete)
        let nextLaunches = try String(contentsOf: root.appendingPathComponent("launches"), encoding: .utf8)
        XCTAssertEqual(nextLaunches.split(whereSeparator: \.isNewline).count, 2)
        await verifier.stop()
    }

    func testExplicitProbeModelDoesNotOverrideTheDefaultRoute() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let explicit = ClaudePhraseSession(executable: executable, model: "haiku")
        _ = await explicit.verify(text: "finished thought")
        let first = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("arguments"))) as! [String]
        let modelIndex = try XCTUnwrap(first.firstIndex(of: "--model"))
        XCTAssertEqual(first[modelIndex + 1], "haiku")
        await explicit.stop()
        let normal = ClaudePhraseSession(executable: executable)
        _ = await normal.verify(text: "another thought")
        let second = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("arguments"))) as! [String]
        XCTAssertFalse(second.contains("--model"), "The app keeps the CLI-configured model unless explicitly overridden")
        await normal.stop()
    }

    func testMalformedAndFailedVerdictsFailClosed() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let verifier = ClaudePhraseSession(executable: executable)
        for text in ["malformed", "error"] {
            let verdict = await verifier.verify(text: text)
            XCTAssertEqual(verdict, .uncertain)
        }
        await verifier.stop()
    }

    func testTimeoutTerminatesRequestAndNextCallCanRecover() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let verifier = ClaudePhraseSession(executable: executable, timeout: 0.7)
        let timedOut = await verifier.verify(text: "wait")
        XCTAssertEqual(timedOut, .uncertain)
        let recovered = await verifier.verify(text: "next thought")
        XCTAssertEqual(recovered, .complete)
        await verifier.stop()
    }

    func testCancellationCannotDeliverALateCompleteVerdict() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let verifier = ClaudePhraseSession(executable: executable)
        let request = Task { await verifier.verify(text: "wait") }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("waiting").path) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("waiting").path))
        request.cancel()
        let result = await request.value
        XCTAssertEqual(result, .uncertain)
        let next = await verifier.verify(text: "new current thought")
        XCTAssertEqual(next, .complete)
        await verifier.stop()
    }
    func testProtocolStopResolvesPendingAndRejectsConcurrentRequest() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let verifier = ClaudePhraseSession(executable: executable)
        let request = Task { await verifier.verify(text: "wait") }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("waiting").path) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let concurrent = await verifier.verify(text: "another thought")
        XCTAssertEqual(concurrent, .uncertain)
        let contract: any LivePhraseSemanticVerifying = verifier
        await contract.stop()
        let stopped = await request.value
        XCTAssertEqual(stopped, .uncertain)
        let next = await verifier.verify(text: "a fresh meeting")
        XCTAssertEqual(next, .complete)
        await contract.stop()
    }

    func testPreparationAndVerificationShareTheProcess() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let verifier = ClaudePhraseSession(executable: executable)
        await verifier.prepare()
        let answer = await verifier.verify(text: "finished thought")
        XCTAssertEqual(answer, .complete)
        let launches = try String(contentsOf: root.appendingPathComponent("launches"), encoding: .utf8)
        XCTAssertEqual(launches.split(whereSeparator: \.isNewline).count, 1)
        await verifier.stop()
    }

    func testStopBoundsAProcessThatIgnoresTermination() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let verifier = ClaudePhraseSession(executable: executable)
        let request = Task { await verifier.verify(text: "stubborn") }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("waiting").path) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let launches = try String(contentsOf: root.appendingPathComponent("launches"), encoding: .utf8)
        let pid = try XCTUnwrap(Int32(launches.trimmingCharacters(in: .whitespacesAndNewlines)))
        await verifier.stop()
        let result = await request.value
        XCTAssertEqual(result, .uncertain)
        for _ in 0..<70 {
            if Darwin.kill(pid, 0) != 0 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertNotEqual(Darwin.kill(pid, 0), 0, "A stopped verifier must not leave its own stuck CLI alive")
    }

    func testEarlyCLIExitCannotCrashTheHostWhileWriting() async throws {
        let (root, executable) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try "#!/bin/sh\nexit 1\n".write(toFile: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable)
        let verifier = ClaudePhraseSession(executable: executable, timeout: 1)
        let verdict = await verifier.verify(text: String(repeating: "speech ", count: 20_000))
        XCTAssertEqual(verdict, .uncertain)
        await verifier.stop()
    }

    func testOptInActualClaudeSemanticCorpus() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PHRASE_CLAUDE_CORPUS"] == "1", let manifest = env["PHRASE_SEMANTIC_MANIFEST"],
              let output = env["PHRASE_SEMANTIC_REPORT"] else { throw XCTSkip("Explicit Claude corpus opt-in required") }
        let cases = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: manifest))) as! [[String: Any]]
        let traceURL = URL(fileURLWithPath: output + ".cli.jsonl")
        FileManager.default.createFile(atPath: traceURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let trace = try FileHandle(forWritingTo: traceURL)
        defer { try? trace.close() }
        let verifier = ClaudePhraseSession(observer: { line in
            try? trace.write(contentsOf: Data((line + "\n").utf8))
        }, model: env["PHRASE_CLAUDE_MODEL"])
        await verifier.prepare()
        var results: [[String: Any]] = []
        for item in cases {
            let started = Date()
            let verdict = await verifier.verify(text: item["text"] as! String,
                previousCompletedThought: item["previousCompletedThought"] as? String)
            let expected = item["complete"] as! Bool
            results.append(["index": item["index"]!, "expectedComplete": expected,
                            "verdict": verdict.rawValue, "seconds": Date().timeIntervalSince(started)])
            XCTAssertEqual(verdict == .complete, expected, "Wrong boundary for corpus item \(item["index"]!)")
        }
        await verifier.stop()
        try trace.synchronize()
        let replies = try String(contentsOf: traceURL, encoding: .utf8).split(whereSeparator: \.isNewline)
        XCTAssertEqual(replies.count, cases.count + 1, "Every case and the static warmup need a real reply")
        for (index, reply) in replies.enumerated() {
            let message = try JSONSerialization.jsonObject(with: Data(reply.utf8)) as! [String: Any]
            XCTAssertEqual(message["is_error"] as? Bool, false)
            // Warm-up output is deliberately ignored; real speech replies must obey the schema.
            if index > 0 { XCTAssertNotNil(OllamaLivePhraseSemanticVerifier.parseVerdict(message["result"] as? String ?? "")) }
            XCTAssertFalse((message["modelUsage"] as? [String: Any] ?? [:]).isEmpty)
        }
        try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: output))
    }

}
