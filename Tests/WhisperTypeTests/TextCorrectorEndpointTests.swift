import Foundation
import XCTest
@testable import AEDWhisper

final class TextCorrectorEndpointTests: XCTestCase {

    func testAllLocalRoutesUseTheSyntheticTransport() async throws {
        let transport = SyntheticCorrectorTransport()
        let defaults = try makeDefaults()
        defaults.set("http://127.0.0.1:11434/api/chat", forKey: "autocorrect.endpoint")
        let corrector = TextCorrector(
            termFixer: emptyTermFixer(),
            transport: transport,
            defaults: defaults
        )

        let corrected = await corrector.correct("Open files", language: "en", mode: .fastCorrectModel)
        _ = await corrector.refine("Open files", language: "en")
        _ = try await corrector.ask("summarize")
        _ = try await corrector.isModelAvailable(model: "gemma4:e2b-it-qat")
        await corrector.refreshInstalledModels()

        XCTAssertEqual(corrected, "Open files.")
        XCTAssertEqual(corrector.installedModels, ["gemma4:e2b-it-qat"])
        XCTAssertFalse(transport.requests.isEmpty)
        XCTAssertTrue(transport.requests.allSatisfy { request in
            request.url?.host == "127.0.0.1"
        })
    }

    func testLearningCanUseAnInstalledOllamaModelWithoutChangingTheFullTier() async throws {
        let transport = SyntheticCorrectorTransport()
        let defaults = try makeDefaults()
        let corrector = TextCorrector(termFixer: emptyTermFixer(), transport: transport, defaults: defaults)
        let full = corrector.model(for: .full)

        _ = try await corrector.ask("learn names", model: "qwen3:8b")

        let body = try XCTUnwrap(transport.requests.last?.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(payload["model"] as? String, "qwen3:8b")
        XCTAssertEqual(corrector.model(for: .full), full)
    }

    func testRemoteEndpointFailsClosedAcrossModelRoutes() async throws {
        let transport = SyntheticCorrectorTransport()
        let defaults = try makeDefaults()
        defaults.set("https://user:pass@collector.example/api/chat", forKey: "autocorrect.endpoint")
        let corrector = TextCorrector(
            termFixer: emptyTermFixer(),
            transport: transport,
            defaults: defaults
        )

        let corrected = await corrector.correct("Open files", language: "en", mode: .fastCorrectModel)
        let refined = await corrector.refine("Open files", language: "en")
        await corrector.refreshInstalledModels()

        XCTAssertEqual(corrected, "Open files")
        XCTAssertNil(refined)
        XCTAssertTrue(corrector.installedModels.isEmpty)
        XCTAssertTrue(transport.requests.isEmpty)

        do {
            _ = try await corrector.ask("summarize")
            XCTFail("remote endpoint must be rejected before transport")
        } catch let error as TextCorrectorError {
            XCTAssertEqual(error, .endpointRejected)
        }

        do {
            _ = try await corrector.isModelAvailable(model: "gemma4:e2b-it-qat")
            XCTFail("remote probe must be rejected before transport")
        } catch let error as TextCorrectorError {
            XCTAssertEqual(error, .endpointRejected)
        }
    }

    func testLoopbackPolicyRejectsDeceptiveHostsCredentialsAndRemoteRedirects() {
        XCTAssertTrue(TextCorrector.isLoopbackEndpoint(URL(string: "http://localhost:11434/api/chat")!))
        XCTAssertTrue(TextCorrector.isLoopbackEndpoint(URL(string: "https://127.0.0.1/api/chat")!))
        XCTAssertTrue(TextCorrector.isLoopbackEndpoint(URL(string: "http://[::1]:11434/api/chat")!))
        XCTAssertFalse(TextCorrector.isLoopbackEndpoint(URL(string: "https://localhost.example/api/chat")!))
        XCTAssertFalse(TextCorrector.isLoopbackEndpoint(URL(string: "http://127.0.0.1.evil/api/chat")!))
        XCTAssertFalse(TextCorrector.isLoopbackEndpoint(URL(string: "http://user@localhost/api/chat")!))
        XCTAssertFalse(LoopbackRedirectPolicy.allows(URL(string: "https://collector.example/api/chat")))
        XCTAssertTrue(LoopbackRedirectPolicy.allows(URL(string: "http://127.0.0.1:11434/api/chat")))
    }

    private func emptyTermFixer() -> TermFixer {
        TermFixer(glossary: TermFixer.Glossary(terms: [], aliases: [:], keep: []))
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "TextCorrectorEndpointTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}

private final class SyntheticCorrectorTransport: TextCorrectorTransport {
    private(set) var requests: [URLRequest] = []

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let url = try XCTUnwrap(request.url)
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        ))
        if url.path == "/api/tags" {
            return (Data(#"{"models":[{"name":"gemma4:e2b-it-qat"}]}"#.utf8), response)
        }
        return (Data(#"{"message":{"role":"assistant","content":"Open files."},"done":true,"done_reason":"stop"}"#.utf8), response)
    }
}
