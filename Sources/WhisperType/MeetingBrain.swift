import Foundation

/// The meeting's model, chosen and raced.
///
/// Everything a meeting asks a model for - the summary, the rolling summary,
/// claims, tasks, the assistant's answers - goes through one call,
/// `ask(_:timeout:)`, which until 3 September always meant the local 12B
/// through Ollama: 3-7 s a call and the fans up for the length of a meeting.
/// The owner has two subscriptions already logged in on this Mac - Claude
/// Code and Codex - and next to no volume of calls. So the meeting can ask
/// them too, through their own CLIs (the sanctioned way to use a
/// subscription: the app never touches a token, the CLI reads its own login
/// from the Keychain or `~/.codex/auth.json`, and a login done once on a Mac
/// serves every later call).
///
/// `race` sends the prompt to every backend that is available and takes the
/// first good answer; the others are cancelled and their processes killed.
/// Measured 3 September on this Mac: Claude CLI (haiku) 3.5-3.9 s a text
/// call, Codex (gpt-5.5) 13 s, Ollama 12B 3.2 s warm / 7.3 s cold. Racing
/// makes the meeting as fast as the fastest one that day, and quieter
/// whenever a cloud answer lands before the 12B has spun up.
enum MeetingBrainSettings {
    static let key = "meeting.brain.v1"

    enum Choice: String, CaseIterable {
        case race
        case ollama
        case claude
        case codex

        var label: String {
            switch self {
            case .race: return "Fastest of all (race)"
            case .ollama: return "Local 12B (Ollama)"
            case .claude: return "Claude Code"
            case .codex: return "Codex"
            }
        }
    }

    static func choice(defaults: UserDefaults = .standard) -> Choice {
        // Local, unless the owner says otherwise. `race` was the default for
        // one day; it sends the meeting's text to `claude -p` and `codex exec`,
        // which are cloud calls, and the owner's standing rule - written in
        // CLAUDE.md as "Nothing paid, nothing remote. No cloud call is added
        // without the user asking for it" - forbids that as a default. The
        // choice stays in the menu; only what happens when nobody chose has
        // changed. Found by the audit of 4 September.
        guard let raw = defaults.string(forKey: key), let c = Choice(rawValue: raw) else { return .ollama }
        return c
    }

    static func setChoice(_ choice: Choice, defaults: UserDefaults = .standard) {
        defaults.set(choice.rawValue, forKey: key)
    }
}

/// The scheduled glossary teacher has its own provider choice: meeting text
/// and raw dictation examples are separate privacy decisions.
enum GlossaryLearningSettings {
    static let key = "glossary.learning.brain.v1"

    enum Choice: String, CaseIterable {
        case ollama
        case claude
        case codex

        var label: String {
            switch self {
            case .ollama: return "Local Ollama"
            case .claude: return "Claude Code (CLI default)"
            case .codex: return "Codex (CLI default)"
            }
        }
    }

    static func choice(defaults: UserDefaults = .standard) -> Choice {
        guard let raw = defaults.string(forKey: key), let choice = Choice(rawValue: raw) else {
            return .ollama
        }
        return choice
    }

    static func setChoice(_ choice: Choice, defaults: UserDefaults = .standard) {
        defaults.set(choice.rawValue, forKey: key)
    }

    static func model(for choice: Choice, defaults: UserDefaults = .standard) -> String? {
        let value = defaults.string(forKey: "glossary.learning.model.\(choice.rawValue).v1")
        return value?.isEmpty == false ? value : nil
    }

    static func setModel(_ model: String?, for choice: Choice, defaults: UserDefaults = .standard) {
        let key = "glossary.learning.model.\(choice.rawValue).v1"
        if let model, !model.isEmpty { defaults.set(model, forKey: key) }
        else { defaults.removeObject(forKey: key) }
    }

    static func configuredAnswerer(
        for choice: Choice,
        model: String?,
        ollama: PromptAnswering,
        claude: PromptAnswering? = nil,
        codex: PromptAnswering? = nil
    ) -> PromptAnswering {
        switch choice {
        case .ollama: return ollama
        case .claude: return claude ?? ClaudeCodeBrain(model: model)
        case .codex: return codex ?? CodexBrain(model: model)
        }
    }

    static func answerer(
        for choice: Choice,
        model: String? = nil,
        ollama: PromptAnswering,
        claude: PromptAnswering? = nil,
        codex: PromptAnswering? = nil
    ) async -> PromptAnswering {
        guard choice != .ollama else { return ollama }
        let selected = configuredAnswerer(
            for: choice, model: model, ollama: ollama, claude: claude, codex: codex
        )
        guard await selected.isAvailable() else {
            DebugLogger.shared.log(
                "glossary provider \(selected.brainName) unavailable; using local Ollama",
                source: "Glossary"
            )
            return ollama
        }
        return selected
    }

    static func ask(
        _ prompt: String,
        selected: PromptAnswering,
        local: PromptAnswering,
        timeout: TimeInterval
    ) async throws -> (text: String, usedLocalFallback: Bool) {
        do {
            return (try await selected.ask(prompt, timeout: timeout), false)
        } catch {
            guard selected.brainName != local.brainName else { throw error }
            DebugLogger.shared.log(
                "glossary provider \(selected.brainName) failed; retrying local Ollama: \(error.localizedDescription)",
                source: "Glossary"
            )
            return (try await local.ask(prompt, timeout: timeout), true)
        }
    }
}

/// One thing that can answer a prompt. `TextCorrector` (Ollama) and the two
/// CLIs conform.
protocol PromptAnswering: Sendable {
    var brainName: String { get }
    func isAvailable() async -> Bool
    func ask(_ prompt: String, timeout: TimeInterval) async throws -> String
}

struct MeetingBrainError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Runs a command with stdin, stdout, a timeout and cancellation. Replaced in
/// tests by a stub so the CLIs' parsing and the race can be proved without
/// spawning anything.
protocol ProcessRunning: Sendable {
    func run(executable: String, arguments: [String], stdin: String?, timeout: TimeInterval) async throws -> String
}

struct SystemProcessRunner: ProcessRunning {
    func run(executable: String, arguments: [String], stdin: String?, timeout: TimeInterval) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ([FileManager.default.homeDirectoryForCurrentUser.path + "/bin",
                        "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
            + [env["PATH"] ?? ""]).joined(separator: ":")
        process.environment = env
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                let lock = NSLock()
                var finished = false
                func finish(_ result: Result<String, Error>) {
                    lock.lock(); defer { lock.unlock() }
                    guard !finished else { return }
                    finished = true
                    cont.resume(with: result)
                }
                process.terminationHandler = { p in
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    let text = String(data: data, encoding: .utf8) ?? ""
                    if p.terminationStatus == 0 {
                        finish(.success(text))
                    } else {
                        let err = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                        finish(.failure(MeetingBrainError(message: "\(executable) exited \(p.terminationStatus): \(err.prefix(300))")))
                    }
                }
                do {
                    try process.run()
                } catch {
                    finish(.failure(error))
                    return
                }
                if let stdin, let data = stdin.data(using: .utf8) {
                    input.fileHandleForWriting.write(data)
                }
                try? input.fileHandleForWriting.close()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    if process.isRunning {
                        process.terminate()
                        finish(.failure(MeetingBrainError(message: "\(executable) timed out after \(Int(timeout)) s")))
                    }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}

/// Finds a CLI on this Mac without relying on the app's own PATH, which under
/// launchd is nearly empty.
enum CLILocator {
    static func find(_ name: String, extra: [String] = []) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dirs = extra + ["\(home)/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "/usr/bin"]
        for dir in dirs {
            let path = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }
}

/// `claude -p` with JSON output. The login lives in the Keychain item
/// "Claude Code-credentials", written by `claude` itself; the app never
/// reads it, it only checks that it exists so an unauthenticated Mac is not
/// raced against for nothing.
struct ClaudeCodeBrain: PromptAnswering {
    let brainName = "claude"
    var model: String? = "haiku"
    var runner: ProcessRunning = SystemProcessRunner()
    var executable: String? = CLILocator.find("claude")
    var loginPresent: @Sendable () -> Bool = {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        task.arguments = ["find-generic-password", "-s", "Claude Code-credentials"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
        task.waitUntilExit()
        if task.terminationStatus == 0 { return true }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return FileManager.default.fileExists(atPath: "\(home)/.claude/.credentials.json")
    }

    func isAvailable() async -> Bool {
        executable != nil && loginPresent()
    }

    func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
        guard let executable else { throw MeetingBrainError(message: "claude CLI not found") }
        var arguments = ["-p", "--output-format", "json"]
        if let model { arguments += ["--model", model] }
        // These are text-only requests; --tools alone does not disable MCP tools.
        arguments += ["--tools", "", "--strict-mcp-config", "--disallowedTools", "mcp__*",
                      "--disable-slash-commands", "--no-session-persistence"]
        let out = try await runner.run(
            executable: executable,
            arguments: arguments,
            stdin: prompt,
            timeout: timeout
        )
        return try Self.parse(out)
    }

    static func parse(_ json: String) throws -> String {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MeetingBrainError(message: "claude: not JSON: \(json.prefix(200))")
        }
        if obj["is_error"] as? Bool == true {
            throw MeetingBrainError(message: "claude: \(obj["result"] as? String ?? "error")")
        }
        guard let result = obj["result"] as? String, !result.isEmpty else {
            throw MeetingBrainError(message: "claude: empty result")
        }
        return ModelTextSanitizer.stripReasoning(result).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// `codex exec` reading the prompt from stdin and writing only the final
/// message to a file, because its stdout is a transcript with hook noise.
/// Login: `~/.codex/auth.json`, written by `codex login`.
struct CodexBrain: PromptAnswering {
    let brainName = "codex"
    var model: String? = nil
    var runner: ProcessRunning = SystemProcessRunner()
    var executable: String? = CLILocator.find("codex")
    var loginPresent: @Sendable () -> Bool = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return FileManager.default.fileExists(atPath: "\(home)/.codex/auth.json")
    }
    var outputFile: @Sendable () -> URL = {
        FileManager.default.temporaryDirectory.appendingPathComponent("tinyvoice-codex-\(UUID().uuidString).txt")
    }

    func isAvailable() async -> Bool {
        executable != nil && loginPresent()
    }

    func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
        guard let executable else { throw MeetingBrainError(message: "codex CLI not found") }
        let file = outputFile()
        defer { try? FileManager.default.removeItem(at: file) }
        var args = ["exec", "--skip-git-repo-check", "--ephemeral", "-s", "read-only",
                    "-C", FileManager.default.temporaryDirectory.path, "-o", file.path]
        if let model { args += ["-m", model] }
        args.append("-")
        _ = try await runner.run(executable: executable, arguments: args, stdin: prompt, timeout: timeout)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else {
            throw MeetingBrainError(message: "codex: no output file")
        }
        return try Self.parse(text)
    }

    static func parse(_ text: String) throws -> String {
        let cleaned = ModelTextSanitizer.stripReasoning(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw MeetingBrainError(message: "codex: empty result") }
        return cleaned
    }
}

/// `TextCorrector`'s full-model `ask`, given a name and an availability check.
struct OllamaBrain: PromptAnswering {
    let brainName = "ollama"
    let corrector: TextCorrector
    var model: String? = nil
    func isAvailable() async -> Bool {
        (try? await corrector.isModelAvailable(model: model ?? corrector.model(for: .full))) ?? false
    }
    func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
        try await corrector.ask(prompt, model: model, timeout: timeout)
    }
}

/// The one object the meeting path holds. Reads the choice fresh on every
/// call, so flipping the menu takes effect on the next question.
final class MeetingBrain: @unchecked Sendable {
    struct Outcome: Equatable {
        let winner: String
        let milliseconds: Int
    }

    private let backends: [MeetingBrainSettings.Choice: PromptAnswering]
    private let defaults: UserDefaults
    private let onOutcome: (@Sendable (Outcome) -> Void)?

    init(
        ollama: PromptAnswering,
        claude: PromptAnswering = ClaudeCodeBrain(),
        codex: PromptAnswering = CodexBrain(),
        defaults: UserDefaults = .standard,
        onOutcome: (@Sendable (Outcome) -> Void)? = { outcome in
            DebugLogger.shared.log("meeting brain: \(outcome.winner) answered in \(outcome.milliseconds) ms", source: "Meeting")
        }
    ) {
        backends = [.ollama: ollama, .claude: claude, .codex: codex]
        self.defaults = defaults
        self.onOutcome = onOutcome
    }

    /// The backends that will take part in the next call, in the order tried.
    func contenders() async -> [PromptAnswering] {
        let choice = MeetingBrainSettings.choice(defaults: defaults)
        let order: [MeetingBrainSettings.Choice] = choice == .race ? [.claude, .codex, .ollama] : [choice]
        var result: [PromptAnswering] = []
        for key in order {
            if let backend = backends[key], await backend.isAvailable() { result.append(backend) }
        }
        // A single choice that is not available still falls back to the
        // local model rather than to silence.
        if result.isEmpty, let ollama = backends[.ollama] { result = [ollama] }
        return result
    }

    func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
        let contenders = await contenders()
        let started = Date()
        if contenders.count == 1, let only = contenders.first {
            let answer = try await only.ask(prompt, timeout: timeout)
            onOutcome?(Outcome(winner: only.brainName, milliseconds: Int(Date().timeIntervalSince(started) * 1000)))
            return answer
        }
        return try await withThrowingTaskGroup(of: (String, String).self) { group in
            for backend in contenders {
                group.addTask {
                    let text = try await backend.ask(prompt, timeout: timeout)
                    guard !text.isEmpty else { throw MeetingBrainError(message: "\(backend.brainName): empty") }
                    return (backend.brainName, text)
                }
            }
            var failures: [String] = []
            while let result = await group.nextResult() {
                switch result {
                case .success(let (name, text)):
                    group.cancelAll()
                    onOutcome?(Outcome(winner: name, milliseconds: Int(Date().timeIntervalSince(started) * 1000)))
                    return text
                case .failure(let error):
                    failures.append(error.localizedDescription)
                }
            }
            throw MeetingBrainError(message: "every brain failed: " + failures.joined(separator: " | "))
        }
    }
}

extension MeetingBrain: MeetingSummarizing {}
extension MeetingBrain: RollingSummaryProposing {}
extension MeetingBrain: ClaimProposing {}
extension MeetingBrain: TaskProposing {}
extension MeetingBrain: AssistantAnswering {}
