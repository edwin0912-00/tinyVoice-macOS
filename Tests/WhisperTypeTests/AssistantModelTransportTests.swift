import XCTest
@testable import AEDWhisper

final class AssistantModelTransportTests: XCTestCase {
    func testShortJSONBudgetIsForTheAnswerNotHiddenReasoning() throws {
        let input = AssistantChatRequest(model: "gemma4:e2b-it-qat", system: "Classify",
                                         user: "When do we ship?", maxTokens: 80, timeout: 2)
        let request = try OllamaChatTransport().makeRequest(input)
        let data = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["think"] as? Bool, false)
        XCTAssertEqual(body["format"] as? String, "json")
        XCTAssertEqual((body["options"] as? [String: Any])?["num_predict"] as? Int, 80)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:11434/api/chat")
    }
}
