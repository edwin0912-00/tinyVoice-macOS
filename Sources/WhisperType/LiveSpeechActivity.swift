import CoreML
import FluidAudio
import Foundation

protocol LiveSpeechActivityDetecting: Sendable {
    func append(_ samples: [Int16], lane: Lane) async throws -> LiveSpeechActivitySnapshot
}

struct LiveSpeechActivitySnapshot: Sendable, Equatable {
    let sampleCount: Int
    let lastEnergySpeechSample: Int?
    let lastVADSpeechSample: Int?
    let noisePower: Float?
    let analyzedSampleCount: Int
}

/// Experimental noise-aware activity evidence. It never confirms a phrase.
actor LiveSpeechActivityDetector: LiveSpeechActivityDetecting {
    typealias Probability = @Sendable ([Float], Lane) async throws -> Float

    private struct EnergyFrame {
        let endSample: Int
        let power: Float
    }

    private struct LaneState {
        var sampleCount = 0
        var analyzedSampleCount = 0
        var vadState = VadStreamState.initial()
        var vadCarry: [Int16] = []
        var energyCarry: [Int16] = []
        var energyFrames: [EnergyFrame] = []
        var lowVADBlockPowers: [Float] = []
        var provisionalNoisePower: Float?
        var lastVADSpeechSample: Int?
        var invalidated = false
    }

    private static let vadBlockSize = 4096
    private static let energyFrameSize = 160
    private static let retainedEnergyFrames = 800
    private static let speechPowerMargin: Float = 0.005 * 0.005

    private let manager: VadManager?
    private let probability: Probability?
    private var lanes: [String: LaneState] = [:]
    private var laneTails: [String: Task<Void, Never>] = [:]

    init(manager: VadManager) {
        self.manager = manager
        probability = nil
    }

    /// Injects only the per-block prediction so tests can run without model assets.
    init(probability: @escaping Probability) {
        manager = nil
        self.probability = probability
    }

    static func localFactory(modelURL: URL?) -> @Sendable () -> any LiveSpeechActivityDetecting {
        {
            guard let modelURL else {
                return LiveSpeechActivityDetector(probability: { _, _ in
                    throw LiveSpeechActivityError.modelUnavailable
                })
            }

            do {
                let configuration = MLModelConfiguration()
                configuration.computeUnits = .cpuOnly
                let model = try MLModel(contentsOf: modelURL, configuration: configuration)
                let manager = VadManager(config: VadConfig(computeUnits: .cpuOnly), vadModel: model)
                return LiveSpeechActivityDetector(manager: manager)
            } catch {
                return LiveSpeechActivityDetector(probability: { _, _ in
                    throw LiveSpeechActivityError.modelUnavailable
                })
            }
        }
    }

    static func resourceURL() -> URL? {
        let modelName = "silero-vad-unified-256ms-v6.2.1.mlmodelc"
        let bundledURL = Bundle.main.resourceURL?
            .appendingPathComponent("VoiceActivity", isDirectory: true)
            .appendingPathComponent(modelName, isDirectory: true)
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let repositoryURL = repositoryRoot
            .appendingPathComponent("Resources/VoiceActivity/\(modelName)", isDirectory: true)

        return [bundledURL, repositoryURL].compactMap { $0 }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func productionFactory() -> (@Sendable () -> any LiveSpeechActivityDetecting)? {
        guard !DebugLogger.isRunningUnderXCTest else { return nil }
        return localFactory(modelURL: resourceURL())
    }

    func append(_ samples: [Int16], lane: Lane) async throws -> LiveSpeechActivitySnapshot {
        let key = lane.rawValue
        let predecessor = laneTails[key]
        let operation = Task<LiveSpeechActivitySnapshot, Error> {
            await predecessor?.value
            return try await self.process(samples, lane: lane)
        }
        laneTails[key] = Task { _ = try? await operation.value }
        return try await operation.value
    }

    private func process(_ samples: [Int16], lane: Lane) async throws -> LiveSpeechActivitySnapshot {
        let key = lane.rawValue
        var state = lanes[key] ?? LaneState()
        guard !state.invalidated else { throw LiveSpeechActivityError.laneInvalidated }

        let firstSample = state.sampleCount
        state.sampleCount += samples.count
        Self.appendEnergyFrames(samples, startingAt: firstSample, state: &state)
        state.vadCarry.append(contentsOf: samples)

        do {
            while state.vadCarry.count >= Self.vadBlockSize {
                let block = Array(state.vadCarry.prefix(Self.vadBlockSize))
                let floats = block.map { Float($0) / 32768 }
                let prediction: Float
                if let manager {
                    let result = try await manager.processStreamingChunk(floats, state: state.vadState)
                    state.vadState = result.state
                    prediction = result.probability
                } else if let probability {
                    prediction = try await probability(floats, lane)
                } else {
                    throw LiveSpeechActivityError.missingPredictor
                }
                guard prediction.isFinite, (0...1).contains(prediction) else {
                    throw LiveSpeechActivityError.invalidProbability
                }

                state.vadCarry.removeFirst(Self.vadBlockSize)
                state.analyzedSampleCount += Self.vadBlockSize
                let power = Self.power(floats)
                if prediction < 0.5 { state.provisionalNoisePower = power }
                if prediction >= 0.5, let lastNonzero = block.lastIndex(where: { $0 != 0 }) {
                    // Recurrent hangover cannot turn trailing digital zeros into voiced time.
                    state.lastVADSpeechSample = state.analyzedSampleCount - block.count + lastNonzero + 1
                } else if prediction < 0.15 {
                    if state.lowVADBlockPowers.count == 3 { state.lowVADBlockPowers.removeFirst() }
                    state.lowVADBlockPowers.append(power)
                }
            }
        } catch {
            // A failed block leaves the recurrent stream uncertain; require a fresh detector epoch.
            state.invalidated = true
            lanes[key] = state
            throw error
        }

        lanes[key] = state
        return Self.snapshot(state)
    }

    private static func snapshot(_ state: LaneState) -> LiveSpeechActivitySnapshot {
        let noisePower: Float? = state.lowVADBlockPowers.count == 3
            ? state.lowVADBlockPowers.sorted()[1]
            : nil
        let threshold = (noisePower ?? state.provisionalNoisePower ?? 0) + speechPowerMargin
        let lastFrameSpeech = state.energyFrames.reversed().first { $0.power >= threshold }?.endSample
        let partialFrameSpeech = !state.energyCarry.isEmpty && power(state.energyCarry) >= threshold

        return LiveSpeechActivitySnapshot(
            sampleCount: state.sampleCount,
            lastEnergySpeechSample: partialFrameSpeech ? state.sampleCount : lastFrameSpeech,
            lastVADSpeechSample: state.lastVADSpeechSample,
            noisePower: noisePower,
            analyzedSampleCount: state.analyzedSampleCount
        )
    }

    private static func appendEnergyFrames(_ samples: [Int16], startingAt offset: Int, state: inout LaneState) {
        var index = 0

        if !state.energyCarry.isEmpty {
            let count = min(energyFrameSize - state.energyCarry.count, samples.count)
            state.energyCarry.append(contentsOf: samples[..<count])
            index += count
            if state.energyCarry.count == energyFrameSize {
                state.energyFrames.append(EnergyFrame(endSample: offset + index, power: power(state.energyCarry)))
                state.energyCarry.removeAll(keepingCapacity: true)
            }
        }

        while index + energyFrameSize <= samples.count {
            let frame = samples[index..<(index + energyFrameSize)]
            state.energyFrames.append(EnergyFrame(endSample: offset + index + energyFrameSize, power: power(frame)))
            index += energyFrameSize
        }
        if index < samples.count {
            state.energyCarry.append(contentsOf: samples[index...])
        }
        if state.energyFrames.count > retainedEnergyFrames {
            state.energyFrames.removeFirst(state.energyFrames.count - retainedEnergyFrames)
        }
    }

    private static func power<S: Collection>(_ samples: S) -> Float where S.Element == Int16 {
        guard !samples.isEmpty else { return 0 }
        return samples.reduce(Float.zero) { sum, sample in
            let value = Float(sample) / 32768
            return sum + value * value
        } / Float(samples.count)
    }

    private static func power(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        return samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count)
    }
}

private enum LiveSpeechActivityError: Error {
    case laneInvalidated
    case missingPredictor
    case invalidProbability
    case modelUnavailable
}
