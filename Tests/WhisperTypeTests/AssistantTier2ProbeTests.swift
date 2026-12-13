import XCTest
@testable import AEDWhisper

final class AssistantTier2ProbeTests: XCTestCase {
    func testMeasureRealUnifiedSearch() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1" else {
            throw XCTSkip("set TINYVOICE_PROBE=1; optional TINYVOICE_QUERY=<text>")
        }

        let query = ProcessInfo.processInfo.environment["TINYVOICE_QUERY"] ?? "бюджет"
        let search = UnifiedSearch()
        var milliseconds: [Double] = []
        var hitCount = 0

        for _ in 0..<21 {
            let started = Date()
            hitCount = search.search(query, limit: 5).count
            milliseconds.append(Date().timeIntervalSince(started) * 1_000)
        }

        let cold = milliseconds.removeFirst()
        let ordered = milliseconds.sorted()
        let median = ordered[ordered.count / 2]
        let p95 = ordered[Int(Double(ordered.count - 1) * 0.95)]
        print(String(
            format: "TIER2 query=%@ hits=%d cold=%.2fms median=%.2fms p95=%.2fms runs=%d",
            query, hitCount, cold, median, p95, ordered.count
        ))
    }
}
