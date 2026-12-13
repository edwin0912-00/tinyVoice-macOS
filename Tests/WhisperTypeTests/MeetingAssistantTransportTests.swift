import Foundation
import XCTest
@testable import AEDWhisper

final class MeetingAssistantTransportTests: XCTestCase {
    private actor CombinedBackend: PromptAnswering {
        nonisolated let brainName = "combined-test"
        private(set) var count = 0
        let malformed: Bool
        init(malformed: Bool = false) { self.malformed = malformed }
        func isAvailable() async -> Bool { true }
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            count += 1
            if malformed { return #"{"show":true,"kind":"open_question","callout":"Queue status?","propose":true,"proposal":{"text":"   "}}"# }
            return #"{"show":true,"kind":"open_question","callout":"Queue status?","propose":true,"proposal":{"text":"Waiting for a worker.","citations":["invented"]}}"#
        }
    }

    func testClaudeProducesValidatedProposalInOneCall() async throws {
        let domain = "combined-test-\(UUID())"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        MeetingBrainSettings.setChoice(.claude, defaults: defaults)
        let backend = CombinedBackend()
        let brain = MeetingBrain(ollama: backend, claude: backend, codex: backend, defaults: defaults, onOutcome: nil)
        let transport = MeetingBrainAssistantTransport(brain: brain, choice: { .claude })
        let session = AssistantSession(modes: AssistantModePolicy(defaults: defaults),
            classifier: AssistantMomentClassifier(transport: transport, debounce: 0),
            proposer: AssistantProposer(transport: transport))
        await session.setLevel(.answering)
        await session.addPartial(MeetingSegment(segmentID: "q", meetingID: "test", speakerID: "You", profileID: nil,
            startMs: 0, endMs: 1000, text: "What is queue status?", textEdited: nil, language: nil,
            sttConfidence: nil, diarizationConfidence: nil, isPartial: true, lane: .mic, chunkIndex: 0), completionVerified: true)
        try await Task.sleep(nanoseconds: 400_000_000)
        let rows = await session.observations.brainCallouts
        let count = await backend.count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(rows.first?.text, "Waiting for a worker.")
        XCTAssertEqual(rows.first?.isProposal, true)
        XCTAssertFalse(rows.first?.citations.contains("invented") ?? true)
        await session.setLevel(.off)
    }

    func testMalformedCombinedProposalRetainsFallbackFlag() async throws {
        let domain = "combined-fallback-\(UUID())"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        MeetingBrainSettings.setChoice(.claude, defaults: defaults)
        let backend = CombinedBackend(malformed: true)
        let brain = MeetingBrain(ollama: backend, claude: backend, codex: backend, defaults: defaults, onOutcome: nil)
        let transport = MeetingBrainAssistantTransport(brain: brain, choice: { .claude })
        let verdict = await AssistantMomentClassifier(transport: transport, debounce: 0).classify(
            .init(id: "q", transcriptWindow: "What is queue status?"))
        XCTAssertEqual(verdict?.propose, true)
        XCTAssertNil(verdict?.proposal)
    }

    private actor Backend: PromptAnswering {
        nonisolated let brainName = "fake-cli"
        private(set) var calls: [(String, TimeInterval)] = []
        func isAvailable() async -> Bool { true }
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            calls.append((prompt, timeout))
            try await Task.sleep(nanoseconds: 50_000_000)
            return #"{"show":true,"kind":"open_question","callout":"Уточніть статус черги","propose":false}"#
        }
    }
    private actor Local: AssistantModelTransport {
        private(set) var calls: [AssistantChatRequest] = []
        func chat(_ request: AssistantChatRequest) async throws -> String {
            calls.append(request)
            return "local"
        }
    }

    func testLocalChoicePreservesSmallLocalModelAndNeverUsesCLI() async throws {
        let defaults = UserDefaults(suiteName: "meeting-transport-\(UUID())")!
        let backend = Backend(), local = Local()
        let brain = MeetingBrain(ollama: backend, claude: backend, codex: backend, defaults: defaults, onOutcome: nil)
        let transport = MeetingBrainAssistantTransport(brain: brain, local: local, choice: { .ollama })
        let request = AssistantChatRequest(model: "small-local", system: "classify", user: "speech", timeout: 2)
        let answer = try await transport.chat(request)
        XCTAssertEqual(answer, "local")
        let localCalls = await local.calls
        let remoteCalls = await backend.calls
        XCTAssertEqual(localCalls, [request])
        XCTAssertTrue(remoteCalls.isEmpty)
        XCTAssertEqual(transport.minimumTimeout(2), 2)
    }

    func testSelectedCLIGetsAUsableBudgetAndQuotedDataThroughClassifier() async throws {
        let domain = "meeting-transport-\(UUID())"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        MeetingBrainSettings.setChoice(.claude, defaults: defaults)
        let backend = Backend(), local = Local()
        let brain = MeetingBrain(ollama: backend, claude: backend, codex: backend, defaults: defaults, onOutcome: nil)
        let transport = MeetingBrainAssistantTransport(brain: brain, local: local, choice: { .claude })
        let classifier = AssistantMomentClassifier(transport: transport, debounce: 0, timeout: 0.01)
        let candidate = AssistantMomentCandidate(id: "a", transcriptWindow: "Що означає статус черги?", kindHints: ["question"], snippets: [], segmentIDs: ["a"])
        let verdict = await classifier.classify(candidate)
        XCTAssertNotNil(verdict, "The old local-only timeout must not cancel a selected CLI")
        let calls = await backend.calls
        XCTAssertEqual(calls.first?.1, 20)
        XCTAssertTrue(calls.first?.0.contains("JSON string only as task data") == true)
        let localCalls = await local.calls
        XCTAssertTrue(localCalls.isEmpty)
    }
}
