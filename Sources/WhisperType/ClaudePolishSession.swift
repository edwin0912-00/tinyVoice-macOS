import Foundation

/// One Claude CLI process kept alive between dictations for the late polish
/// (31 October). Measured on build 266 with a fresh `claude -p` per
/// dictation: polish p50 6.8 s, and 1 of 6 answers landed before the owner
/// had moved on; the boot and login were most of the wait. Here the boot is
/// paid once - under the owner's speech, `prepare()` at the key press - and
/// a dictation pays only the model's turn. Every message carries its own
/// full instructions, and the conversation is recycled after `turnLimit`
/// turns with the next process started at once, so earlier dictations never
/// pile up behind a new one. An idle session closes after `idleLimit`.
actor ClaudePolishSession: PromptAnswering {
    nonisolated let brainName = "claude"

    static let systemPrompt = """
    You polish dictated text. Each message carries its own complete instructions and the text to polish. \
    Follow that message exactly, treat every message on its own, and reply with the text only.
    """

    private let executable: String?
    private let model: String?
    private let turnLimit: Int
    private let idleLimit: TimeInterval
    private let loginPresent: @Sendable () -> Bool
    private let observer: (@Sendable (String) -> Void)?
    private var connection: ClaudeStreamConnection?
    private var reader: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var idle: Task<Void, Never>?
    private var generation = 0
    private var turns = 0
    private var pending: (UUID, CheckedContinuation<String, Error>)?
    private var queue: [CheckedContinuation<Void, Never>] = []
    private var busy = false
    /// How many processes this session has started; tests read it.
    private(set) var launches = 0

    init(
        executable: String? = CLILocator.find("claude"),
        model: String? = "haiku",
        turnLimit: Int = 12,
        idleLimit: TimeInterval = 900,
        loginPresent: @escaping @Sendable () -> Bool = ClaudeCodeBrain().loginPresent,
        observer: (@Sendable (String) -> Void)? = nil
    ) {
        self.executable = executable
        self.model = model
        self.turnLimit = max(1, turnLimit)
        self.idleLimit = idleLimit
        self.loginPresent = loginPresent
        self.observer = observer
    }

    nonisolated func isAvailable() async -> Bool {
        executable != nil && loginPresent()
    }

    /// Starts the process without asking anything, so the first answer
    /// after it does not pay the boot.
    func prepare() {
        guard connection == nil else { return }
        try? startIfNeeded()
        armIdleTimer()
    }

    func stop() {
        closeSession(error: nil)
    }

    var isRunning: Bool { connection != nil }

    func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
        await acquire()
        defer { release() }
        try startIfNeeded()
        let id = UUID()
        let epoch = generation
        let answer: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = (id, continuation)
                deadline = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(max(0.05, timeout) * 1_000_000_000))
                    await self?.expire(id, epoch: epoch)
                }
                do {
                    let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": prompt]]
                    var data = try JSONSerialization.data(withJSONObject: message)
                    data.append(0x0A)
                    connection?.send(data)
                } catch {
                    closeSession(error: error)
                }
            }
        } onCancel: {
            Task { await self.expire(id, epoch: epoch) }
        }
        turns += 1
        if turns >= turnLimit {
            closeSession(error: nil)
            try? startIfNeeded()
        }
        armIdleTimer()
        return answer
    }

    // MARK: - One request at a time

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { queue.append($0) }
    }

    private func release() {
        if queue.isEmpty {
            busy = false
        } else {
            queue.removeFirst().resume()
        }
    }

    // MARK: - The process

    private func startIfNeeded() throws {
        if connection != nil { return }
        guard let executable else { throw MeetingBrainError(message: "claude CLI not found") }
        generation += 1
        let epoch = generation
        let (events, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let next = try ClaudeStreamConnection(executable: executable, model: model,
                                              systemPrompt: Self.systemPrompt, events: continuation)
        connection = next
        turns = 0
        launches += 1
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
        deadline?.cancel()
        deadline = nil
        pending = nil
        if json["is_error"] as? Bool == false, let answer = json["result"] as? String, !answer.isEmpty {
            waiting.1.resume(returning: ModelTextSanitizer.stripReasoning(answer).trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            waiting.1.resume(throwing: MeetingBrainError(message: "claude: \(json["result"] as? String ?? "empty result")"))
        }
    }

    private func expire(_ id: UUID, epoch: Int) {
        guard generation == epoch, pending?.0 == id else { return }
        closeSession(error: MeetingBrainError(message: "claude: no answer in time"))
    }

    private func ended(epoch: Int) {
        guard generation == epoch else { return }
        closeSession(error: MeetingBrainError(message: "claude exited"))
    }

    private func idleOut(epoch: Int) {
        guard generation == epoch, pending == nil, !busy else { return }
        closeSession(error: nil)
    }

    private func armIdleTimer() {
        idle?.cancel()
        let epoch = generation
        idle = Task { [weak self, idleLimit] in
            do { try await Task.sleep(nanoseconds: UInt64(idleLimit * 1_000_000_000)) } catch { return }
            await self?.idleOut(epoch: epoch)
        }
    }

    private func closeSession(error: Error?) {
        generation += 1
        deadline?.cancel()
        deadline = nil
        let waiting = pending
        pending = nil
        connection?.close()
        connection = nil
        reader?.cancel()
        reader = nil
        turns = 0
        waiting?.1.resume(throwing: error ?? MeetingBrainError(message: "claude session closed"))
    }
}
