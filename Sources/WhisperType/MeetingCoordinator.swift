import AVFoundation
import Foundation
import NaturalLanguage

/// The narrow surface `MeetingCoordinator` needs from a recogniser. Exists so
/// tests can hand the coordinator a fake that never loads Parakeet or Whisper.
/// `WhisperEngine` already has exactly this method, so it conforms for free.
protocol MeetingTranscribing {
    func prepareForLiveMeeting() async
    func transcribeMeetingPhrase(audioURL: URL, language: String?) async throws -> String
    func transcribeMeeting(audioURL: URL) async throws -> String
    /// The same call with the language pinned - the live lane's lock
    /// (`LiveLanguageLock`). Nil means the engine's own guess.
    func transcribeMeeting(audioURL: URL, language: String?) async throws -> String
}

extension WhisperEngine: MeetingTranscribing {}

/// The narrow surface `MeetingCoordinator` needs from a summariser: one
/// prompt in, one answer out. Exists so tests can hand the coordinator (or
/// `regenerateSummary`) a fake that never talks to a local model, mirroring
/// `MeetingTranscribing` above for the same reason. `TextCorrector` already
/// has exactly this method, so it conforms for free.
protocol MeetingSummarizing {
    func ask(_ prompt: String, timeout: TimeInterval) async throws -> String
}

extension TextCorrector: MeetingSummarizing {}

/// The narrow surface the coordinator needs to clean up a recognised line:
/// the glossary and the correction ladder, the very ones dictation runs.
///
/// It exists because meetings did not have them. A dictated sentence went
/// Parakeet -> `TextCorrector.correct` -> glossary -> model -> paste, and a
/// meeting line went Parakeet -> trim -> disk. Same recogniser, same voice,
/// same room, and visibly worse text - which is exactly what the owner said
/// on reading the first real call back: "we speak the same way I dictate,
/// and it hears it many times worse". `TextCorrector` already has this
/// method, so it conforms for free, the same way it already does for
/// `MeetingSummarizing`.
protocol MeetingTextPolishing {
    func correct(_ text: String, language: String?) async -> String
}

extension TextCorrector: MeetingTextPolishing {}

struct MeetingRecoveryFinalizationResult: Sendable {
    let meetingID: String
    let accepted: Bool
    let error: String?
}

/// Bridges `MeetingTranscribing` (the coordinator's own recogniser
/// protocol, one `transcribeMeeting(audioURL:)` method) to
/// `LivePartialRecognizing` (the one `transcribePartial(audioURL:)` method
/// `LiveTranscript` needs) - the same underlying call for both, since a
/// streamed window and a chunk are transcribed the same way. This is
/// exactly the "the shapes happen to match, so `WhisperEngine` conforms to
/// both for free if it is ever wired in for real" `LiveTranscript.swift`'s
/// own doc comment already anticipated; the bridge lives here, in the
/// wiring, with preparation and recognition using the same local engine.
///
/// Not `private`: `MeetingCoordinatorLiveWiringTests` constructs one
/// directly to prove the forwarding itself, independent of whether a real
/// meeting ever produces a streamed partial to observe it through - the
/// same reason `MeetingTranscribing`/`MeetingSummarizing` above are not
/// `private` either.
struct LiveTranscribingBridge: LivePartialRecognizing {
    let engine: MeetingTranscribing
    var phraseEndEnabled = false
    func prepareForLiveMeeting() async {
        if phraseEndEnabled { await engine.prepareForLiveMeeting() }
    }
    func transcribePartial(audioURL: URL, language: String?) async throws -> String {
        if phraseEndEnabled {
            return try await engine.transcribeMeetingPhrase(audioURL: audioURL, language: language)
        }
        return try await engine.transcribeMeeting(audioURL: audioURL, language: language)
    }
}

/// Engines that cannot pin a language (test stubs, the summariser-only
/// fakes) answer the pinned call with the plain one.
extension MeetingTranscribing {
    func prepareForLiveMeeting() async {}
    func transcribeMeetingPhrase(audioURL: URL, language: String?) async throws -> String {
        try await transcribeMeeting(audioURL: audioURL, language: language)
    }
    func transcribeMeeting(audioURL: URL, language: String?) async throws -> String {
        try await transcribeMeeting(audioURL: audioURL)
    }
}

private actor MeetingOperationRace {
    private var claimed = false

    func claim() -> Bool {
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

private enum MeetingBoundedResult<Value> {
    case success(Value)
    case failure(Error)
    case timedOut
}

@MainActor
final class MeetingCoordinator {
    private let store: MeetingStore
    private let recorder: MeetingRecorder
    private let engine: MeetingTranscribing
    private let corrector: MeetingSummarizing
    /// Applied to every recognised line before it is written. See
    /// `MeetingTextPolishing`.
    private let polisher: MeetingTextPolishing?
    private var pending: [(MeetingSession, MeetingChunk, URL)] = []
    private var transcribing = false
    private var stoppingSession: MeetingSession?
    private var retrySession: MeetingSession?
    private var finalizationInFlight = false
    private var finalizationGeneration = 0
    private var activeOperationIDs: Set<UUID> = []
    private var completedOperationIDs: Set<UUID> = []
    private var timedOutOperationIDs: Set<UUID> = []
    private var transcriptionOperationID: UUID?
    private var finalizationError: String?
    private var finalizationMeetingID: String?
    private var terminalCallbackGeneration: Int?
    private var terminalOutcomeGeneration: Int?
    private var recoveryWaiter: CheckedContinuation<MeetingRecoveryFinalizationResult, Never>?
    private let diarizer: MeetingDiarizing
    private let recognitionTimeout: TimeInterval
    private let diarizationTimeout: TimeInterval
    private let summaryTimeout: TimeInterval
    /// The live lane: produces partial, in-progress segments while a
    /// meeting is still running, riding `MeetingRecorder.liveAudioSink`.
    /// See `beginLiveStreaming()`/`stop()` for where it is started and
    /// ended, and `LiveTranscript.swift`'s own doc comment for why partials
    /// it emits can never reach `store` - nothing here changes that; this
    /// coordinator never calls anything but `beginStreaming`/`stop` on it.
    private let liveTranscript: LiveTranscript
    private let phraseEndTranscript: PhraseEndLiveTranscript
    private let phraseEndEnabled: @Sendable () -> Bool

    var onStateChange: (() -> Void)?
    /// Fires once when a finalization generation reaches a terminal state.
    /// The error is nil only after verified segment and summary persistence.
    var onFinalizationFinished: ((String, String?) -> Void)?
    /// Called once a meeting's transcript and summary are on disk, so the
    /// knowledge layer can read them. Async on purpose: it makes a model call.
    var onMeetingIngestible: ((String) async -> Void)?
    /// Every partial segment the live lane produces while a meeting is
    /// still running - same shape as `onStateChange`/`onMeetingIngestible`
    /// above, a plain closure a caller (a live view) attaches to. Never
    /// carries a final (`isPartial == false`) segment: those only ever
    /// reach a caller through the stored transcript, once the meeting is
    /// over, the same as before this property existed.
    var onLivePartial: ((MeetingSegment) -> Void)?
    /// The flag is true only after the experimental phrase gate; legacy inputs remain false.
    var onCompletedPhrase: ((MeetingSegment, Bool) -> Void)?
    var isRecording: Bool { recorder.isRecording }
    /// True until the finalization task and every late operation it fenced have
    /// actually terminated. A timeout never makes the engine look reusable.
    var isFinalizing: Bool {
        finalizationInFlight || (stoppingSession != nil && (
            terminalOutcomeGeneration != finalizationGeneration || transcribing ||
            !pending.isEmpty || !activeOperationIDs.isEmpty
        ))
    }
    private(set) var lastError: String?
    var canRetryFinalization: Bool {
        retrySession != nil && !isRecording && !isFinalizing && !transcribing && pending.isEmpty
    }

    /// When the running meeting actually began, taken from the session the
    /// recorder is writing rather than from a second copy kept beside it. A
    /// caller that keeps its own start date has a value that goes missing the
    /// moment the app is relaunched mid-meeting, and then shows a clock frozen
    /// at zero while recording plainly continues. There is one start time and
    /// it is the session's.
    var startedAt: Date? { recorder.session?.startedAt }
    var rootDirectory: URL { store.rootDirectory }

    init(
        engine: MeetingTranscribing,
        corrector: MeetingSummarizing,
        store: MeetingStore = MeetingStore(),
        diarizer: MeetingDiarizing = MeetingDiarizer(),
        polisher: MeetingTextPolishing? = nil,
        recognitionTimeout: TimeInterval = 60,
        diarizationTimeout: TimeInterval = 120,
        summaryTimeout: TimeInterval = 240,
        phraseEndEnabled: @escaping @Sendable () -> Bool = { MeetingPhraseEndSettings.enabled() }
    ) {
        self.engine = engine
        self.phraseEndEnabled = phraseEndEnabled
        self.corrector = corrector
        self.store = store
        self.diarizer = diarizer
        self.recognitionTimeout = max(0.01, recognitionTimeout)
        self.diarizationTimeout = max(0.01, diarizationTimeout)
        self.summaryTimeout = max(0.01, summaryTimeout)
        // `corrector` is almost always the same `TextCorrector`, which
        // conforms to both protocols - but the two roles are named separately
        // because they are separate: one summarises a whole meeting, the other
        // cleans up a single line, and a test may want one without the other.
        self.polisher = polisher ?? (corrector as? MeetingTextPolishing)
        recorder = MeetingRecorder(store: store)
        liveTranscript = LiveTranscript(recognizer: LiveTranscribingBridge(engine: engine))
        phraseEndTranscript = PhraseEndLiveTranscript(recognizer: LiveTranscribingBridge(engine: engine, phraseEndEnabled: true),
                                        semanticVerifierFactory: { ConfiguredLivePhraseSemanticVerifier() })
        recorder.onChunkFinished = { [weak self] session, chunk, url in
            self?.enqueue(session: session, chunk: chunk, url: url)
        }
        // Capture can stop without anyone asking it to - see
        // `MeetingRecorder.rotateChunk`. When it does, everything showing a
        // meeting in progress has to stop showing one, immediately. The
        // chunks already written stay on disk and the session is still
        // finishable; what must not happen is the app going on claiming to
        // record while nothing is being written.
        recorder.onCaptureStopped = { [weak self] session, reason in
            self?.handleCaptureStopped(session: session, reason: reason)
        }
    }

    @discardableResult
    func start() -> Bool {
        guard stoppingSession == nil, !isFinalizing else {
            lastError = "A meeting is still finishing; retry or wait for it to settle."
            onStateChange?()
            return false
        }
        lastError = nil
        let started = recorder.start()
        if started {
            beginLiveStreaming()
            onStateChange?()
        }
        return started
    }

    func stop() {
        guard let session = recorder.stop() else { return }
        beginFinalization(session: session)
        // Ends the live lane the same instant the chunk-based recording
        // does - nothing about the final pass below waits on this, since
        // `finishIfReady()` never talks to `liveTranscript` at all.
        Task { [weak self] in
            await self?.liveTranscript.stop()
            await self?.phraseEndTranscript.stop()
        }
        onStateChange?()
        finishIfReady()
    }

    /// Feeds chunks `MeetingRecovery` found and repaired through the exact
    /// same pipeline a chunk finishing live already goes through on
    /// `onChunkFinished`: transcribe each one via `enqueue`, then - once
    /// the queue drains - run the very same `finishIfReady()` dialogue-
    /// and-summary pass any other meeting's `stop()` runs. Never a second
    /// copy of that logic (see `MeetingRecovery.swift`'s own doc comment
    /// for the crash this answers: 4 September 2026, 12 of 28 meetings on
    /// this machine held no segments at all because that pass never got a
    /// chance to run).
    ///
    /// `chunks` must be only the chunks just recovered for `session`, never
    /// every chunk the manifest now has for it - a chunk transcribed
    /// earlier in a normal run already has its line in `transcript.jsonl`,
    /// and `finishIfReady()` reads that file whole regardless of when each
    /// line was written, so re-enqueuing it here would transcribe it a
    /// second time for nothing.
    ///
    /// Meant to be called once at launch, before any meeting has started
    /// this run - nothing here touches `recorder` or the session it may or
    /// may not currently be recording; `pending`/`transcribing`/
    /// `stoppingSession` are this coordinator's own queue, independent of
    /// that.
    @discardableResult
    func finalizeRecovered(session: MeetingSession, chunks: [MeetingChunk]) -> Bool {
        guard !isRecording, !isFinalizing, !transcribing, pending.isEmpty else {
            return reject("A meeting is already being recorded or finalized.")
        }
        if let stoppingSession, stoppingSession.id != session.id {
            return reject("Another meeting is waiting for finalization.")
        }
        stoppingSession = session
        if retrySession?.id == session.id { retrySession = nil }
        finalizationError = nil
        finalizationMeetingID = session.id
        terminalCallbackGeneration = nil
        terminalOutcomeGeneration = nil
        lastError = nil
        guard !chunks.isEmpty else {
            finishIfReady()
            return true
        }
        let directory = store.directory(for: session)
        for chunk in chunks.sorted(by: { $0.index < $1.index }) {
            enqueue(session: session, chunk: chunk, url: directory.appendingPathComponent(chunk.fileName))
        }
        return true
    }

    /// Starts one recovered meeting and waits for its verified terminal result.
    /// A rejected request is returned immediately; recovered files remain on
    /// disk so the caller can log it as deferred and continue.
    func finalizeRecoveredAndWait(
        session: MeetingSession,
        chunks: [MeetingChunk]
    ) async -> MeetingRecoveryFinalizationResult {
        await withCheckedContinuation { continuation in
            guard finalizeRecovered(session: session, chunks: chunks) else {
                continuation.resume(returning: MeetingRecoveryFinalizationResult(
                    meetingID: session.id,
                    accepted: false,
                    error: lastError ?? "recovery was deferred"
                ))
                return
            }
            recoveryWaiter = continuation
            notifyFinalizationFinishedIfTerminal()
        }
    }

    /// Reprocesses one stored meeting through the same idempotent finalization
    /// owner. The request is refused while capture or another finalization is
    /// active, so a late result cannot overwrite a newer run.
    @discardableResult
    func reprocess(meetingID: String) -> Bool {
        guard !isRecording, !isFinalizing, !transcribing, pending.isEmpty else {
            return reject("Cannot reprocess while a meeting is active or finishing.")
        }
        if let stoppingSession, stoppingSession.id != meetingID {
            return reject("Another meeting is waiting for finalization.")
        }
        guard let session = store.session(forMeetingID: meetingID) else {
            return reject("Meeting \(meetingID) was not found.")
        }
        let chunks = store.chunks(session: session).filter { !$0.isOpenPlaceholder }
        guard !chunks.isEmpty else {
            return reject("Meeting \(meetingID) has no closed audio chunks.")
        }
        stoppingSession = session
        if retrySession?.id == session.id { retrySession = nil }
        finalizationError = nil
        finalizationMeetingID = session.id
        terminalCallbackGeneration = nil
        terminalOutcomeGeneration = nil
        lastError = nil
        let directory = store.directory(for: session)
        for chunk in chunks {
            enqueue(session: session, chunk: chunk, url: directory.appendingPathComponent(chunk.fileName))
        }
        finishIfReady()
        return true
    }

    @discardableResult
    func retryFinalization() -> Bool {
        guard let session = retrySession else {
            return reject("There is no failed meeting to retry.")
        }
        return reprocess(meetingID: session.id)
    }

    private func reject(_ message: String) -> Bool {
        lastError = message
        onStateChange?()
        return false
    }

    private func beginFinalization(session: MeetingSession) {
        guard stoppingSession == nil || stoppingSession?.id == session.id else {
            _ = reject("Another meeting is waiting for finalization.")
            return
        }
        stoppingSession = session
        finalizationError = nil
        finalizationMeetingID = session.id
        terminalCallbackGeneration = nil
        terminalOutcomeGeneration = nil
        lastError = nil
    }

    func handleCaptureStopped(session: MeetingSession, reason: String) {
        DebugLogger.shared.log("meeting capture stopped: \(reason)", source: "Meeting")
        let endedSession = (try? store.finish(session: session)) ?? session
        beginFinalization(session: endedSession)
        finishIfReady()
        onStateChange?()
    }

    /// Starts the live lane alongside the chunk-based recording `start()`
    /// just began: points `LiveTranscript` at the session and
    /// `LiveAudioSink` `recorder` is now feeding, and forwards whatever it
    /// emits to `onLivePartial`. This is the "application-layer wiring"
    /// `LiveTranscript.beginStreaming`'s own doc comment says is outside
    /// that file's scope - it lives here instead.
    ///
    /// The two `await`s run inside one `Task`, in order, so the partial
    /// handler is always registered before streaming can produce anything
    /// - two separate `Task`s racing to reach the same actor would not
    /// give that guarantee.
    private func beginLiveStreaming() {
        guard let session = recorder.session else { return }
        let sink = recorder.liveAudioSink
        let usePhraseEnd = phraseEndEnabled()
        Task { [weak self] in
            guard let self else { return }
            await self.liveTranscript.stop()
            await self.phraseEndTranscript.stop()
            guard self.recorder.isRecording, self.recorder.session?.id == session.id else { return }
            let preview: (MeetingSegment) -> Void = { [weak self] segment in
                Task { @MainActor in
                    guard let self, self.recorder.isRecording,
                          self.recorder.session?.id == segment.meetingID else { return }
                    self.onLivePartial?(segment)
                }
            }
            let automatic: (MeetingSegment) -> Void = { [weak self] segment in
                Task { @MainActor in
                    guard let self, self.recorder.isRecording,
                          self.recorder.session?.id == segment.meetingID else { return }
                    self.onCompletedPhrase?(segment, usePhraseEnd)
                }
            }
            if usePhraseEnd {
                await self.phraseEndTranscript.setOnPartial(preview)
                await self.phraseEndTranscript.setOnCompletedPhrase(automatic)
                guard self.recorder.isRecording, self.recorder.session?.id == session.id else { return }
                await self.phraseEndTranscript.beginStreaming(session: session, sink: sink)
            } else {
                // Beta's live partials retain their original automatic consumers.
                await self.liveTranscript.setOnPartial { segment in
                    preview(segment)
                    automatic(segment)
                }
                guard self.recorder.isRecording, self.recorder.session?.id == session.id else { return }
                await self.liveTranscript.beginStreaming(session: session, sink: sink)
            }
        }
    }

    private func enqueue(session: MeetingSession, chunk: MeetingChunk, url: URL) {
        if let stoppingSession, stoppingSession.id != session.id { return }
        pending.append((session, chunk, url))
        processNext()
    }

    private func processNext() {
        guard !transcribing, !pending.isEmpty else { return }
        let item = pending.removeFirst()
        transcribing = true
        let operationID = beginOperation()
        transcriptionOperationID = operationID
        Task { [weak self] in
            guard let self else { return }
            let result = await self.runTracked(operationID: operationID, timeout: self.recognitionTimeout) {
                try await self.engine.transcribeMeeting(audioURL: item.2)
            }
            await MainActor.run {
                self.finishTranscription(operationID: operationID, item: item, result: result)
            }
        }
    }

    private func finishIfReady() {
        guard let session = stoppingSession, !transcribing, pending.isEmpty, !finalizationInFlight else { return }
        if let finalizationError {
            failFinalization(finalizationError, generation: finalizationGeneration)
            return
        }
        finalizationInFlight = true
        finalizationGeneration += 1
        let generation = finalizationGeneration
        Task { [weak self] in
            await self?.finalize(session: session, generation: generation)
        }
    }

    private func beginOperation() -> UUID {
        let id = UUID()
        activeOperationIDs.insert(id)
        return id
    }

    private func runTracked<Value>(
        operationID: UUID,
        timeout: TimeInterval,
        operation: @escaping () async throws -> Value
    ) async -> MeetingBoundedResult<Value> {
        await withCheckedContinuation { continuation in
            let race = MeetingOperationRace()
            let operationTask = Task { @MainActor [weak self] in
                do {
                    let value = try await operation()
                    self?.operationFinished(operationID)
                    if await race.claim() {
                        continuation.resume(returning: .success(value))
                    }
                } catch {
                    self?.operationFinished(operationID)
                    if await race.claim() {
                        continuation.resume(returning: .failure(error))
                    }
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard await race.claim() else { return }
                operationTask.cancel()
                continuation.resume(returning: .timedOut)
            }
        }
    }

    private func operationFinished(_ operationID: UUID) {
        guard activeOperationIDs.remove(operationID) != nil else { return }
        completedOperationIDs.insert(operationID)
        if transcriptionOperationID != operationID {
            completedOperationIDs.remove(operationID)
        }
        if timedOutOperationIDs.contains(operationID) {
            timedOutOperationIDs.remove(operationID)
            completedOperationIDs.remove(operationID)
            if transcriptionOperationID == operationID {
                releaseTranscription(operationID)
            }
        }
        if !finalizationInFlight, stoppingSession != nil, activeOperationIDs.isEmpty {
            notifyFinalizationFinishedIfTerminal()
            onStateChange?()
        }
    }

    private func finishTranscription(
        operationID: UUID,
        item: (MeetingSession, MeetingChunk, URL),
        result: MeetingBoundedResult<String>
    ) {
        guard transcriptionOperationID == operationID else { return }
        switch result {
        case let .success(text):
            if !text.isEmpty {
                do {
                    try store.appendTranscript(
                        MeetingTranscript(
                            chunkIndex: item.1.index,
                            startedAt: item.1.startedAt,
                            endedAt: item.1.endedAt,
                            text: text
                        ),
                        session: item.0
                    )
                } catch {
                    setPipelineError("meeting transcript write failed: \(error.localizedDescription)")
                }
            }
            releaseTranscription(operationID)
        case let .failure(error):
            DebugLogger.shared.log(
                "meeting chunk transcription failed: \(error.localizedDescription)", source: "Meeting"
            )
            releaseTranscription(operationID)
        case .timedOut:
            timedOutOperationIDs.insert(operationID)
            let message = "meeting chunk transcription timed out after \(Int(recognitionTimeout))s"
            lastError = message
            if stoppingSession?.id == item.0.id { setPipelineError(message) }
            if completedOperationIDs.remove(operationID) != nil {
                timedOutOperationIDs.remove(operationID)
                releaseTranscription(operationID)
            }
        }
    }

    private func releaseTranscription(_ operationID: UUID) {
        guard transcriptionOperationID == operationID else { return }
        transcriptionOperationID = nil
        transcribing = false
        activeOperationIDs.remove(operationID)
        completedOperationIDs.remove(operationID)
        timedOutOperationIDs.remove(operationID)
        processNext()
        finishIfReady()
    }

    private func setPipelineError(_ message: String) {
        finalizationError = message
        lastError = message
    }

    private func failFinalization(_ message: String, generation: Int) {
        guard generation == finalizationGeneration else { return }
        finalizationError = message
        lastError = message
        finalizationInFlight = false
        terminalOutcomeGeneration = generation
        retainFailedSessionForRetryIfTerminal()
        notifyFinalizationFinishedIfTerminal()
        onStateChange?()
    }

    private func succeedFinalization(session: MeetingSession, generation: Int) {
        guard generation == finalizationGeneration else { return }
        finalizationError = nil
        lastError = nil
        finalizationInFlight = false
        if activeOperationIDs.isEmpty {
            stoppingSession = nil
        }
        if retrySession?.id == session.id { retrySession = nil }
        terminalOutcomeGeneration = generation
        notifyFinalizationFinishedIfTerminal()
        onStateChange?()
    }

    private func notifyFinalizationFinishedIfTerminal() {
        retainFailedSessionForRetryIfTerminal()
        guard !finalizationInFlight,
              activeOperationIDs.isEmpty,
              let meetingID = finalizationMeetingID,
              terminalOutcomeGeneration == finalizationGeneration,
              terminalCallbackGeneration != finalizationGeneration
        else { return }
        terminalCallbackGeneration = finalizationGeneration
        let result = MeetingRecoveryFinalizationResult(
            meetingID: meetingID,
            accepted: true,
            error: finalizationError
        )
        onFinalizationFinished?(meetingID, finalizationError)
        recoveryWaiter?.resume(returning: result)
        recoveryWaiter = nil
    }

    private func retainFailedSessionForRetryIfTerminal() {
        guard !finalizationInFlight,
              activeOperationIDs.isEmpty,
              !transcribing, pending.isEmpty,
              terminalOutcomeGeneration == finalizationGeneration,
              finalizationError != nil,
              let stoppingSession
        else { return }
        retrySession = stoppingSession
        self.stoppingSession = nil
    }

    private func finalize(session: MeetingSession, generation: Int) async {
        guard generation == finalizationGeneration else { return }
        let chunkTranscripts = store.transcripts(session: session)
        let chunkFlat = chunkTranscripts
            .map { "[\($0.startedAt.formatted(date: .omitted, time: .shortened))] \($0.text)" }
            .joined(separator: "\n")
        let chunks = store.chunks(session: session)

        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("aed-meeting-\(session.id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let systemOperation = beginOperation()
        let systemResult = await runTracked(operationID: systemOperation, timeout: diarizationTimeout) {
            await self.buildSystemSegments(
                chunks: chunks,
                meetingID: session.id,
                sessionStartedAt: session.startedAt,
                workspace: workspace
            )
        }
        let system: SystemLaneResult?
        switch systemResult {
        case let .success(value): system = value
        case let .failure(error):
            failFinalization("system lane finalization failed: \(error.localizedDescription)", generation: generation)
            return
        case .timedOut:
            failFinalization("system lane finalization timed out", generation: generation)
            return
        }

        let micOperation = beginOperation()
        let micLaneTimeout = recognitionTimeout * Double(max(1, chunks.count))
        let micResult = await runTracked(operationID: micOperation, timeout: micLaneTimeout) {
            await self.buildMicSegments(
                chunks: chunks,
                meetingID: session.id,
                sessionStartedAt: session.startedAt,
                echoAgainst: system?.segments ?? [],
                workspace: workspace
            )
        }
        let micSegments: [MeetingSegment]
        switch micResult {
        case let .success(value): micSegments = value
        case let .failure(error):
            failFinalization("microphone lane finalization failed: \(error.localizedDescription)", generation: generation)
            return
        case .timedOut:
            failFinalization("microphone lane finalization timed out", generation: generation)
            return
        }

        let systemSegments = system?.segments ?? []
        let finalSegments = micSegments + systemSegments
        guard !finalSegments.isEmpty else {
            let report = store.readSegmentsReport(for: session.id)
            guard !report.isCorrupt else {
                failFinalization("stored segment transcript is corrupt; no success was recorded", generation: generation)
                return
            }
            if chunkFlat.isEmpty {
                do {
                    try writeVerifiedSummary("No speech was transcribed.", session: session)
                    succeedFinalization(session: session, generation: generation)
                } catch {
                    failFinalization("summary write failed: \(error.localizedDescription)", generation: generation)
                }
            } else {
                failFinalization("final transcript was empty; the meeting was not marked successful", generation: generation)
            }
            return
        }
        let persistedSegments: [MeetingSegment]
        do {
            try store.replaceSegments(finalSegments, for: session.id)
            persistedSegments = try verifiedPersistedTranscript(
                for: session.id,
                expectedIDs: Set(finalSegments.map(\.segmentID))
            )
        } catch {
            failFinalization("segment persistence failed: \(error.localizedDescription)", generation: generation)
            return
        }

        if let system {
            registerSpeakers(
                turns: system.turns,
                order: system.order,
                sessionURL: system.joinedURL,
                startedAt: session.startedAt,
                meetingID: session.id
            )
        }

        let dialogue = Self.dialogue(forStoredSegments: persistedSegments, startedAt: session.startedAt)
        let persistedFlat = persistedSegments
            .map { "[\(Self.clock(offset: Double($0.startMs) / 1000, from: session.startedAt))] \($0.displayText)" }
            .joined(separator: "\n")
        let body = dialogue?.text ?? persistedFlat
        let speakerCount = dialogue?.speakerCount ?? 1
        let summaryPrompt = Self.summaryPrompt(
            body: body,
            speakerCount: speakerCount,
            language: LanguageProfile.detect(body)
        )
        let summaryOperation = beginOperation()
        let summaryResult = await runTracked(operationID: summaryOperation, timeout: summaryTimeout) {
            try await self.corrector.ask(summaryPrompt, timeout: self.summaryTimeout)
        }
        let analysis: String
        switch summaryResult {
        case let .success(value): analysis = value
        case let .failure(error):
            DebugLogger.shared.log("meeting summary model failed: \(error.localizedDescription)", source: "Meeting")
            failFinalization("meeting summary model failed: \(error.localizedDescription)", generation: generation)
            return
        case .timedOut:
            failFinalization("meeting summary model timed out", generation: generation)
            return
        }

        var summary = "\(analysis)\n"
        if let dialogue {
            summary += "\nDialogue\n\n\(dialogue.text)\n"
            summary += "\nRaw transcript\n\n\(persistedFlat)\n"
        } else {
            summary += "\nTranscript\n\n\(persistedFlat)\n"
        }
        do {
            try writeVerifiedSummary(summary, session: session)
        } catch {
            failFinalization("summary write failed: \(error.localizedDescription)", generation: generation)
            return
        }

        succeedFinalization(session: session, generation: generation)
        Task { @MainActor [weak self] in
            await self?.onMeetingIngestible?(session.id)
        }
    }

    private func writeVerifiedSummary(_ text: String, session: MeetingSession) throws {
        let url = try store.writeSummary(text, session: session)
        guard try String(contentsOf: url, encoding: .utf8) == text else {
            throw MeetingStoreError.segmentWriteReadBackFailed(
                meetingID: session.id,
                reason: "summary read-back did not match"
            )
        }
    }

    private func verifiedPersistedTranscript(
        for meetingID: String,
        expectedIDs: Set<String>
    ) throws -> [MeetingSegment] {
        let report = store.readSegmentsReport(for: meetingID)
        let ids = report.segments.map(\.segmentID)
        guard !report.isCorrupt,
              ids.count == Set(ids).count,
              expectedIDs.isSubset(of: Set(ids))
        else {
            throw MeetingStoreError.segmentWriteReadBackFailed(
                meetingID: meetingID,
                reason: "segment read-back was incomplete or corrupt"
            )
        }
        return report.segments.sorted {
            ($0.startMs, $0.speakerID, $0.segmentID) < ($1.startMs, $1.speakerID, $1.segmentID)
        }
    }

    /// Regenerates a meeting's summary from its stored segments alone - no
    /// audio, no recogniser, only the transcript already on disk and
    /// whatever summariser is handed in. A summary is a derived view of the
    /// transcript, not a thing a meeting produces exactly once: if it is
    /// lost, or a better model comes along, it can be written again from
    /// `MeetingStore.transcript(for:)` without ever touching the recording.
    ///
    /// `summarizer` defaults to the coordinator's own `corrector`, and can be
    /// overridden per call so tests never need to reach a real model.
    ///
    /// Returns `nil`, and leaves any existing `summary.md` on disk exactly as
    /// it is, when the meeting has no manifest or no stored segments at all
    /// - which is exactly what a meeting recorded before segments existed
    /// looks like.
    @discardableResult
    func regenerateSummary(
        forMeetingID meetingID: String,
        using summarizer: MeetingSummarizing? = nil
    ) async -> String? {
        guard let session = store.session(forMeetingID: meetingID) else { return nil }
        let segments = store.transcript(for: meetingID)
        guard !segments.isEmpty else { return nil }

        let dialogue = Self.dialogue(forStoredSegments: segments, startedAt: session.startedAt)
        let flat = segments
            .map { "[\(Self.clock(offset: Double($0.startMs) / 1000, from: session.startedAt))] \($0.displayText)" }
            .joined(separator: "\n")
        let body = dialogue?.text ?? flat
        let speakerCount = dialogue?.speakerCount ?? 1

        let engine = summarizer ?? corrector
        let analysis = (try? await engine.ask(
            Self.summaryPrompt(
                    body: body,
                    speakerCount: speakerCount,
                    language: LanguageProfile.detect(body)
                ),
            timeout: 240
        )) ?? "Local model unavailable."

        // Plain text out, same as the model was asked for. Hash marks in the
        // wrapper would make a mockery of asking the model to drop them.
        var summary = "\(analysis)\n"
        if let dialogue {
            summary += "\nDialogue\n\n\(dialogue.text)\n"
            summary += "\nRaw transcript\n\n\(flat)\n"
        } else {
            summary += "\nTranscript\n\n\(flat)\n"
        }
        _ = try? store.writeSummary(summary, session: session)
        return summary
    }

    /// Interleaves the two lanes into the single readable transcript. Sorted by
    /// meeting-relative start, which is the reason both lanes were made to
    /// carry the same clock in the first place.
    static func dialogue(
        micSegments: [MeetingSegment],
        systemSegments: [MeetingSegment],
        speakerCount: Int,
        startedAt: Date
    ) -> Dialogue? {
        let merged = (micSegments + systemSegments)
            .filter { !$0.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { ($0.startMs, $0.speakerID) < ($1.startMs, $1.speakerID) }
        guard !merged.isEmpty else { return nil }
        let lines = merged.map { segment in
            "[\(Self.clock(offset: Double(segment.startMs) / 1000, from: startedAt))] "
                + "\(segment.speakerID): \(segment.displayText)"
        }
        return Dialogue(text: lines.joined(separator: "\n"), speakerCount: max(1, speakerCount))
    }

    struct Dialogue {
        let text: String
        let speakerCount: Int
    }

    /// Rebuilds the dialogue text purely from what is already on disk: no
    /// audio, no recogniser, no diarizer - just the segments
    /// `MeetingStore.transcript(for:)` reads back and the meeting's own
    /// `startedAt`. This is what makes the stored segment timeline the
    /// transcript's actual source of truth rather than a by-product of the
    /// live run that produced it: the same text a live meeting writes into
    /// its summary can always be reproduced later from the segments alone.
    ///
    /// `speakerCount` is derived from the segments themselves - every
    /// distinct system-lane `speakerID` plus one for the mic lane if it has
    /// anything - since there is no live diarizer turn list to consult once
    /// the meeting is over.
    static func dialogue(forStoredSegments segments: [MeetingSegment], startedAt: Date) -> Dialogue? {
        let micSegments = segments.filter { $0.lane == .mic }
        let systemSegments = segments.filter { $0.lane == .system }
        let speakerCount = Set(systemSegments.map(\.speakerID)).count + (micSegments.isEmpty ? 0 : 1)
        return dialogue(
            micSegments: micSegments,
            systemSegments: systemSegments,
            speakerCount: speakerCount,
            startedAt: startedAt
        )
    }

    /// The result of processing the system lane: the segments to write, and
    /// everything `registerSpeakers` needs to file the voices it just heard
    /// away for next time.
    struct SystemLaneResult {
        let segments: [MeetingSegment]
        let turns: [MeetingDiarizer.Turn]
        let order: [String]
        let joinedURL: URL
    }

    /// One recognised line, cleaned the way a dictated one is.
    ///
    /// Trims, then runs the glossary and the correction ladder if a polisher
    /// was wired in. Falls back to the trimmed text on anything unexpected,
    /// including a polisher that hands back nothing - a meeting that loses a
    /// line to a cleanup step is worse than a meeting with a rough line in it.
    private func polish(_ text: String) async -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let polisher else { return trimmed }
        let polished = await polisher
            .correct(trimmed, language: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return polished.isEmpty ? trimmed : polished
    }

    /// The microphone lane is the user, by definition. Every mic chunk is
    /// transcribed exactly as it was recorded and stamped `speakerID = "You"`
    /// - there is no one else it could be, so there is no question to answer
    /// and nothing here ever calls `diarizer`. That does not mean every mic
    /// chunk is *sent*: on a speakerphone call the guest's own sentence
    /// leaks out of the speakers and back into this Mac's microphone, and
    /// without a check it lands here labelled "You" too - see
    /// `Self.isTextEcho`/`Self.audioEchoCorrelates` and HANDOFF.md D-3/D-13.
    /// Neither check diarizes this lane or looks at the two lanes' audio
    /// together - see CLAUDE.md, "The two lanes are never mixed" - each
    /// runs on its own lane's audio and only compares already-produced
    /// text or independent correlation numbers.
    ///
    /// `echoAgainst` is the system lane's own segments for this meeting,
    /// already built by the caller (`finishIfReady` builds the system lane
    /// first for exactly this reason). Empty by default so every existing
    /// caller - and every mic-only meeting - is unaffected.
    func buildMicSegments(
        chunks: [MeetingChunk],
        meetingID: String,
        sessionStartedAt: Date,
        echoAgainst systemSegments: [MeetingSegment] = [],
        workspace: URL? = nil
    ) async -> [MeetingSegment] {
        let meetingDirectory = store.directory(forMeetingID: meetingID)
        let orderedChunks = chunks.sorted(by: { $0.index < $1.index })
        var loudnessPlan: MeetingAudio.LoudnessPlan?
        if let workspace,
           let joined = try? MeetingAudio.joinChunks(
                orderedChunks.map { meetingDirectory.appendingPathComponent($0.fileName) },
                into: workspace.appendingPathComponent("mic-session-raw.wav")
           ),
           let plan = try? MeetingAudio.loudnessPlan(for: joined)
        {
            loudnessPlan = plan
            DebugLogger.shared.log(
                String(
                    format: "meeting mic loudness: %.1f LUFS, gain %.1f dB, output peak %.1f dBFS",
                    plan.measuredLUFS, plan.gainDB, plan.outputPeakDB
                ),
                source: "Meeting"
            )
        }
        var segments: [MeetingSegment] = []
        var ordinal = 0
        var echoDropped = 0
        for chunk in orderedChunks {
            let url = meetingDirectory.appendingPathComponent(chunk.fileName)
            var recognitionURL = url
            if let workspace, let loudnessPlan, !WhisperEngine.isAudioSilent(url: url) {
                let normalized = workspace.appendingPathComponent("mic-normalized-\(chunk.index).wav")
                do {
                    try MeetingAudio.writeApplyingGain(url, gainDB: loudnessPlan.gainDB, to: normalized)
                    recognitionURL = normalized
                } catch {
                    DebugLogger.shared.log(
                        "meeting mic loudness fallback for chunk \(chunk.index): \(error)",
                        source: "Meeting"
                    )
                }
            }

            guard let text = try? await engine.transcribeMeeting(audioURL: recognitionURL) else { continue }
            let trimmed = await polish(text)
            guard !trimmed.isEmpty else { continue }

            let startMs = Self.milliseconds(from: sessionStartedAt, to: chunk.startedAt)
            let endMs = Self.milliseconds(from: sessionStartedAt, to: chunk.endedAt)

            if Self.isTextEcho(
                micText: trimmed, micStartMs: startMs, micEndMs: endMs, systemSegments: systemSegments
            ) {
                echoDropped += 1
                continue
            }
            if let systemFileName = chunk.systemFileName {
                let systemURL = meetingDirectory.appendingPathComponent(systemFileName)
                if Self.audioEchoCorrelates(micURL: url, systemURL: systemURL) {
                    echoDropped += 1
                    continue
                }
            }

            segments.append(
                MeetingSegment(
                    segmentID: MeetingSegment.id(meetingID: meetingID, lane: .mic, ordinal: ordinal),
                    meetingID: meetingID,
                    speakerID: "You",
                    profileID: nil,
                    startMs: startMs,
                    endMs: endMs,
                    text: trimmed,
                    textEdited: nil,
                    language: Self.detectedLanguage(for: trimmed),
                    sttConfidence: nil,
                    diarizationConfidence: nil,
                    isPartial: false,
                    lane: .mic,
                    chunkIndex: chunk.index
                )
            )
            ordinal += 1
        }
        if echoDropped > 0 {
            DebugLogger.shared.log(
                "meeting mic lane: dropped \(echoDropped) echoed line(s)", source: "Meeting"
            )
        }
        return segments
    }

    /// How much of a mic line's own tokens have to reappear, unordered, in
    /// a system-lane line whose time window overlaps it, to call the mic
    /// line an echo rather than a coincidence of a few shared words. 0.6 is
    /// a judgement call, not a measurement: high enough that two people
    /// agreeing "yes exactly" in the same few seconds does not get treated
    /// as an echo of each other, low enough that a recognition error on a
    /// word or two of a genuinely leaked sentence still counts as a match.
    static let echoTextOverlapThreshold: Double = 0.6

    /// How far outside a system line's own `[startMs, endMs]` a mic line's
    /// window may sit and still be compared against it - the leak does not
    /// arrive at exactly the same recognised boundaries the two engines
    /// independently produced from two different, chunk-cut pieces of
    /// audio.
    static let echoTimeWindowMs = 4_000

    /// True when `micText` is close enough, by normalised token overlap, to
    /// some system-lane line whose window overlaps the mic line's own
    /// (widened by `echoTimeWindowMs` on each side) - the text-only half of
    /// the echo check, always available since every segment has text
    /// whether or not its audio survived to be compared.
    static func isTextEcho(
        micText: String,
        micStartMs: Int,
        micEndMs: Int,
        systemSegments: [MeetingSegment]
    ) -> Bool {
        guard !systemSegments.isEmpty else { return false }
        let windowStart = micStartMs - echoTimeWindowMs
        let windowEnd = micEndMs + echoTimeWindowMs
        for segment in systemSegments {
            guard segment.startMs <= windowEnd, segment.endMs >= windowStart else { continue }
            if textOverlapRatio(micText, segment.displayText) >= echoTextOverlapThreshold {
                return true
            }
        }
        return false
    }

    /// How much of the mic text (the first argument) is explained by the
    /// system text. A short leaked mic line inside a longer system line still
    /// scores 1.0, while a mic line that also contains the user's own reply
    /// does not lose those unique words merely because the shorter system
    /// phrase is fully contained in it.
    static func textOverlapRatio(_ a: String, _ b: String) -> Double {
        let tokensA = normalizedTokens(a)
        let tokensB = normalizedTokens(b)
        guard !tokensA.isEmpty, !tokensB.isEmpty else { return 0 }
        return Double(tokensA.intersection(tokensB).count) / Double(tokensA.count)
    }

    private static func normalizedTokens(_ text: String) -> Set<String> {
        Set(
            text.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        )
    }

    /// The audio half of the echo check, run only when this chunk also has
    /// system-lane audio for the same wall-clock window - the correlation
    /// `EchoGate` was written for (see `EchoGate.swift`), applied here
    /// per-chunk rather than in a realtime loop, because one mic chunk
    /// really is one mic segment (`buildMicSegments` transcribes a whole
    /// chunk as one line). Corresponding system and mic windows are fed in
    /// together, preserving the order a realtime caller would use. The
    /// whole chunk is dropped only when it contains a leak and no loud
    /// uncorrelated user window; a chunk may hold both the guest's leak and
    /// the user's reply.
    ///
    /// Independent of `isTextEcho` on purpose: a leak whose transcript came
    /// out slightly wrong (a misheard word) can still fail the text check
    /// while its waveform still matches the far end.
    static func audioEchoCorrelates(micURL: URL, systemURL: URL) -> Bool {
        guard let micSamples = int16Samples(of: micURL),
              let systemSamples = int16Samples(of: systemURL),
              !micSamples.isEmpty, !systemSamples.isEmpty
        else {
            return false
        }
        let gate = EchoGate(sampleRate: Int(MeetingAudio.sampleRate))
        let samplesPerMs = MeetingAudio.sampleRate / 1000.0
        let windowSamples = max(1, Int((Double(gate.correlationWindowMilliseconds) * samplesPerMs).rounded()))
        var sawLeak = false
        var sawUserSpeech = false
        var index = 0
        while index < micSamples.count {
            let end = min(index + windowSamples, micSamples.count)
            if index < systemSamples.count {
                let systemEnd = min(index + windowSamples, systemSamples.count)
                gate.pushFarEnd(Array(systemSamples[index..<systemEnd]))
            }
            let verdict = gate.pushMic(Array(micSamples[index..<end]))
            switch verdict.decision {
            case .leak, .holdover:
                sawLeak = true
            case .bargeIn:
                sawUserSpeech = true
            case .speech where verdict.micRMS >= gate.bargeInRMSThreshold:
                sawUserSpeech = true
            case .speech, .pending:
                break
            }
            index = end
        }
        return sawLeak && !sawUserSpeech
    }

    /// Reads a mono file's samples as raw Int16 - the scale `EchoGate` was
    /// built against. Converts from float32 (what `AVAudioFile`'s standard
    /// `processingFormat` hands back, same as everywhere else in this file)
    /// rather than assuming an int16 buffer, since nothing here controls
    /// what format the file on disk actually decodes to.
    private static func int16Samples(of url: URL) -> [Int16]? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let frames = AVAudioFrameCount(file.length)
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames)
        else {
            return nil
        }
        guard (try? file.read(into: buffer)) != nil else { return nil }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return nil }

        if let int16 = buffer.int16ChannelData {
            return Array(UnsafeBufferPointer(start: int16[0], count: count))
        }
        guard let float32 = buffer.floatChannelData else { return nil }
        var samples = [Int16](repeating: 0, count: count)
        let channel = float32[0]
        for i in 0..<count {
            let clamped = max(-1.0, min(1.0, channel[i]))
            samples[i] = Int16(clamped * Float(Int16.max))
        }
        return samples
    }

    /// The system lane is everyone else. Joins the system-audio chunks, asks
    /// the diarizer who spoke when, and gives the recogniser one speaker turn
    /// at a time - the same shape the meeting has always used to turn a wall
    /// of audio into a conversation, now pointed only at the audio that can
    /// actually contain someone other than the user.
    ///
    /// `nil` covers every reason there is nothing to report: no system
    /// chunks at all (the tap was unavailable), the join failed, or the
    /// lane is genuinely silent (see `systemLaneSignalFloorDB`). A diarizer
    /// that fails outright or commits to no turns no longer empties the
    /// lane by itself - see `buildUndiarizedSystemSegment` below - which is
    /// what all six meetings recorded 3 September actually needed: each has
    /// a system WAV of the right duration and, before this fallback
    /// existed, zero system segments, because a diarizer finding nothing
    /// used to mean the whole guest lane was thrown away with it.
    func buildSystemSegments(
        chunks: [MeetingChunk],
        meetingID: String,
        sessionStartedAt: Date,
        workspace: URL
    ) async -> SystemLaneResult? {
        let meetingDirectory = store.directory(forMeetingID: meetingID)
        let systemChunks = chunks
            .sorted { $0.index < $1.index }
            .filter { $0.systemFileName != nil }
        guard !systemChunks.isEmpty else { return nil }

        let urls = systemChunks.compactMap { chunk -> URL? in
            chunk.systemFileName.map { meetingDirectory.appendingPathComponent($0) }
        }
        guard let joinedURL = try? MeetingAudio.joinChunks(
            urls,
            into: workspace.appendingPathComponent("system-session.wav")
        ) ?? nil else {
            return nil
        }

        // `nil` (diarizer unavailable on this machine) and `[]` (it ran and
        // committed to no turns - too short, too quiet, or genuinely no
        // speech - see `MeetingDiarizer.turns(in:)`'s own doc comment) are
        // treated alike from here on: either way there is no diarized turn
        // list, and the fallback below is the same for both.
        let turns = await diarizer.turns(in: joinedURL) ?? []
        guard !turns.isEmpty else {
            return await buildUndiarizedSystemSegment(
                joinedURL: joinedURL,
                meetingID: meetingID,
                sessionStartedAt: sessionStartedAt,
                systemChunks: systemChunks
            )
        }

        let order = turns.reduce(into: [String]()) { order, turn in
            if !order.contains(turn.speaker) { order.append(turn.speaker) }
        }

        // One voice print per speaker, computed once for the whole meeting,
        // so every turn's confidence is judged against the same picture of
        // who else was in the room - see `SpeakerConfidence.margin`.
        let voicePrints = MeetingDiarizer.voicePrints(from: turns)

        // Turn offsets come back in seconds into the joined system-only
        // stream. Mapping them to meeting-relative time uses each
        // contributing chunk's own recorded `startedAt`, not an assumption
        // that chunks sit perfectly back to back in the join.
        let boundaries = Self.chunkBoundaries(systemChunks: systemChunks)

        var segments: [MeetingSegment] = []
        var ordinal = 0
        // Counted, not just skipped, for the same reason the mic lane
        // counts its own echo drops (`echoDropped` in `buildMicSegments`
        // above): a lane that quietly loses every turn is exactly the
        // failure this exists to make visible.
        var sliceFailed = 0
        var transcriptionFailed = 0
        var emptyAfterPolish = 0
        for (index, turn) in turns.enumerated() {
            let cut = workspace.appendingPathComponent("system-turn-\(index).wav")
            guard let sliceURL = try? MeetingAudio.slice(
                joinedURL, from: turn.start, to: turn.end, into: cut
            ) ?? nil else {
                sliceFailed += 1
                continue
            }
            guard let text = try? await engine.transcribeMeeting(audioURL: sliceURL) else {
                transcriptionFailed += 1
                continue
            }
            let trimmed = await polish(text)
            guard !trimmed.isEmpty else {
                emptyAfterPolish += 1
                continue
            }

            let anchor = Self.boundary(containing: turn.start, in: boundaries) ?? boundaries.last
            let chunkIndex = anchor?.chunkIndex ?? systemChunks[0].index
            let diarizationConfidence = SpeakerConfidence.margin(
                embedding: turn.embedding,
                ownSpeaker: turn.speaker,
                voicePrints: voicePrints
            )

            segments.append(
                MeetingSegment(
                    segmentID: MeetingSegment.id(meetingID: meetingID, lane: .system, ordinal: ordinal),
                    meetingID: meetingID,
                    speakerID: MeetingDiarizer.label(for: turn.speaker, in: order),
                    profileID: nil,
                    startMs: Self.absoluteMs(
                        forJoinedOffset: turn.start, boundaries: boundaries, sessionStartedAt: sessionStartedAt
                    ),
                    endMs: Self.absoluteMs(
                        forJoinedOffset: turn.end, boundaries: boundaries, sessionStartedAt: sessionStartedAt
                    ),
                    text: trimmed,
                    textEdited: nil,
                    language: Self.detectedLanguage(for: trimmed),
                    sttConfidence: nil,
                    diarizationConfidence: diarizationConfidence,
                    isPartial: false,
                    lane: .system,
                    chunkIndex: chunkIndex
                )
            )
            ordinal += 1
        }

        // Logged before the empty-segments guard below, on purpose: a lane
        // where every single turn failed is exactly the case worth knowing
        // about, and that lane returns nil right after this line runs.
        let droppedTurns = sliceFailed + transcriptionFailed + emptyAfterPolish
        if droppedTurns > 0 {
            DebugLogger.shared.log(
                "meeting system lane: dropped \(droppedTurns) turn(s)"
                    + " (slice failed: \(sliceFailed), transcription failed: \(transcriptionFailed),"
                    + " empty after polish: \(emptyAfterPolish))",
                source: "Meeting"
            )
        }

        guard !segments.isEmpty else { return nil }
        DebugLogger.shared.log(
            "meeting system lane: \(order.count) speakers, \(segments.count) turns",
            source: "Meeting"
        )
        return SystemLaneResult(segments: segments, turns: turns, order: order, joinedURL: joinedURL)
    }

    /// How loud, in dBFS peak, the joined system-lane stream must get
    /// somewhere in its length before `buildUndiarizedSystemSegment` below
    /// will trust it enough to transcribe as a whole. A chosen floor, not a
    /// measurement - there is no corpus of confirmed-silent system-lane
    /// recordings behind this number the way `speakerRegularisation` above
    /// has one. It reuses the bar `WhisperEngine.isAudioSilent` already
    /// applies on the dictation path (`peakThresholdDB: -45`) for the same
    /// underlying judgement - digital silence versus a real voice - rather
    /// than inventing a second number for one question. Peak, not RMS: RMS
    /// taken over a whole joined meeting would bury a short remark under
    /// however much silence surrounds it, and catching that remark is the
    /// entire point of this fallback existing.
    static let systemLaneSignalFloorDB: Double = -45

    /// True when some sample anywhere in `url` clears
    /// `systemLaneSignalFloorDB` - see that constant's own comment. Reads
    /// through `int16Samples(of:)`, the same sample reader
    /// `audioEchoCorrelates` above already uses, so a file this cannot
    /// decode (missing, empty, unreadable) comes back as no signal rather
    /// than a crash or a thrown error - the conservative side for a check
    /// that exists to keep a lane from vanishing.
    private static func systemLaneHasSignal(at url: URL) -> Bool {
        guard let samples = int16Samples(of: url),
              let peak = samples.map({ abs(Int32($0)) }).max(),
              peak > 0 else {
            return false
        }
        let peakDB = 20 * log10(Double(peak) / 32768.0)
        return peakDB >= systemLaneSignalFloorDB
    }

    /// The fallback for a system lane the diarizer would otherwise have
    /// emptied outright: no turns, either because it is unavailable on this
    /// machine or because it ran and committed to nothing (see the call
    /// site above). Transcribes the whole joined stream as one
    /// undifferentiated segment, labelled with `LiveTranscript.systemLaneLabel`
    /// ("Speaker", no number) - the same honest label the live lane already
    /// uses when it has audio but no diarizer turn to number it from, and
    /// for the same reason: a number here would be invented, not diarized,
    /// and there is no later authoritative pass left to contradict once the
    /// diarizer has already had its chance. `turns` and `order` come back
    /// empty, which is what makes `registerSpeakers` a no-op for this lane
    /// (`MeetingDiarizer.voicePrints(from: [])` is empty) - there is no
    /// turn and no embedding here to file a voice print under.
    ///
    /// `nil` when the lane is genuinely silent (see
    /// `systemLaneSignalFloorDB`), when transcription fails, or when the
    /// polished text is empty - the last two logged, since a lane that had
    /// signal and still produced nothing here should say why, the same as
    /// the per-turn drops above.
    private func buildUndiarizedSystemSegment(
        joinedURL: URL,
        meetingID: String,
        sessionStartedAt: Date,
        systemChunks: [MeetingChunk]
    ) async -> SystemLaneResult? {
        guard Self.systemLaneHasSignal(at: joinedURL) else { return nil }

        guard let text = try? await engine.transcribeMeeting(audioURL: joinedURL) else {
            DebugLogger.shared.log(
                "meeting system lane: diarizer found nothing, undiarized fallback transcription failed",
                source: "Meeting"
            )
            return nil
        }
        let trimmed = await polish(text)
        guard !trimmed.isEmpty else {
            DebugLogger.shared.log(
                "meeting system lane: diarizer found nothing, undiarized fallback produced no text",
                source: "Meeting"
            )
            return nil
        }

        let boundaries = Self.chunkBoundaries(systemChunks: systemChunks)
        let segment = MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: .system, ordinal: 0),
            meetingID: meetingID,
            speakerID: LiveTranscript.systemLaneLabel,
            profileID: nil,
            startMs: Self.absoluteMs(
                forJoinedOffset: 0, boundaries: boundaries, sessionStartedAt: sessionStartedAt
            ),
            endMs: Self.absoluteMs(
                forJoinedOffset: boundaries.last?.offsetEnd ?? 0,
                boundaries: boundaries,
                sessionStartedAt: sessionStartedAt
            ),
            text: trimmed,
            textEdited: nil,
            language: Self.detectedLanguage(for: trimmed),
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: false,
            lane: .system,
            chunkIndex: systemChunks[0].index
        )
        DebugLogger.shared.log(
            "meeting system lane: diarizer found nothing, undiarized fallback produced 1 segment",
            source: "Meeting"
        )
        return SystemLaneResult(segments: [segment], turns: [], order: [], joinedURL: joinedURL)
    }

    /// One entry per system chunk actually included in the join, giving the
    /// window of the joined stream (in seconds) that chunk occupies and the
    /// wall-clock `startedAt` that window maps back to.
    struct ChunkBoundary {
        let chunkIndex: Int
        let offsetStart: TimeInterval
        let offsetEnd: TimeInterval
        let startedAt: Date
    }

    static func chunkBoundaries(systemChunks: [MeetingChunk]) -> [ChunkBoundary] {
        var cumulative: TimeInterval = 0
        var boundaries: [ChunkBoundary] = []
        for chunk in systemChunks.sorted(by: { $0.index < $1.index }) {
            let duration = max(0, chunk.endedAt.timeIntervalSince(chunk.startedAt))
            boundaries.append(
                ChunkBoundary(
                    chunkIndex: chunk.index,
                    offsetStart: cumulative,
                    offsetEnd: cumulative + duration,
                    startedAt: chunk.startedAt
                )
            )
            cumulative += duration
        }
        return boundaries
    }

    static func boundary(containing offset: TimeInterval, in boundaries: [ChunkBoundary]) -> ChunkBoundary? {
        boundaries.first { offset >= $0.offsetStart && offset < $0.offsetEnd }
    }

    /// Converts an offset (in seconds) into the joined system stream into
    /// milliseconds relative to the meeting's own start, by finding which
    /// contributing chunk that offset actually falls in and anchoring on
    /// that chunk's real `startedAt` rather than the join's own clock.
    static func absoluteMs(
        forJoinedOffset offset: TimeInterval,
        boundaries: [ChunkBoundary],
        sessionStartedAt: Date
    ) -> Int {
        guard let anchor = boundary(containing: offset, in: boundaries) ?? boundaries.last else { return 0 }
        let localOffset = offset - anchor.offsetStart
        let absolute = anchor.startedAt.timeIntervalSince(sessionStartedAt) + localOffset
        return milliseconds(absolute)
    }

    static func milliseconds(from start: Date, to date: Date) -> Int {
        milliseconds(date.timeIntervalSince(start))
    }

    private static func milliseconds(_ interval: TimeInterval) -> Int {
        Int((interval * 1000).rounded())
    }

    /// Whatever the recogniser's own auto-detection already determines for a
    /// piece of transcribed text - no new detection logic, just the same
    /// `NLLanguageRecognizer` call the engine's own auto-language path uses.
    static func detectedLanguage(for text: String) -> String? {
        NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue
    }

    /// Files every voice in the directory and returns what to call each one in
    /// this meeting: a stored name where the voice is known, the positional
    /// label where it is not. The return value is presentation-layer naming
    /// only, kept for callers that want it; segments themselves never use it
    /// - `profileID` stays nil until a human confirms a name, per the spec.
    @discardableResult
    private func registerSpeakers(
        turns: [MeetingDiarizer.Turn],
        order: [String],
        sessionURL: URL,
        startedAt: Date,
        meetingID: String
    ) -> [String: String] {
        let prints = MeetingDiarizer.voicePrints(from: turns)
        guard !prints.isEmpty else { return [:] }

        // Kept for the after-meeting review, which otherwise has nothing to
        // compare a voice against and can never suggest who it might be.
        try? store.writeVoicePrints(prints, for: meetingID)

        var directory = SpeakerDirectory.load()
        try? FileManager.default.createDirectory(
            at: SpeakerDirectory.samplesDirectory,
            withIntermediateDirectories: true
        )

        var names: [String: String] = [:]
        for speaker in order {
            guard let embedding = prints[speaker] else { continue }
            let spoken = turns.filter { $0.speaker == speaker }.reduce(0) { $0 + $1.duration }
            let sample = longestTurn(of: speaker, in: turns).flatMap { turn -> String? in
                let filename = "voice-\(UUID().uuidString).wav"
                let destination = SpeakerDirectory.samplesDirectory.appendingPathComponent(filename)
                // Six seconds is enough to recognise someone by ear.
                let end = min(turn.end, turn.start + 6)
                let written = try? MeetingAudio.slice(sessionURL, from: turn.start, to: end, into: destination)
                return (written ?? nil) == nil ? nil : filename
            }

            let resolved = directory.observe(
                embedding: embedding,
                seconds: spoken,
                at: startedAt,
                sampleFile: sample
            )
            if let name = resolved.name { names[speaker] = name }
        }
        directory.save()
        return names
    }

    private func longestTurn(of speaker: String, in turns: [MeetingDiarizer.Turn]) -> MeetingDiarizer.Turn? {
        turns.filter { $0.speaker == speaker }.max { $0.duration < $1.duration }
    }

    private static func clock(offset: TimeInterval, from start: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: start.addingTimeInterval(offset))
    }

    /// The sections a meeting is actually read for: what it was about before any
    /// detail, then what was decided, then who owes what - separated into the
    /// reader's own commitments and everyone else's, because those are acted on
    /// differently.
    static func summaryPrompt(
        body: String,
        speakerCount: Int,
        language: LanguageProfile.Language = .unknown
    ) -> String {
        let speakerNote = speakerCount > 1
            ? """
              The transcript is a dialogue labelled You for the person whose Mac this is, \
              and Speaker 1, Speaker 2 and so on for everyone else. If someone is \
              addressed by name in the conversation, use that name instead of the label, and say so \
              the first time. Never guess a name that was not said.
              """
            : "The transcript is one person speaking."

        // Naming the language is the whole point. "Use the language the meeting
        // was held in" was already in this prompt and the model answered in
        // English anyway - English section headings pull the whole answer into
        // English. So the language is stated, and its headings are given in it.
        let spoken = spokenLanguage(for: language)
        let bilingual = spoken.map { spec -> String in
            """

            Write the record TWICE. First in \(spec.name), using these headings exactly:

            \(spec.headings)

            Then leave a blank line, write the line \(spec.englishMarker), leave another blank \
            line, and write the whole record again in English with the English headings below.
            """
        } ?? ""

        return """
        Write the record of this meeting. \(speakerNote)\(bilingual)

        The English headings, each on its own line with nothing before it:

        What this was about
        One paragraph, plain language: the subject and why it was discussed. No lists.

        Key points
        The substance, as short statements, one per line.

        Decisions
        What was actually settled. If nothing was settled, say so.

        Commitments
        Who promised what, one per line, as "Name or Speaker N - what they promised".

        My actions
        What the person recording this should do next.

        Team actions
        What everyone else should do next, attributed.

        Suggested next steps
        Your own proposals for what would be worth doing, clearly marked as suggestions rather than \
        anything that was said.

        Open questions
        What was left unanswered.

        Formatting, and this matters: plain text only. No markdown. Do not write #, ##, *, **, \
        backticks, or bullet characters of any kind. A heading is its words alone on a line. A list \
        is one item per line with nothing in front of it. Use only the plain hyphen "-", never an \
        em dash, and only inside a sentence or in the Commitments form above.

        Do not invent facts, names, numbers or commitments. Keep technical terms and product names \
        exactly as spoken. If a section has nothing in it, write "None." under it - and in the \
        other language, its own word for none.

        TRANSCRIPT:
        \(body.prefix(24_000))
        """
    }

    /// The meeting's own language, when it is one we can name headings in.
    /// English meetings get one record rather than the same text twice.
    private static func spokenLanguage(
        for language: LanguageProfile.Language
    ) -> (name: String, headings: String, englishMarker: String)? {
        switch language {
        case .ukrainian:
            return (
                "Ukrainian",
                """
                Про що це було
                Ключові моменти
                Рішення
                Обіцянки
                Мої дії
                Дії команди
                Що варто зробити далі
                Відкриті питання
                """,
                "\"In English\""
            )
        case .russian:
            return (
                "Russian",
                """
                О чём это было
                Ключевые моменты
                Решения
                Обещания
                Мои действия
                Действия команды
                Что стоит сделать дальше
                Открытые вопросы
                """,
                "\"In English\""
            )
        case .otherCyrillic, .latin, .unknown:
            return nil
        }
    }
}
