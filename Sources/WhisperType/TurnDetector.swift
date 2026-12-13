import CoreML
import Foundation

/// Detects the end of a speaker turn from raw audio using Smart Turn v3.2.
/// Input: 16 kHz mono float32 samples (last 8 s = 128000 samples, zero-padded at front).
/// Output: probability that turn is complete (> 0.5 threshold).
/// Measured latency: 2.9 ms on Neural Engine, 6.3 ms on CPU (Apple Silicon).
final class TurnDetector: @unchecked Sendable {
    enum Failure: Error, CustomStringConvertible, Equatable {
        case resourceMissing
        case load(Error)
        case predict(Error)

        var description: String {
            switch self {
            case .resourceMissing:
                return "model resource missing"
            case .load(let error):
                return "failed to load model: \(error.localizedDescription)"
            case .predict(let error):
                return "failed to predict: \(error.localizedDescription)"
            }
        }

        static func == (lhs: Failure, rhs: Failure) -> Bool {
            switch (lhs, rhs) {
            case (.resourceMissing, .resourceMissing):
                return true
            case (.load(let l), .load(let r)):
                return (l as NSError) == (r as NSError)
            case (.predict(let l), .predict(let r)):
                return (l as NSError) == (r as NSError)
            default:
                return false
            }
        }
    }

    static let windowSamples = 128_000
    static let sampleRate = 16_000.0
    static let threshold: Float = 0.5

    let modelURL: URL?
    let computeUnits: MLComputeUnits

    private let queue = DispatchQueue(label: "com.aed.whisper.TurnDetector", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()
    private var model: MLModel?
    private var loggedFailureKinds = Set<String>()

    /// Resolves smart_turn.mlmodelc the way OverlayRendererAssets resolves its files:
    /// Bundle.main.resourceURL/SmartTurn first, then the repository's Resources/SmartTurn
    /// relative to the working directory, then relative to #filePath for tests.
    static func resourceURL(callerFilePath: StaticString = #filePath) -> URL? {
        let modelFileName = "smart_turn.mlmodelc"
        let directoryName = "SmartTurn"

        if let bundleResource = Bundle.main.resourceURL {
            let bundleSubdir = bundleResource
                .appendingPathComponent(directoryName)
                .appendingPathComponent(modelFileName)
            if FileManager.default.fileExists(atPath: bundleSubdir.path) {
                return bundleSubdir
            }
            let bundleDirect = bundleResource.appendingPathComponent(modelFileName)
            if FileManager.default.fileExists(atPath: bundleDirect.path) {
                return bundleDirect
            }
        }

        let cwdCandidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources")
            .appendingPathComponent(directoryName)
            .appendingPathComponent(modelFileName)
        if FileManager.default.fileExists(atPath: cwdCandidate.path) {
            return cwdCandidate
        }

        for anchor in ["\(callerFilePath)", "\(#filePath)"] {
            var dir = URL(fileURLWithPath: anchor).deletingLastPathComponent()
            for _ in 0..<5 {
                let candidate = dir
                    .appendingPathComponent("Resources")
                    .appendingPathComponent(directoryName)
                    .appendingPathComponent(modelFileName)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }

        return nil
    }

    init(modelURL: URL? = TurnDetector.resourceURL(), computeUnits: MLComputeUnits = .all) {
        self.modelURL = modelURL
        self.computeUnits = computeUnits
        queue.setSpecific(key: queueKey, value: ())
    }

    private func performOnQueue<T>(_ block: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return try block()
        } else {
            return try queue.sync(execute: block)
        }
    }

    /// Loads lazily on first use, on a private serial queue; loading is never on the main thread.
    func prepare() throws {
        try performOnQueue {
            try prepareLocked()
        }
    }

    var isReady: Bool {
        performOnQueue {
            model != nil
        }
    }

    private func prepareLocked() throws {
        if model != nil {
            return
        }
        guard let url = modelURL, FileManager.default.fileExists(atPath: url.path) else {
            throw Failure.resourceMissing
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        do {
            self.model = try MLModel(contentsOf: url, configuration: configuration)
        } catch {
            throw Failure.load(error)
        }
    }

    /// `samples` are 16 kHz mono float32, oldest first. Uses the last 128000 samples, zero-pads the front.
    /// Returns the probability the turn is complete. Serialised on the private queue; safe to call from any thread.
    func endOfTurnProbability(_ samples: [Float]) throws -> Float {
        try performOnQueue {
            if model == nil {
                try prepareLocked()
            }
            guard let model = self.model else {
                throw Failure.resourceMissing
            }

            let window: MLMultiArray
            do {
                window = try MLMultiArray(
                    shape: [1, NSNumber(value: Self.windowSamples)],
                    dataType: .float32
                )
            } catch {
                throw Failure.predict(error)
            }

            let floatPtr = window.dataPointer.bindMemory(to: Float.self, capacity: Self.windowSamples)
            let tail = samples.suffix(Self.windowSamples)
            let tailCount = tail.count
            let offset = Self.windowSamples - tailCount

            if offset > 0 {
                memset(floatPtr, 0, offset * MemoryLayout<Float>.stride)
            }
            if tailCount > 0 {
                tail.withUnsafeBufferPointer { buffer in
                    if let base = buffer.baseAddress {
                        memcpy(floatPtr + offset, base, tailCount * MemoryLayout<Float>.stride)
                    }
                }
            }

            let input: MLDictionaryFeatureProvider
            do {
                input = try MLDictionaryFeatureProvider(dictionary: ["audio": window])
            } catch {
                throw Failure.predict(error)
            }

            let output: MLFeatureProvider
            do {
                output = try model.prediction(from: input)
            } catch {
                throw Failure.predict(error)
            }

            guard let probArray = output.featureValue(for: "probability")?.multiArrayValue else {
                throw Failure.predict(NSError(
                    domain: "com.aed.whisper.TurnDetector",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Missing probability output in prediction"]
                ))
            }

            let probability: Float
            if probArray.dataType == .float32 {
                probability = probArray.dataPointer.bindMemory(to: Float.self, capacity: 1).pointee
            } else {
                probability = probArray[0].floatValue
            }
            return probability
        }
    }

    /// false on any failure, logs once per failure kind, source "TurnDetector"
    func isTurnComplete(_ samples: [Float]) -> Bool {
        do {
            let prob = try endOfTurnProbability(samples)
            return prob > Self.threshold
        } catch {
            let kind: String
            let message: String
            if let failure = error as? Failure {
                switch failure {
                case .resourceMissing:
                    kind = "resourceMissing"
                    message = "resource missing"
                case .load(let underlying):
                    kind = "load"
                    message = "load failed (\(underlying))"
                case .predict(let underlying):
                    kind = "predict"
                    message = "prediction failed (\(underlying))"
                }
            } else {
                kind = "other"
                message = "\(error)"
            }

            performOnQueue {
                if !loggedFailureKinds.contains(kind) {
                    loggedFailureKinds.insert(kind)
                    DebugLogger.shared.log(message, source: "TurnDetector")
                }
            }
            return false
        }
    }
}
