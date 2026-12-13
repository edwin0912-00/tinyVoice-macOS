import CoreML
import CryptoKit
import FluidAudio
import Foundation
import XCTest

final class PublicSpeechVADExperimentTests: XCTestCase {
    func testIsolatedExistingSDKSeparatesSpeechFromRoomHiss() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let modelPath = env["PUBLIC_VAD_MODEL_PATH"],
              let manifestPath = env["PUBLIC_VAD_MANIFEST"],
              let outputPath = env["PUBLIC_VAD_OUTPUT"] else {
            throw XCTSkip("Opt-in isolated VAD experiment uses public speech only")
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let model = try MLModel(contentsOf: URL(fileURLWithPath: modelPath), configuration: configuration)
        let manager = VadManager(config: VadConfig(computeUnits: .cpuOnly), vadModel: model)
        let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: manifestPath))) as! [[String: Any]]
        var randomState: UInt64 = 0x7661647075626c69
        func hiss(_ count: Int) -> [Float] {
            (0..<count).map { _ in
                randomState = randomState &* 6364136223846793005 &+ 1442695040888963407
                let uniform = Double(randomState >> 11) / 9007199254740992
                return Float((uniform * 2 - 1) * 0.006 * sqrt(3))
            }
        }
        let noiseOnly = try await manager.process(hiss(16_000 * 6))
        var report: [[String: Any]] = [["case": "hiss-only", "probabilities": noiseOnly.map(\.probability)]]
        for row in rows {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: row["path"] as! String))
            XCTAssertEqual(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), row["sha256"] as? String)
            let speech = bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            for noisy in [false, true] {
                var samples = [Float](repeating: 0, count: 16_000) + speech + [Float](repeating: 0, count: 16_000 * 6)
                if noisy {
                    let noise = hiss(samples.count)
                    for index in samples.indices { samples[index] = max(-1, min(1, samples[index] + noise[index])) }
                }
                let started = Date()
                let results = try await manager.process(samples)
                report.append(["index": row["index"]!, "noisy": noisy,
                               "speechStartSeconds": 1.0, "speechEndSeconds": 1.0 + Double(speech.count) / 16_000,
                               "probabilities": results.map(\.probability),
                               "elapsedSeconds": Date().timeIntervalSince(started)])
            }
        }
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: outputPath))
        XCTAssertLessThan(noiseOnly.map(\.probability).max() ?? 1, 0.5,
                          "Stationary hiss must not be identified as speech")
    }
}
