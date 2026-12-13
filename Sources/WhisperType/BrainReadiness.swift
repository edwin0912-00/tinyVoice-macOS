import Foundation

extension MeetingBrain {
    typealias Choice = MeetingBrainSettings.Choice
}

/// The verified readiness of a meeting brain backend.
///
/// Audit finding L4 (docs/audit/2026-09-06/live-agent-audit.md): showing a backend
/// as ready merely because its CLI binary exists is false. An honest probe must
/// check that Ollama responds on loopback, required model tags are loaded, and
/// CLIs run and report their version.
struct BrainReadiness: Sendable, Equatable {
    enum State: Sendable, Equatable {
        case ready
        case modelsMissing([String])
        case serverDown
        case binaryMissing(String)
        case unknown
    }

    let choice: MeetingBrain.Choice
    let state: State
    let warmModels: [String]

    init(choice: MeetingBrain.Choice, state: State, warmModels: [String] = []) {
        self.choice = choice
        self.state = state
        self.warmModels = warmModels
    }

    /// One short line for the menu and Settings, e.g. "Local 12B: ready, e2b warm" / "Local 12B: Ollama is not running" / "Claude Code: not installed".
    var summary: String {
        let text: String
        switch choice {
        case .ollama:
            switch state {
            case .ready:
                if warmModels.isEmpty {
                    text = "Local 12B: ready"
                } else {
                    let warmDesc = warmModels.map { Self.shortModelName($0) }.joined(separator: ", ")
                    text = "Local 12B: ready, \(warmDesc) warm"
                }
            case .modelsMissing(let missing):
                let missingDesc = missing.map { Self.shortModelName($0) }.joined(separator: ", ")
                text = "Local 12B: missing \(missingDesc)"
            case .serverDown:
                text = "Local 12B: Ollama is not running"
            case .binaryMissing(let name):
                text = "Local 12B: \(name) missing"
            case .unknown:
                text = "Local 12B: checking readiness..."
            }
        case .claude:
            switch state {
            case .ready:
                text = "Claude Code: ready"
            case .binaryMissing:
                text = "Claude Code: not installed"
            case .serverDown:
                text = "Claude Code: unavailable"
            case .modelsMissing:
                text = "Claude Code: not ready"
            case .unknown:
                text = "Claude Code: checking readiness..."
            }
        case .codex:
            switch state {
            case .ready:
                text = "Codex: ready"
            case .binaryMissing:
                text = "Codex: not installed"
            case .serverDown:
                text = "Codex: unavailable"
            case .modelsMissing:
                text = "Codex: not ready"
            case .unknown:
                text = "Codex: checking readiness..."
            }
        case .race:
            switch state {
            case .ready:
                if warmModels.isEmpty {
                    text = "Fastest of all: ready"
                } else {
                    let names = warmModels.joined(separator: ", ")
                    text = "Fastest of all: \(names) ready"
                }
            case .serverDown:
                text = "Fastest of all: Ollama is not running"
            case .modelsMissing(let missing):
                let missingDesc = missing.map { Self.shortModelName($0) }.joined(separator: ", ")
                text = "Fastest of all: missing \(missingDesc)"
            case .binaryMissing(let name):
                text = "Fastest of all: \(name) missing"
            case .unknown:
                text = "Fastest of all: checking readiness..."
            }
        }

        if text.count > 60 {
            return String(text.prefix(57)) + "..."
        }
        return text
    }

    private static func shortModelName(_ model: String) -> String {
        if model.contains("e2b") { return "e2b" }
        if model.contains("12b") { return "12b" }
        let tag = model.split(separator: ":").last.map(String.init) ?? model
        let prefix = tag.split(separator: "-").first.map(String.init) ?? tag
        return prefix.isEmpty ? model : prefix
    }
}

/// Transport abstraction allowing test injection without real network or processes.
protocol BrainProbeTransport: Sendable {
    func get(_ url: URL, timeout: TimeInterval) async throws -> Data
    func binaryVersion(_ name: String) async -> String?
}

/// Production transport executing loopback HTTP requests and environment-based version checks.
struct LiveBrainProbeTransport: BrainProbeTransport {
    func get(_ url: URL, timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    func binaryVersion(_ name: String) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = [name, "--version"]
                var env = ProcessInfo.processInfo.environment
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                env["PATH"] = ([
                    "\(home)/bin",
                    "/opt/homebrew/bin",
                    "/usr/local/bin",
                    "\(home)/.local/bin",
                    "/usr/bin",
                    "/bin"
                ] + [env["PATH"] ?? ""]).joined(separator: ":")
                process.environment = env
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice

                let lock = NSLock()
                var resumed = false
                func finish(_ version: String?) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: version)
                }

                process.terminationHandler = { p in
                    if p.terminationStatus == 0 {
                        let data = pipe.fileHandleForReading.readDataToEndOfFile()
                        let out = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        finish((out?.isEmpty == false) ? out : nil)
                    } else {
                        finish(nil)
                    }
                }

                do {
                    try process.run()
                } catch {
                    finish(nil)
                    return
                }

                DispatchQueue.global().asyncAfter(deadline: .now() + 3.0) {
                    if process.isRunning {
                        process.terminate()
                        finish(nil)
                    }
                }
            }
        }
    }
}

/// Asynchronous probe validating backend availability.
actor BrainReadinessProbe {
    static let shared = BrainReadinessProbe(transport: LiveBrainProbeTransport())

    private let transport: any BrainProbeTransport
    private let endpointBase: URL
    private let requiredModels: [String]
    private let timeout: TimeInterval

    init(
        transport: any BrainProbeTransport,
        endpointBase: URL = URL(string: "http://127.0.0.1:11434")!,
        requiredModels: [String] = ["gemma4:e2b-it-qat", "gemma4:12b-it-qat"],
        timeout: TimeInterval = 2
    ) {
        self.transport = transport
        self.endpointBase = endpointBase
        self.requiredModels = requiredModels
        self.timeout = timeout
    }

    func probe(_ choice: MeetingBrain.Choice) async -> BrainReadiness {
        switch choice {
        case .ollama:
            return await probeOllama()
        case .claude:
            return await probeCLI(name: "claude", choice: .claude)
        case .codex:
            return await probeCLI(name: "codex", choice: .codex)
        case .race:
            return await probeRace()
        }
    }

    private func probeOllama() async -> BrainReadiness {
        guard TextCorrector.isLoopbackEndpoint(endpointBase) else {
            return BrainReadiness(choice: .ollama, state: .serverDown)
        }

        var tagsURL = endpointBase.appendingPathComponent("api/tags")
        if var components = URLComponents(url: endpointBase, resolvingAgainstBaseURL: false) {
            components.path = "/api/tags"
            if let url = components.url { tagsURL = url }
        }

        let tagsData: Data
        do {
            tagsData = try await transport.get(tagsURL, timeout: timeout)
        } catch {
            return BrainReadiness(choice: .ollama, state: .serverDown)
        }

        guard let tagsPayload = try? JSONDecoder().decode(OllamaPayload.self, from: tagsData),
              let installed = tagsPayload.models else {
            return BrainReadiness(choice: .ollama, state: .serverDown)
        }

        var missing: [String] = []
        for required in requiredModels {
            let found = installed.contains { item in
                Self.modelMatches(candidate: item.name, required: required)
                    || (item.model.map { Self.modelMatches(candidate: $0, required: required) } ?? false)
            }
            if !found {
                missing.append(required)
            }
        }

        if !missing.isEmpty {
            return BrainReadiness(choice: .ollama, state: .modelsMissing(missing))
        }

        var psURL = endpointBase.appendingPathComponent("api/ps")
        if var components = URLComponents(url: endpointBase, resolvingAgainstBaseURL: false) {
            components.path = "/api/ps"
            if let url = components.url { psURL = url }
        }

        var warmModels: [String] = []
        if let psData = try? await transport.get(psURL, timeout: timeout),
           let psPayload = try? JSONDecoder().decode(OllamaPayload.self, from: psData),
           let running = psPayload.models {
            for required in requiredModels {
                let isWarm = running.contains { item in
                    Self.modelMatches(candidate: item.name, required: required)
                        || (item.model.map { Self.modelMatches(candidate: $0, required: required) } ?? false)
                }
                if isWarm {
                    warmModels.append(required)
                }
            }
        }

        return BrainReadiness(choice: .ollama, state: .ready, warmModels: warmModels)
    }

    private func probeCLI(name: String, choice: MeetingBrain.Choice) async -> BrainReadiness {
        let version = await transport.binaryVersion(name)
        if version != nil {
            return BrainReadiness(choice: choice, state: .ready)
        } else {
            return BrainReadiness(choice: choice, state: .binaryMissing(name))
        }
    }

    private func probeRace() async -> BrainReadiness {
        async let ollama = probeOllama()
        async let claudeVersion = transport.binaryVersion("claude")
        async let codexVersion = transport.binaryVersion("codex")

        let (ollamaReadiness, cVer, xVer) = await (ollama, claudeVersion, codexVersion)

        var readyNames: [String] = []
        if ollamaReadiness.state == .ready {
            readyNames.append("Local 12B")
        }
        if cVer != nil {
            readyNames.append("Claude Code")
        }
        if xVer != nil {
            readyNames.append("Codex")
        }

        if !readyNames.isEmpty {
            return BrainReadiness(choice: .race, state: .ready, warmModels: readyNames)
        } else {
            let state: BrainReadiness.State = (ollamaReadiness.state == .serverDown) ? .serverDown : .unknown
            return BrainReadiness(choice: .race, state: state)
        }
    }

    static func modelMatches(candidate: String, required: String) -> Bool {
        if candidate == required { return true }
        let cParts = candidate.split(separator: ":", omittingEmptySubsequences: false)
        let rParts = required.split(separator: ":", omittingEmptySubsequences: false)
        if cParts.count >= 2 && rParts.count >= 2 {
            let cName = String(cParts[0]).split(separator: "/").last.map(String.init) ?? String(cParts[0])
            let rName = String(rParts[0]).split(separator: "/").last.map(String.init) ?? String(rParts[0])
            let cTag = String(cParts[1])
            let rTag = String(rParts[1])
            return cName == rName && cTag == rTag
        }
        return candidate == required
    }
}

private struct OllamaPayload: Decodable {
    struct ModelItem: Decodable {
        let name: String
        let model: String?
    }
    let models: [ModelItem]?
}
