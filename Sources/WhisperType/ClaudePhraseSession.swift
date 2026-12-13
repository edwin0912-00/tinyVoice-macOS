import Foundation
import Darwin

/// One tool-free CLI conversation per meeting; stop discards its context and pending verdict.
actor ClaudePhraseSession: LivePhraseSemanticVerifying {
    private let executable: String?
    private let model: String?
    private let timeout: TimeInterval
    private let observer: (@Sendable (String) -> Void)?
    private var connection: ClaudeStreamConnection?
    private var reader: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var generation = 0
    private var pending: (UUID, CheckedContinuation<LivePhraseSemanticVerdict, Never>)?

    init(executable: String? = CLILocator.find("claude"), timeout: TimeInterval = 20,
         observer: (@Sendable (String) -> Void)? = nil, model: String? = nil) {
        self.executable = executable
        self.model = model
        self.timeout = timeout.isFinite ? min(max(timeout, 0.05), 30) : 20
        self.observer = observer
    }

    func prepare() async {
        guard connection == nil, !Task.isCancelled else { return }
        // Prime only static rules and an empty transcript before real speech arrives.
        _ = await request(text: "")
    }

    func stop() async { closeSession() }

    private func closeSession() {
        generation += 1
        deadline?.cancel()
        deadline = nil
        let waiting = pending
        pending = nil
        connection?.close()
        connection = nil
        reader?.cancel()
        reader = nil
        waiting?.1.resume(returning: .uncertain)
    }

    func verify(text: String) async -> LivePhraseSemanticVerdict {
        await verify(text: text, previousCompletedThought: nil)
    }

    func verify(text: String, previousCompletedThought: String?) async -> LivePhraseSemanticVerdict {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .uncertain }
        return await request(text: text, previousCompletedThought: previousCompletedThought)
    }

    private func request(text: String, previousCompletedThought: String? = nil) async -> LivePhraseSemanticVerdict {
        guard !Task.isCancelled, pending == nil else { return .uncertain }
        do { try startIfNeeded() } catch { return .uncertain }
        let id = UUID()
        let epoch = generation
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending = (id, continuation)
                deadline = Task { [weak self, timeout] in
                    do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) }
                    catch { return }
                    await self?.cancel(id, epoch: epoch)
                }
                do {
                    let content = OllamaLivePhraseSemanticVerifier.userPrompt(for: text,
                        previousCompletedThought: previousCompletedThought)
                    let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
                    var data = try JSONSerialization.data(withJSONObject: message)
                    data.append(0x0A)
                    connection?.send(data)
                } catch { closeSession() }
            }
        } onCancel: {
            Task { await self.cancel(id, epoch: epoch) }
        }
    }

    private func cancel(_ id: UUID, epoch: Int) {
        guard generation == epoch, pending?.0 == id else { return }
        closeSession()
    }

    private func startIfNeeded() throws {
        if connection != nil { return }
        guard let executable else { throw MeetingBrainError(message: "claude CLI not found") }
        generation += 1
        let epoch = generation
        let (events, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let next = try ClaudeStreamConnection(executable: executable, model: model,
                                              systemPrompt: OllamaLivePhraseSemanticVerifier.systemPrompt, events: continuation)
        connection = next
        reader = Task { [weak self] in
            for await line in events {
                guard !Task.isCancelled else { break }
                await self?.receive(line, epoch: epoch)
            }
            await self?.ended(epoch: epoch)
        }
    }

    private func receive(_ data: Data, epoch: Int) {
        guard generation == epoch,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["type"] as? String == "result", let waiting = pending else { return }
        observer?(String(decoding: data, as: UTF8.self))
        let verdict: LivePhraseSemanticVerdict
        if json["is_error"] as? Bool == false,
           let answer = json["result"] as? String {
            verdict = OllamaLivePhraseSemanticVerifier.parseVerdict(answer) ?? .uncertain
        } else { verdict = .uncertain }
        deadline?.cancel()
        deadline = nil
        pending = nil
        waiting.1.resume(returning: verdict)
    }

    private func ended(epoch: Int) {
        guard generation == epoch else { return }
        closeSession()
    }
}

/// One `claude -p` process speaking stream-json on both pipes, shared by
/// the phrase session (meetings) and the polish session (dictation).
final class ClaudeStreamConnection: @unchecked Sendable {
    let process = Process()
    private let input = Pipe()
    private let writes = DispatchQueue(label: "tinyvoice.claude-phrase.stdin")

    init(executable: String, model: String?, systemPrompt: String, events: AsyncStream<Data>.Continuation) throws {
        let output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                             "--tools", "", "--strict-mcp-config", "--disallowedTools", "mcp__*",
                             "--disable-slash-commands", "--no-session-persistence", "--effort", "low",
                             "--system-prompt", systemPrompt]
        if let model { process.arguments?.append(contentsOf: ["--model", model]) }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = [FileManager.default.homeDirectoryForCurrentUser.path + "/bin",
                               "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
                               environment["PATH"] ?? ""].joined(separator: ":")
        process.environment = environment
        // A CLI exit during a queued write must not terminate the host app with SIGPIPE.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        // Drain both pipes continuously so CLI diagnostics cannot block a result.
        DispatchQueue.global(qos: .utility).async {
            while !errors.fileHandleForReading.availableData.isEmpty {}
            try? errors.fileHandleForReading.close()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            var buffer = Data()
            defer { events.finish(); try? output.fileHandleForReading.close() }
            while true {
                let bytes = output.fileHandleForReading.availableData
                if bytes.isEmpty { break }
                buffer.append(bytes)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    switch events.yield(Data(buffer[..<newline])) {
                    case .enqueued: break
                    case .dropped, .terminated: return
                    @unknown default: return
                    }
                    buffer.removeSubrange(...newline)
                }
                // A broken CLI must not grow an unterminated event without bound.
                if buffer.count > 1_048_576 { return }
            }
            if !buffer.isEmpty { events.yield(buffer) }
        }
    }

    func send(_ data: Data) {
        writes.async { [input, process] in
            do { try input.fileHandleForWriting.write(contentsOf: data) }
            catch { if process.isRunning { process.terminate() } }
        }
    }

    func close() {
        if process.isRunning {
            let ownedPID = process.processIdentifier
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [process] in
                if ownedPID > 0, process.isRunning, process.processIdentifier == ownedPID {
                    Darwin.kill(ownedPID, SIGKILL)
                }
            }
        }
        writes.async { [input] in try? input.fileHandleForWriting.close() }
    }

    deinit { close() }
}
