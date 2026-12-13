import AppKit
import ApplicationServices
import AVFoundation
import Sparkle

enum RefinementDeliveryPolicy {
    static func allowsFallbackPaste(
        sourceIsCurrent: Bool,
        anotherTakeStarted: Bool,
        recordingPending: Bool
    ) -> Bool {
        sourceIsCurrent && !anotherTakeStarted && !recordingPending
    }
}

/// One table for what a paste result means to the menu bar. The main paste
/// and the double-tap re-paste both read it, so a failed re-paste is said the
/// same way and a successful one clears the "on the clipboard" mark.
enum PasteDeliveryStatus {
    struct Outcome: Equatable {
        let pendingOnClipboard: Bool
        let message: String?
    }

    static func outcome(for result: TextPaster.DeliveryResult) -> Outcome {
        switch result {
        case .posted:
            return Outcome(pendingOnClipboard: false, message: nil)
        case .focusChanged:
            return Outcome(pendingOnClipboard: true, message: "Text is on the clipboard - focus changed before paste")
        case .clipboardUnavailable:
            return Outcome(pendingOnClipboard: false, message: "Clipboard unavailable - last recording saved")
        case .keyEventUnavailable:
            return Outcome(pendingOnClipboard: true, message: "Text is on the clipboard - paste shortcut unavailable")
        case .superseded:
            return Outcome(pendingOnClipboard: false, message: "Paste superseded - last recording saved")
        }
    }
}

/// What a press of the dictation key does. A hold while the last take is
/// still being transcribed used to be dropped without a word.
enum RecordingStartPolicy {
    enum Decision: Equatable { case start, sayBusy, ignore }

    static func decision(isRecording: Bool, isProcessing: Bool) -> Decision {
        if isRecording { return .ignore }
        return isProcessing ? .sayBusy : .start
    }

    /// A tap is a gesture, not a request to dictate: only a key still held
    /// after this long is told that the last take is not finished.
    static let busyNoticeDelay: TimeInterval = 0.35
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem!
    private var hotkeyManager: HotkeyManager!
    private var audioRecorder: AudioRecorder!
    private var meetingBrain: MeetingBrain!
    private var whisperEngine: WhisperEngine!
    private var overlayController: OverlayController!
    private var textPaster: TextPaster!
    private var screenDimmer: ScreenDimmer!
    private var textCorrector: TextCorrector!
    /// The assistant's surface under the notch - see `NotchAssistantPanel.swift`.
    private let notchAssistantPanel = NotchAssistantPanelController()
    private var notchTranscript: [NotchTranscriptRow] = []
    private var notchObservations: AssistantPanelContent = .empty
    /// F1 (31 October): the answer to the question still on the call.
    private var notchAnswers = NotchAnswerKeeper()
    private var notchLatestObservations: AssistantObservations?
    /// F6 (31 October): glosses of questions asked in another language.
    private var notchGlosses = NotchGlossKeeper()
    /// F2 (31 October): the question the owner is asking the assistant by voice.
    private var quietQuestion: NotchQuietQuestion?
    private var quietQuestionTimer: Timer?
    private var pinnedAnswerTimer: Timer?
    static let pinnedAnswerSeconds: TimeInterval = 90
    /// F5 (31 October): the summary-ready card and how many questions were open at the end.
    private var notchCard: NotchCard?
    private var notchCardTimer: Timer?
    private var notchOpenQuestionsAtEnd = 0
    /// F4 (31 October): name hints waiting to be asked after the card.
    private var notchNameHints: [NotchNameHint] = []
    private var notchNameHint: NotchNameHint?
    private var notchNameHintTimer: Timer?
    private var recordingStore: RecordingStore!
    var soundFeedback: SoundFeedbackController!
    private var meterTimer: Timer?
    private var triggerStatusMessage: String?
    private var pastePendingOnClipboard = false
    var statusMenu: NSMenu?
    private var statusPressTimer: Timer?
    private var statusButtonInteraction = StatusButtonInteractionStateMachine()
    private var statusLocalMouseUpMonitor: Any?
    private var statusGlobalMouseUpMonitor: Any?
    /// Set at the top of `handleStatusButtonEvent(_:)`, read when
    /// `applyStatusButtonEffects(_:)` sees `.openMenu` - see that method's
    /// own comment for why this exists instead of a second effect case.
    private var pendingMenuIsRightClick = false
    private var isProcessingRecording = false
    private var recordingStartGate = RecordingStartGate()
    private var recordingStartedAt: Date?
    /// Kept in memory only, deliberately: dictated text does not need to outlive
    /// the session on disk.
    private var lastPastedText: String?
    private var isRefiningLastPaste = false
    private var recordingGeneration = 0
    var pendingRefinedText: String?
    private var glossaryTeachingTimer: Timer?
    private var glossaryTeachingInFlight = false
    private var lastTeachingSummary: String?
    private var codexLearningModels: [String] = []
    private var glossaryReviewInFlight = false
    private var lastReviewSummary: String?
    private var livePreview: LivePreviewController!
    private var speakerWindow: SpeakerNamingWindowController?
    private enum MeetingOverlayPhase { case idle, recording, summarizing }
    private var meetingOverlayPhase: MeetingOverlayPhase = .idle
    /// When the running meeting began, so the menu can show how long it has been
    /// going without asking the recorder.
    private var meetingStartedAt: Date?
    /// Refreshes the running clock while the menu is open. A number that is
    /// correct when you open the menu and then frozen while you look at it
    /// reads as broken, which is what it is.
    private var meetingClockTimer: Timer?
    private weak var meetingClockItem: NSMenuItem?
    private var meetingCoordinator: MeetingCoordinator!
    private lazy var knowledgeIngestion = KnowledgeIngestion()
    private var memoryWindow: MemoryWindowController?
    private var meetingWindow: MeetingWindowController?
    private var knowledgeWindow: KnowledgeWindowController?
    /// The one window the four browsing screens live in. Built once, on first
    /// open, and kept - the sections cache their views, so throwing this away
    /// would throw away a typed query and a scroll position with it.
    private var libraryWindow: LibraryWindowController?
    /// Opens the moment a meeting starts and shows the call live - a second
    /// visible signal, alongside the violet menu bar icon, that recording
    /// is happening and what it covers. See `syncLiveMeetingWindow()`.
    private var liveMeetingWindow: LiveMeetingWindowController?
    /// The tabbed window for everything that used to live in the menu as a
    /// once-and-forget choice. Built once and kept, like `libraryWindow` -
    /// see `showLibrary` for why throwing a window away between opens is the
    /// wrong instinct here too. `refresh()` is called from the same place
    /// `rebuildMenu()` is: any change to a setting, from either window,
    /// redraws both from the live objects, so neither can go stale.
    private var settingsWindowController: SettingsWindowController?
    /// The one about window. No state to remember between opens - version,
    /// build and the data path are read from the bundle and the file system
    /// fresh every time it is shown.
    private var aboutWindowController: AboutWindowController?
    private var updaterController: SPUStandardUpdaterController?
    /// C3.6: the assistant, unreachable from the running app until this
    /// task - `AppDelegate` is the only place that constructs one, and
    /// hands it to `liveMeetingWindow` (the panel) and to `rebuildMenu()`
    /// (the mode menu). See `AssistantSession.swift`'s own doc comment,
    /// "Everything is injected".
    private var assistantSession: AssistantSession!
    /// Mirrors `assistantSession`'s own `AssistantModePolicy` state for
    /// synchronous menu rendering - `rebuildMenu()` runs synchronously
    /// throughout this file and cannot await the actor just to draw a
    /// checkmark. Refreshed immediately after every call that could have
    /// changed it (`setAssistantLevel(_:)` and once at launch) by reading
    /// `assistantSession.modeState` back - nothing ever mutates this
    /// directly, so it can never drift from what the actor's own
    /// `setLevel(_:)` last reported.
    private var assistantModeState: AssistantModeState = .offDefault
    /// Whether the notch overlay should also surface the assistant's
    /// observations - a display preference, not part of the permission
    /// model above. See `AssistantModes.swift`'s own doc comment, "Hints
    /// in the notch are a display setting, not a level". Read and written
    /// straight through to its own `UserDefaults` key on every menu toggle
    /// (`toggleAssistantNotchHints(_:)`); there is nothing to mirror
    /// synchronously the way `assistantModeState` mirrors the actor, since
    /// this setting lives entirely on the main actor already.
    private weak var dimPercentLabel: NSTextField?
    private weak var effectsVolumeLabel: NSTextField?
    private var dimPreviewEndWorkItem: DispatchWorkItem?
    private var triggerPressedAt: Date?
    private var tapGestureDetector = TapGestureDetector()
    private let burstOutline = BurstOutlineController()
    private var pendingTapGestureWorkItem: DispatchWorkItem?
    private var lastPasteAt: Date?
    /// "Learn from my fix" feedback timers, kept separate from
    /// `triggerMessageResetWorkItem`/`triggerOverlayHideWorkItem` so the two
    /// features can never cancel each other's message early.
    private var fixPasteMessageResetWorkItem: DispatchWorkItem?
    private var fixPasteOverlayHideWorkItem: DispatchWorkItem?
    private var triggerLearningState = TriggerLearningStateMachine()
    private var triggerLearningTimer: Timer?
    private var triggerMessageResetWorkItem: DispatchWorkItem?
    private var triggerOverlayHideWorkItem: DispatchWorkItem?
    private let statusLongPressDelay: TimeInterval = 0.32
    private let recordingStartDelay: TimeInterval = 0.055
    /// When the trigger went down, so the time to a running recorder can be
    /// measured and logged (20 October, "полірування всього процесу": the
    /// first word of a take is lost in this gap, and it had never been
    /// measured).
    private var triggerDownAt: Date?
    private var lastRecorderArmMs: Int = -1
    private var meetingAudioRetentionTimer: Timer?
    private let triggerLearningTimeout: TimeInterval = 15

    nonisolated private static let approvedUpdateFeedURL = "https://edwin0912-00.github.io/verstat-updates/tinyvoice/appcast.xml"

    nonisolated static func updatesAreConfigured(infoDictionary: [String: Any]?) -> Bool {
        guard
            let feed = infoDictionary?["SUFeedURL"] as? String,
            let feedURL = URL(string: feed),
            feedURL.scheme == "https",
            feedURL.host != nil,
            feed == approvedUpdateFeedURL,
            let publicKey = infoDictionary?["SUPublicEDKey"] as? String,
            Data(base64Encoded: publicKey)?.count == 32
        else { return false }
        return true
    }

    private func cometTint(for state: OverlayState) -> BurstTint {
        switch state {
        case .learning:
            return .gold
        case .meeting, .meetingSummarizing:
            return .violet
        case .recording, .processing, .refining:
            return .white
        }
    }

    private func currentCometApertureWidth() -> CGFloat {
        guard let screen = NSScreen.main else { return BurstOutlineGeometry.fallbackApertureWidth }
        return OverlayMath.resolveAperture(
            screenFrame: screen.frame,
            safeAreaInsets: screen.safeAreaInsets,
            auxiliaryTopLeftArea: screen.auxiliaryTopLeftArea,
            auxiliaryTopRightArea: screen.auxiliaryTopRightArea,
            backingScaleFactor: screen.backingScaleFactor
        ).aperture.width
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        textPaster        = TextPaster()
        overlayController = OverlayController(
            onFullScreenBurst: { [weak self] state in
                guard let self else { return }
                self.burstOutline.finish(
                    tint: self.cometTint(for: state),
                    apertureWidth: self.currentCometApertureWidth()
                )
            },
            onLongWorkStart: { [weak self] state in
                guard let self else { return }
                self.burstOutline.start(
                    tint: self.cometTint(for: state),
                    apertureWidth: self.currentCometApertureWidth()
                )
            },
            onLongWorkCancel: { [weak self] in
                self?.burstOutline.cancel()
            }
        )
        recordingStore    = RecordingStore()
        audioRecorder     = AudioRecorder(recordingStore: recordingStore)
        // The first take of the session starts warm too (measured cold start: 206 ms lost).
        audioRecorder.prepareNextTake()

        // Any secret still sitting in UserDefaults moves to the Keychain at
        // launch, not on first use of the feature that reads it. Measured
        // 4 September: the owner's ElevenLabs key was still in plain text in
        // com.aed.whisper.plist, because the migration only ran inside
        // `WhisperEngine.elevenLabsAPIKey` and that engine had never been
        // used on this machine. A secret's safety cannot wait for a feature
        // nobody turned on.
        for secret in SecretMigration.knownSecretKeys {
            if SecretMigration.migrate(key: secret, store: KeychainSecretStore(), defaults: .standard) {
                DebugLogger.shared.log("moved \(secret) out of UserDefaults into the Keychain", source: "Secrets")
            }
        }
        whisperEngine     = WhisperEngine()
        hotkeyManager     = HotkeyManager()
        screenDimmer      = ScreenDimmer()
        textCorrector     = TextCorrector()
        soundFeedback     = SoundFeedbackController()
        livePreview       = LivePreviewController(engine: whisperEngine, dimmer: screenDimmer)
        // The meeting lane polishes at its own rung (`MeetingPolishSettings`),
        // not dictation's. Without naming the polisher the coordinator would
        // fall back to the summariser - this same corrector - at dictation's
        // rung, and the two settings would be separate in storage only.
        // Every model question a meeting asks goes through the brain, which
        // races the two logged-in CLIs against the local 12B - see
        // `MeetingBrain.swift`. Polish stays on `TextCorrector`: it carries
        // the language guards a raw model answer must pass.
        meetingBrain = MeetingBrain(ollama: OllamaBrain(corrector: textCorrector))
        meetingCoordinator = MeetingCoordinator(
            engine: whisperEngine,
            corrector: meetingBrain,
            polisher: MeetingPolisher(corrector: textCorrector)
        )

        // C3.6: the assistant now runs against the real store rather than
        // only ever exercised at the protocol seam. One `KnowledgeStore`
        // instance serves as both the claims reader and the knowledge
        // reader `AssistantSession` needs - it conforms to both by
        // extension, see `AssistantSession.swift` and `AssistantContext
        // .swift` - and is also handed to `UnifiedSearch` so retrieval
        // reads the very same store rather than opening a second
        // connection to the same file. `AppDelegate` is the only place
        // that constructs an `AssistantSession` - see that file's own doc
        // comment, "Everything is injected".
        let assistantKnowledgeStore = try? KnowledgeStore(databaseURL: Self.assistantKnowledgeDatabaseURL())
        let assistantRetriever = UnifiedSearch(knowledgeStore: assistantKnowledgeStore)
        let assistantTransport = MeetingBrainAssistantTransport(brain: meetingBrain)
        assistantSession = AssistantSession(
            answerBuilder: AssistantAnswerBuilder(model: meetingBrain),
            claimsReader: assistantKnowledgeStore,
            retriever: assistantRetriever,
            knowledgeReader: assistantKnowledgeStore,
            classifier: AssistantMomentClassifier(transport: assistantTransport),
            proposer: AssistantProposer(transport: assistantTransport)
        )
        Task { [weak self] in
            guard let self else { return }
            let state = await self.assistantSession.modeState
            await MainActor.run {
                self.assistantModeState = state
                self.rebuildMenu()
            }
        }

        meetingCoordinator.onStateChange = { [weak self] in
            self?.syncMeetingOverlay()
            self?.syncLiveMeetingWindow()
            self?.updateStatusAppearance()
            self?.rebuildMenu()
        }
        // A finished meeting joins the knowledge base and gets its claims and
        // tasks proposed. Without this the whole knowledge layer is a window
        // that opens onto nothing.
        meetingCoordinator.onFinalizationFinished = { [weak self] meetingID, error in
            guard let self else { return }
            let message = error.map { "Meeting could not finish: \($0)" } ?? "Meeting saved"
            self.triggerStatusMessage = message
            self.meetingWindow?.transcribeAgainDidFinish(meetingID: meetingID, message: message, failed: error != nil)
            if let error { self.liveMeetingWindow?.finalizationFailed(error) }
            self.updateStatusAppearance()
            self.rebuildMenu()
        }
        meetingCoordinator.onMeetingIngestible = { [weak self] meetingID in
            guard let self else { return }
            // The live window's accumulated partials are replaced by the
            // real, diarized transcript the instant it is on disk.
            self.liveMeetingWindow?.meetingFinalized(meetingID: meetingID)
            await self.knowledgeIngestion.ingest(meetingID: meetingID, model: self.meetingBrain)
            await self.exportTasksToReminders(meetingID: meetingID)
            self.showNotchCard(for: meetingID)
        }
        // Every streamed partial `LiveTranscript` produces while a meeting
        // runs, forwarded straight to whichever window is showing it live.
        meetingCoordinator.onLivePartial = { [weak self] segment in
            self?.quietQuestion?.offer(segment)
            self?.liveMeetingWindow?.appendPartial(segment)
            // And the panel under the notch, which shows the same line.
            self?.notchTranscript.upsert(
                NotchTranscriptRow(segmentID: segment.segmentID, speaker: segment.speakerID, text: segment.displayText)
            )
            self?.syncNotchAssistantPanel()
        }
        meetingCoordinator.onCompletedPhrase = { [weak self] segment, completionVerified in
            self?.quietQuestion?.offer(segment)
            self?.liveMeetingWindow?.appendCompletedPhrase(segment)
            Task { await self?.assistantSession.addPartial(segment, completionVerified: completionVerified) }
        }
        // Crashed meetings from a previous run: measured 4 September 2026,
        // 12 of 28 meetings on this machine held no segments at all
        // because the app was killed mid-chunk (see
        // `MeetingRecovery.swift`'s own doc comment). Repairing files and
        // rewriting the manifest is plain file I/O, off the main actor;
        // handing the result to `meetingCoordinator` is not, since that
        // class is `@MainActor` - `finalizeRecovered` runs the exact same
        // finalize pass a normal meeting `stop()` does, never a second
        // copy of it (see that method's own doc comment). Silent when
        // there is nothing orphaned, which is every launch but the one
        // right after a crash.
        let meetingsRoot = meetingCoordinator.rootDirectory
        // `.detached`, not a plain `Task { }`: created from this `@MainActor`
        // method, a plain task would inherit that isolation and run the file
        // I/O below on the main actor after all - detaching is what actually
        // keeps it off the main thread, matching "on a background task".
        Task.detached { [weak self] in
            let recoveryStore = MeetingStore(rootDirectory: meetingsRoot)
            let orphans = MeetingRecovery.orphans(in: recoveryStore)
            for orphan in orphans {
                let recoveredChunks = MeetingRecovery.recover(orphan, store: recoveryStore)
                guard !recoveredChunks.isEmpty else { continue }
                let meetingDirectory = recoveryStore.directory(for: orphan.session)
                let seconds = recoveredChunks.reduce(into: 0.0) { total, chunk in
                    total += MeetingAudio.duration(of: meetingDirectory.appendingPathComponent(chunk.fileName))
                }
                guard let result = await self?.meetingCoordinator.finalizeRecoveredAndWait(
                    session: orphan.session,
                    chunks: recoveredChunks
                ) else { return }
                if !result.accepted {
                    DebugLogger.shared.log(
                        "recovery deferred for \(orphan.session.id); files retained: "
                            + (result.error ?? "coordinator rejected the request"),
                        source: "MeetingRecovery"
                    )
                } else if let error = result.error {
                    DebugLogger.shared.log(
                        "recovery failed for \(orphan.session.id); files retained: \(error)",
                        source: "MeetingRecovery"
                    )
                } else {
                    DebugLogger.shared.log(
                        "recovered \(orphan.session.id): \(recoveredChunks.count) chunk(s), "
                            + String(format: "%.1fs", seconds),
                        source: "MeetingRecovery"
                    )
                }
            }

            // The larger half: meetings whose chunks were all registered and
            // which still have no transcript, because the app closed before
            // the final pass ran and nothing ever tried again. Measured
            // 5 September: ten such meetings holding 73 minutes of speech.
            // Oldest first, so the backlog drains in the order it happened,
            // and never a meeting with less than a second of audio: two of
            // the eleven were accidental starts holding 0.3 s, and waiting
            // five minutes for a transcript that can never exist held every
            // real meeting behind them.
            let unfinishedMeetings = MeetingRecovery.unfinished(in: recoveryStore)
                .sorted { $0.session.startedAt < $1.session.startedAt }
            for unfinished in unfinishedMeetings {
                let seconds = unfinished.chunks.reduce(into: 0.0) { total, chunk in
                    total += MeetingAudio.duration(
                        of: recoveryStore.directory(for: unfinished.session).appendingPathComponent(chunk.fileName)
                    )
                }
                guard seconds >= 1 else { continue }
                // The same crash that stopped the transcript also left the
                // WAV headers unfinalised, so repair before transcribing -
                // without this the recogniser reads zero seconds and the
                // meeting simply times out again (measured 5 September).
                MeetingRecovery.repairChunks(of: unfinished.session, store: recoveryStore)
                DebugLogger.shared.log(
                    String(format: "finishing meeting %@ recorded but never transcribed: %d chunks, %.0fs",
                           unfinished.session.id, unfinished.chunks.count, seconds),
                    source: "Meeting"
                )
                MeetingRecovery.markAttempted(unfinished.session, store: recoveryStore)
                guard let result = await self?.meetingCoordinator.finalizeRecoveredAndWait(
                    session: unfinished.session,
                    chunks: unfinished.chunks
                ) else { return }
                if !result.accepted {
                    DebugLogger.shared.log(
                        "recovery deferred for \(unfinished.session.id); files retained: "
                            + (result.error ?? "coordinator rejected the request"),
                        source: "Meeting"
                    )
                } else if let error = result.error {
                    DebugLogger.shared.log(
                        "recovery failed for \(unfinished.session.id); files retained: \(error)",
                        source: "Meeting"
                    )
                } else {
                    DebugLogger.shared.log(
                        "finished recovered meeting \(unfinished.session.id): \(unfinished.chunks.count) chunk(s)",
                        source: "Meeting"
                    )
                }
            }
        }
        notchAssistantPanel.apertureProvider = { [weak self] in self?.overlayController.currentAperture }
        configureGlossaryProposalPanel()
        // Only when asked for by environment: renders the real glass on the
        // real compositor and captures it. See NotchGlassGallery.
        NotchGlassGallery.runIfRequested(panel: notchAssistantPanel)
        // Capture evidence from inside the app, which holds the Screen
        // Recording grant the test runner does not:
        //   defaults write com.aed.whisper capture.evidence.dir.v1 -string <dir>
        // Records 3 s of mic and 3 s of system audio into that directory as
        // capture-mic.wav / capture-system.wav, then clears the flag.
        if let dir = UserDefaults.standard.string(forKey: "capture.evidence.dir.v1") {
            UserDefaults.standard.removeObject(forKey: "capture.evidence.dir.v1")
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await self?.produceCaptureEvidence(into: URL(fileURLWithPath: dir, isDirectory: true))
            }
        }
        Task { [weak self] in
            guard let self else { return }
            await self.assistantSession.addObservationsObserver { [weak self] observations in
                Task { @MainActor in
                    guard let self else { return }
                    let modeState = await self.assistantSession.modeState
                    self.notchLatestObservations = observations
                    self.rebuildNotchObservations(modeState: modeState, observations: observations)
                    // Collapsed: only the important kinds, small, for seconds.
                    if self.notchAssistantPanel.isCollapsed, case .rows(let rows) = self.notchObservations,
                       let row = rows.last(where: { $0.kind == .contradiction || $0.kind == .unansweredQuestion }) {
                        self.notchAssistantPanel.flashHint(row.text, importance: row.kind == .contradiction ? 1.0 : 0.6)
                    }
                    // Counted, so the next call's log says how often the
                    // assistant actually had something - nothing logged this
                    // before, and "never" could not be told from "not yet".
                    if case .rows(let rows) = self.notchObservations {
                        DebugLogger.shared.log("assistant observations: \(rows.count) rows", source: "Assistant")
                    } else {
                        DebugLogger.shared.log("assistant observations: none (\(self.notchObservations))", source: "Assistant")
                    }
                    self.syncNotchAssistantPanel()
                }
            }
        }

        recordingStore.pruneOldRecordings()
        scheduleMeetingAudioRetention()

        hotkeyManager.onKeyDown = { [weak self] in
            self?.triggerPressedAt = Date()
            self?.beginRecordingSequence()
        }
        hotkeyManager.onKeyUp = { [weak self] in
            // Measured here, on the raw key events, because a tap short enough to
            // be a gesture never reaches the recording pipeline at all — it is
            // cancelled before the recorder even starts.
            self?.noteTriggerRelease()
            self?.stopAndTranscribe()
        }
        hotkeyManager.onTriggerLearned = { [weak self] label in
            self?.handleTriggerLearningEvent(.learned(label: label))
        }
        hotkeyManager.onTriggerLearningCancelled = { [weak self] reason in
            self?.handleTriggerLearningEvent(.cancelled(reason))
        }
        hotkeyManager.onTapStateChange = { [weak self] _ in self?.rebuildMenu() }
        // Same code path as the menu's "Start/Stop meeting" item
        // (`toggleMeetingMode`) - see that method's own doc comment for why
        // it is the only place meeting start/stop logic is allowed to live.
        // The tap itself never runs without Accessibility (`HotkeyManager
        // .setupTap()` refuses), but the check is kept here too rather than
        // trusted implicitly, so a future caller of this closure - a test,
        // or a second entry point - cannot silently skip it.
        hotkeyManager.onMeetingToggle = { [weak self] in
            guard AXIsProcessTrusted() else {
                DebugLogger.shared.log("meeting toggle ignored: Accessibility not granted", source: "HotkeyManager")
                return
            }
            self?.toggleMeetingMode()
        }
        hotkeyManager.onMeetingToggleLearned = { [weak self] label in
            self?.triggerStatusMessage = "Meeting shortcut set to \(label)"
            self?.rebuildMenu()
        }
        hotkeyManager.onMeetingToggleLearningCancelled = { [weak self] _ in
            self?.rebuildMenu()
        }
        // Same shape as the meeting toggle above, its own binding: diff the
        // focused field against the last paste and teach the glossary from
        // whatever the owner changed by hand.
        hotkeyManager.onFixPaste = { [weak self] in
            self?.learnFromLastFix()
        }

        whisperEngine.onStatusChange = { [weak self] status in
            self?.handleModelStatus(status)
        }

        if Self.updatesAreConfigured(infoDictionary: Bundle.main.infoDictionary) {
            updaterController = SPUStandardUpdaterController(
                startingUpdater: true,
                updaterDelegate: nil,
                userDriverDelegate: nil
            )
        }
        setupStatusBar()
        requestMicrophoneAccess()
        checkAccessibility()
        LoginItem.honourInstallerRequest()

        // Probe-only: finds out whether this installed app holds Screen
        // Recording permission (the TCC database itself cannot be read), so
        // it can be diagnosed from the debug log. No UI, no side effects.
        DebugLogger.shared.log("launch probe: \(SystemAudioTap.probe())", source: "SystemAudioTap")

        Task {
            await whisperEngine.initialize()
            // 2 November: the fallback model warms after the main one, so a
            // Parakeet "no speech" never costs a 25 s cold start again.
            await whisperEngine.warmUpFallback()
        }
        // Bring the correction backend up now, not on the first dictation:
        // cold start is ~9 s for the daemon plus ~6 s for the first model load.
        Task { [weak self] in
            await self?.textCorrector.warmUp()
            await MainActor.run { self?.rebuildMenu() }
        }
        // The model list is read even when the model stage is off: otherwise the
        // menu shows "not answering" next to a model that is installed and fine.
        Task { [weak self] in
            await self?.textCorrector.refreshInstalledModels()
            await MainActor.run { self?.rebuildMenu() }
        }
        Task { [weak self] in
            let models = await CodexModelCatalog.fetch()
            await MainActor.run {
                self?.codexLearningModels = models
                self?.rebuildMenu()
            }
        }
        scheduleGlossaryTeaching()
    }

    func applicationWillTerminate(_ notification: Notification) {
        meetingCoordinator?.stop()
    }

    // MARK: - Glossary teaching

    /// Twice a day, and only when a pass is actually due. The work is a spell
    /// check over the recent transcripts plus at most one model call, so the
    /// schedule is about staying unnoticed, not about cost.
    private static let teachingInterval: TimeInterval = 12 * 3600

    private func scheduleGlossaryTeaching() {
        glossaryTeachingTimer?.invalidate()
        glossaryTeachingTimer = Timer.scheduledTimer(
            withTimeInterval: Self.teachingInterval / 12,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in self?.runGlossaryTeachingIfDue() }
        }
        // A first check shortly after launch catches the machine that is only
        // awake for a couple of hours a day.
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
            self?.runGlossaryTeachingIfDue()
        }
    }

    private func runGlossaryTeachingIfDue() {
        let last = UserDefaults.standard.object(forKey: "glossary.lastTaughtAt") as? Date
        guard last == nil || Date().timeIntervalSince(last!) >= Self.teachingInterval else { return }
        DebugLogger.shared.log(
            "teaching pass starting on the timer, last was \(last.map(String.init(describing:)) ?? "never")",
            source: "Glossary"
        )
        runGlossaryTeaching()
    }

    /// The other direction of the same job: what is already in the glossary,
    /// checked against how it behaves. Manual, because it reads the whole table
    /// and because its findings are for the user to act on.
    @objc private func reviewGlossaryNow() {
        guard !glossaryReviewInFlight else { return }
        glossaryReviewInFlight = true
        rebuildMenu()
        beginLearningIndicator()
        Task { [weak self] in
            guard let self else { return }
            let result = await GlossaryAudit.runPass(
                corrector: self.textCorrector,
                since: Date().addingTimeInterval(-30 * 24 * 3600)
            )
            await MainActor.run {
                self.glossaryReviewInFlight = false
                self.lastReviewSummary = result.summary
                if !result.repaired.isEmpty { self.textCorrector.reloadGlossary() }
                self.endLearningIndicator()
                self.rebuildMenu()
                self.showPendingGlossaryProposals()
            }
        }
    }

    @objc private func openGlossaryReview() {
        NSWorkspace.shared.open(GlossaryAudit.reviewURL)
    }

    @objc private func teachGlossaryNow() {
        runGlossaryTeaching()
    }

    private func runGlossaryTeaching() {
        guard !glossaryTeachingInFlight else { return }
        glossaryTeachingInFlight = true
        rebuildMenu()
        beginLearningIndicator()
        Task { [weak self] in
            guard let self else { return }
            let language = await MainActor.run { self.whisperEngine?.language }
            let result = await GlossaryTeacher.runPass(
                corrector: self.textCorrector,
                since: Date().addingTimeInterval(-Self.teachingInterval * 2),
                dictationLanguage: language,
                providerChoice: GlossaryLearningSettings.choice()
            )
            await MainActor.run {
                self.glossaryTeachingInFlight = false
                self.lastTeachingSummary = result.summary
                UserDefaults.standard.set(Date(), forKey: "glossary.lastTaughtAt")
                if result.promoted > 0 { self.textCorrector.reloadGlossary() }
                self.endLearningIndicator()
                self.rebuildMenu()
            }
        }
    }

    // MARK: - Fix Paste (learn from a human correction)

    @objc private func learnFromFixNow() {
        learnFromLastFix()
    }

    /// "Fix last paste", Control+Option+F: the owner just corrected the text
    /// this app pasted, by hand, in whatever field it landed in.
    ///
    /// `GlossaryTeacher` only ever reads `transcripts.jsonl` - the app's own
    /// raw and corrected text, twice a day. In two weeks of running it taught
    /// zero new aliases, because nothing in that log ever disagrees with the
    /// app; a word it is confidently wrong about looks exactly like a right
    /// one to a reader that only ever sees the app's side of things. A human
    /// editing the pasted text a moment later is the disagreement, from the
    /// one source that is right by definition - so unlike the timed pass,
    /// which waits for `GlossaryTeacher.promotionThreshold` independent
    /// sightings before it trusts a guess, one fix here is enough to write
    /// straight into the glossary.
    ///
    /// Reads the focused field live rather than trusting anything cached,
    /// because the fix could have landed in any app, not this one. The diff
    /// itself is pure and lives in `PasteCorrectionLearner` - this method's
    /// only job is fetching the two strings and turning candidates into a
    /// glossary write.
    private func learnFromLastFix() {
        guard let pasted = lastPastedText, !pasted.isEmpty else {
            showFixPasteFeedback("Nothing pasted yet")
            return
        }
        guard AXIsProcessTrusted() else {
            showFixPasteFeedback("Accessibility needed to read the fix")
            return
        }
        guard let fixed = Self.readFocusedFieldText(), !fixed.isEmpty else {
            showFixPasteFeedback("Could not read the focused field")
            return
        }

        let glossary = TermFixer.loadGlossary()
        let candidates = PasteCorrectionLearner.diff(pasted: pasted, fixed: fixed, aliases: glossary.aliases)
        guard !candidates.isEmpty else {
            showFixPasteFeedback("Nothing to learn")
            return
        }

        var promoted: [String: String] = [:]
        var kept: [String] = []
        for candidate in candidates {
            switch candidate {
            case .alias(let source, let replacement):
                promoted[source] = replacement
            case .keep(let word):
                kept.append(word)
            }
        }

        let summary = candidates.map { candidate -> String in
            switch candidate {
            case .alias(let source, let replacement): return "\(source) -> \(replacement)"
            case .keep(let word): return "keep \(word)"
            }
        }.joined(separator: ", ")

        let added = GlossaryTeacher.writeGlossary(adding: promoted, keeping: kept)
        guard added > 0 else {
            // Every candidate was already in the glossary - not nothing
            // learned, just nothing new.
            showFixPasteFeedback("Already known: \(summary)")
            return
        }
        textCorrector.reloadGlossary()
        DebugLogger.shared.log("learned from fix: \(summary)", source: "Glossary")
        showFixPasteFeedback("Learned: \(summary)")
        rebuildMenu()
    }

    /// The value of whatever field currently has focus, read through the
    /// system-wide Accessibility element - not the app's own text view,
    /// which is not where the fix landed. `kAXValueAttribute` answers for an
    /// ordinary text field or view; some fields (a handful of web text areas)
    /// expose no value at all and only ever answer the selection, so
    /// `kAXSelectedTextAttribute` is the fallback, not a second choice tried
    /// first - a partial selection is a worse read of "what does this field
    /// say now" than the field's own value whenever the value exists.
    private static func readFocusedFieldText() -> String? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: AnyObject?
        guard AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        ) == .success, let focused = focusedRef else {
            return nil
        }
        let element = focused as! AXUIElement

        var valueRef: AnyObject?
        if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
           let text = valueRef as? String {
            return text
        }

        var selectedRef: AnyObject?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selectedRef) == .success,
           let selected = selectedRef as? String {
            return selected
        }
        return nil
    }

    /// Mirrors `showLearnedTriggerFeedback` - transient status line in the
    /// menu plus an overlay message - on its own timers so a fast double
    /// press of two different shortcuts cannot cancel each other's message.
    private func showFixPasteFeedback(_ message: String) {
        showPendingGlossaryProposals()
        fixPasteMessageResetWorkItem?.cancel()
        fixPasteOverlayHideWorkItem?.cancel()

        triggerStatusMessage = message
        let messageID = overlayController.showMessage(message, isListening: false)
        rebuildMenu()

        let clearMessage = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.triggerStatusMessage = nil
            self.rebuildMenu()
        }
        fixPasteMessageResetWorkItem = clearMessage
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: clearMessage)

        let hideOverlay = DispatchWorkItem { [weak self] in
            self?.overlayController.hideMessage(messageID)
        }
        fixPasteOverlayHideWorkItem = hideOverlay
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: hideOverlay)
    }

    /// One owner for D-22 persistence and presentation. The panel advances
    /// its queue after invoking a callback, so a failed write is restored on
    /// the next main-loop turn from the still-pending store entry.
    func configureGlossaryProposalPanel() {
        notchAssistantPanel.shouldAcceptProposal = { proposal in
            GlossaryProposals.accept(proposal)
        }
        notchAssistantPanel.onProposalAccepted = { [weak self] _ in
            self?.textCorrector?.reloadGlossary()
            if self?.statusMenu != nil { self?.rebuildMenu() }
        }
        notchAssistantPanel.onProposalRejected = { [weak self] proposal in
            GlossaryProposals.reject(proposal)
            if self?.statusMenu != nil { self?.rebuildMenu() }
        }
    }

    func showPendingGlossaryProposals() {
        notchAssistantPanel.showProposals(GlossaryProposals.pending())
    }

    var glossaryProposalPanelForTesting: NotchAssistantPanelController { notchAssistantPanel }

    /// Teaching and auditing both take long enough that the menu closing on a
    /// click is the last the user hears of them. The notch carries it instead:
    /// gold while the pass runs, and a gold flash when it lands.
    private func beginLearningIndicator() {
        overlayController?.showLearning()
    }

    private func endLearningIndicator() {
        overlayController?.finishLearning()
    }

    // MARK: - Model status

    private func handleModelStatus(_ status: WhisperEngine.Status) {
        updateStatusAppearance()
        rebuildMenu()
    }

    /// The menu bar icon.
    ///
    /// Colour here is not decoration, it is the only always-visible signal that a
    /// meeting is recording. It is painted into the image with a palette
    /// configuration rather than through `contentTintColor` on a template image:
    /// a template hands its colour to the system, and the indigo this used to ask
    /// for came out near-black against a dark menu bar - the icon looked gone.
    private func updateStatusAppearance() {
        guard let button = statusItem?.button else { return }

        let symbol: String
        let colour: NSColor?
        let tooltip: String?
        if meetingCoordinator?.isFinalizing == true {
            symbol = "sparkles"
            // `meetingSummaryTint` deleted (one violet, not four) - see
            // `meetingRecordTint`'s own doc comment below.
            colour = DesignTokens.Color.accentIdentity
            tooltip = "tinyVoice - summarizing meeting"
        } else if meetingCoordinator?.isRecording == true {
            symbol = "record.circle.fill"
            colour = Self.meetingRecordTint
            tooltip = "tinyVoice - meeting recording locally"
        } else if pastePendingOnClipboard {
            symbol = "doc.on.clipboard"
            colour = nil
            tooltip = "Dictation is on the clipboard - focus changed before paste"
        } else {
            switch whisperEngine?.status {
            case .downloading:
                symbol = "arrow.down.circle"
                colour = nil
                tooltip = "tinyVoice - Preparing \(whisperEngine.selectedModel.label)…"
            case .failed(let message):
                symbol = "exclamationmark.triangle"
                colour = nil
                tooltip = "Error: \(message)"
            default:
                symbol = "waveform.badge.mic"
                colour = nil
                tooltip = nil
            }
        }

        button.toolTip = tooltip
        button.contentTintColor = nil
        button.image = Self.statusImage(symbol: symbol, colour: colour)
        // A menu bar item with neither image nor title is invisible and
        // unclickable, which is indistinguishable from the app having died.
        button.title = button.image == nil ? "AED" : ""
    }

    /// The one identity violet - `DesignTokens.swift`'s own `accentIdentity`
    /// doc comment names this constant's old literal (`AppDelegate.swift:780`,
    /// prior to this pass) as a second, separate redeclaration of
    /// `SpeakerColorAssigner.you`'s violet, alongside a *third*, paler
    /// shade this pass deletes outright, `meetingSummaryTint` - a fourth
    /// colour for one concept, not a second. Both this constant's own call
    /// sites and `meetingSummaryTint`'s one call site now read this single
    /// token.
    private static let meetingRecordTint = DesignTokens.Color.accentIdentity

    /// The teaching gold, the notch's own - see
    /// `DesignTokens.Color.accentTeaching`. Named here beside the violet so
    /// the two loud rows in the menu read as one decision.
    private static let learningTint = DesignTokens.Color.accentTeaching

    private static func statusImage(symbol: String, colour: NSColor?) -> NSImage? {
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: "tinyVoice") else {
            return nil
        }
        guard let colour else {
            base.isTemplate = true
            return base
        }
        let configuration = NSImage.SymbolConfiguration(paletteColors: [colour])
        let coloured = base.withSymbolConfiguration(configuration) ?? base
        coloured.isTemplate = false
        return coloured
    }

    // MARK: - Status bar

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = statusItem.button {
            let img = NSImage(systemSymbolName: "waveform.badge.mic",
                              accessibilityDescription: "tinyVoice")
            img?.isTemplate = true
            btn.image = img
                btn.setAccessibilityLabel("tinyVoice status item")
            btn.setAccessibilityIdentifier("whispertype.statusButton")
            btn.target = self
            btn.action = #selector(handleStatusButtonEvent(_:))
            btn.sendAction(on: [.leftMouseDown, .leftMouseUp, .rightMouseDown])
        }
        updateStatusAppearance()
        rebuildMenu()
    }

    /// The top of the menu is things you do: start or stop a meeting, ask
    /// memory, transcribe the last recording again. Below that, everything
    /// that used to be called a "once-and-forget choice" and moved out to
    /// Settings has moved back in - the person using this app asked for it
    /// back, in these words: "return everything important that was removed
    /// from the menu... just do not take it out of the short one." That
    /// instruction stands and overrides the one that emptied this menu out.
    ///
    /// Nothing here is a second copy of anything Settings shows: every
    /// builder below (`meetingMenuItems()`, `triggerMenuItem()`,
    /// `transcriptionMenuItem()`, `languageMenuItem()`, `learningMenuItem()`,
    /// `animationMenuItem()`, `soundMenuItem()`, `screenDimMenuItem()`) is the
    /// exact same method `SettingsWindowController` calls for its own tabs.
    /// Each surface asks that builder for fresh AppKit objects, so labels,
    /// state and actions cannot drift, and `rebuildMenu()` refreshes both.
    ///
    /// Everything that merely describes the current state - recogniser,
    /// language, trigger key, version - is still a grey footer at the very
    /// bottom, readable when you look for it and silent when you do not.
    func rebuildMenu() {
        let menu = NSMenu()
        appendAlert(to: menu)
        appendActions(to: menu)
        menu.addItem(.separator())
        for item in essentialMenuItems() {
            menu.addItem(item)
        }
        appendAppItems(to: menu)
        menu.addItem(.separator())
        appendStatusFooter(to: menu)
        statusMenu = menu
        statusItem?.menu = nil
        settingsWindowController?.refresh()
    }

    /// The short menu, 20 October: the owner asked to shorten it, put it in
    /// order and keep the main things. These five are what gets flipped
    /// right before a dictation or during a call. Every other control stays
    /// in Settings, drawn from the same builders (`dictationMenuItems()`,
    /// `meetingMenuItems()`, `appearanceMenuItems()`), so nothing was lost,
    /// only moved - one builder each, drawn wherever it is shown, the rule
    /// the Menu section of CLAUDE.md keeps.
    func essentialMenuItems() -> [NSMenuItem] {
        [
            languageMenuItem(),
            polishQuickFlipMenuItem(),
            inputDeviceMenuItem(),
            assistantMenuItem(),
            notchAssistantPanelMenuItem()
        ]
    }


    /// Trigger key, input device, language, the polish ladder (kept as a
    /// glance-and-flip, see `polishQuickFlipMenuItem`), transcription
    /// model, the Learning section and its actions, and the Live words
    /// preview toggle, in that order. Input device moved here (from
    /// `meetingMenuItems()`) because pinning it points `AudioRecorder` at a
    /// specific microphone for every recording that engine makes, ordinary
    /// dictation included - a person fixing their microphone for dictation
    /// should not have to look under Meeting to find it. Exposed rather
    /// than folded into `rebuildMenu` directly so a test can see exactly
    /// what this heading contains without also building the Assistant
    /// section above it, which reads its own `UserDefaults` key this
    /// task's test suite must never touch.
    func dictationMenuItems() -> [NSMenuItem] {
        [
            triggerMenuItem(),
            inputDeviceMenuItem(),
            languageMenuItem(),
            polishQuickFlipMenuItem(),
            polishBrainMenuItem(),
            transcriptionMenuItem(),
            learningMenuItem(),
            liveWordsMenuItem()
        ]
    }

    /// The overlay animation style, the sound theme, and screen dimming -
    /// the same three builders Settings' own Appearance tab uses, restored
    /// to the menu at the user's own request. See `rebuildMenu()`'s doc
    /// comment for why a setting living in both places is not a second
    /// source of truth.
    func appearanceMenuItems() -> [NSMenuItem] {
        [
            animationMenuItem(),
            glowMenuItem(),
            textureMenuItem(),
            soundMenuItem(),
            screenDimMenuItem()
        ]
    }

    /// The controls that affect a meeting, available before one starts.
    /// Settings calls this same builder for its Meeting tab. Input device
    /// used to sit here, but it pins the same `AudioRecorder` an ordinary
    /// dictation take runs through, not something specific to a meeting -
    /// moved to `dictationMenuItems()` so a person pinning their microphone
    /// to fix dictation finds it there instead of here.
    func meetingMenuItems() -> [NSMenuItem] {
        [
            meetingLanguageMenuItem(),
            meetingBrainMenuItem(),
            phraseEndMenuItem(),
            phraseCompletionMenuItem(),
            assistantMenuItem(),
            notchAssistantPanelMenuItem(),
            liveMeetingWindowMenuItem(),
            meetingAudioRetentionMenuItem(),
            meetingRemindersMenuItem(),
            meetingPolishMenuItem(),
            meetingToggleMenuItem()
        ]
    }

    /// The keyboard shortcut that starts and stops a meeting without
    /// touching the mouse, separate from the dictation trigger key in the
    /// Dictation section above. Same builder-drawn-twice shape as
    /// `triggerMenuItem()`: one "Set shortcut..." row that starts
    /// `HotkeyManager`'s own capture, reusing that learn-a-combo flow rather
    /// than inventing a second one.
    func meetingToggleMenuItem() -> NSMenuItem {
        let submenu = NSMenu()
        let learnItem = NSMenuItem(
            title: hotkeyManager?.isLearningMeetingToggle == true
                ? "Press a key combination..."
                : "Set shortcut...",
            action: #selector(beginLearningMeetingToggle),
            keyEquivalent: ""
        )
        learnItem.target = self
        learnItem.isEnabled = hotkeyManager?.tapActive == true && hotkeyManager?.isLearningMeetingToggle != true
        submenu.addItem(learnItem)

        let label = hotkeyManager?.meetingToggleBinding.label ?? MeetingToggleBinding.default.label
        let item = NSMenuItem(title: "Meeting shortcut: \(label)", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    /// A quiet, small-caps label that groups what follows. Disabled on purpose:
    /// it is a heading, not a thing to click.
    private func sectionHeader(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(
            string: text.uppercased(),
            attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: NSColor.tertiaryLabelColor,
                .kern: 0.8
            ]
        )
        item.isEnabled = false
        return item
    }

    /// The three things worth doing from the menu, in the order they get
    /// reached for. Meeting mode is first and deliberately loud - it is the only
    /// item that starts something long-running - and it carries the violet of
    /// its own indicator plus the running time, so the menu answers "is it still
    /// going" without opening anything.
    private func appendActions(to menu: NSMenu) {
        let recording = meetingCoordinator?.isRecording == true
        let finalizing = meetingCoordinator?.isFinalizing == true

        let title: String
        let symbol: String
        if finalizing {
            title = "Writing the summary…"
            symbol = "sparkles"
        } else if recording {
            title = "Stop meeting  ·  \(meetingElapsedText())"
            symbol = "record.circle.fill"
        } else {
            title = "Start meeting"
            symbol = "record.circle"
        }

        let item = NSMenuItem(title: title, action: #selector(toggleMeetingMode), keyEquivalent: "")
        // Violet whether or not a meeting is running. It used to turn grey the
        // moment the meeting stopped, which is the one state where the menu is
        // read as "what can I start" - and this file's own canon has said
        // "bigger, bolder, in the violet of its own indicator" the whole time.
        item.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
                .foregroundColor: Self.meetingRecordTint
            ]
        )
        item.image = Self.statusImage(symbol: symbol, colour: Self.meetingRecordTint)
        item.target = self
        item.isEnabled = !finalizing
        menu.addItem(item)
        // Held weakly so the clock can be retitled while the menu is open.
        meetingClockItem = recording ? item : nil

        if recording || finalizing {
            let note = NSMenuItem(
                title: finalizing
                    ? "Diarizing and summarizing locally"
                    : "Recording locally in 30-second chunks",
                action: nil,
                keyEquivalent: ""
            )
            note.isEnabled = false
            menu.addItem(note)
        }

        if recording {
            // The one way back to the live transcript window if it was
            // closed while the meeting kept recording - the window itself
            // opens automatically on start (`syncLiveMeetingWindow`), so
            // this only matters once someone has dismissed it.
            let live = NSMenuItem(title: "Live meeting…", action: #selector(openLiveMeeting), keyEquivalent: "")
            live.target = self
            live.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: nil)
            menu.addItem(live)
        }

        // One item, not four. Meetings, Knowledge, Memory and Voices were four
        // menu items opening four windows, and they are four views of one
        // subject: what has been said on this Mac. Choosing between them is a
        // decision that belongs inside the window, next to what they show,
        // rather than in a menu that makes a person pick before seeing
        // anything. `LibraryWindowController` remembers which section was last
        // open, so the item lands where the person left off.
        let library = NSMenuItem(title: "Library…", action: #selector(openLibrary), keyEquivalent: "")
        library.target = self
        library.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
        menu.addItem(library)

        // Third, and gold: the teaching pass. It was reachable only from a
        // submenu under Dictation, which is two levels down for the other
        // thing in this app that starts something long and runs on its own -
        // and the only other one the notch lights up for. Gold teaches, so
        // the row is the colour the notch will be while it runs.
        menu.addItem(learnNowMenuItem(prominent: true))

        if let pending = pendingRefinementMenuItem() { menu.addItem(pending) }
        appendRetryItem(to: menu)
    }

    func pendingRefinementMenuItem() -> NSMenuItem? {
        guard let pendingRefinedText, !pendingRefinedText.isEmpty else { return nil }
        let item = NSMenuItem(title: "Copy finished refinement", action: #selector(copyPendingRefinement), keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
        return item
    }

    @objc private func copyPendingRefinement() {
        guard let pendingRefinedText else { return }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(pendingRefinedText, forType: .string) else { return }
        triggerStatusMessage = "Finished refinement copied"
        rebuildMenu()
    }

    private func holdFinishedRefinement(_ text: String) {
        pendingRefinedText = text
        triggerStatusMessage = "Refinement ready - copy from menu"
        rebuildMenu()
    }

    /// "Learn from dictation now", built once and drawn in two places: loud
    /// and gold at the top of the menu, plain inside the Learning submenu.
    /// Same rule as `triggerMenuItem()` and the rest - a row that exists in
    /// two surfaces is one builder, not two objects that drift.
    ///
    /// The prominent copy stays enabled while a pass runs, where the submenu
    /// copy greys out. A disabled item is drawn grey, and grey is exactly
    /// what this row must not be at the moment it has something to say; the
    /// click is harmless either way, because `runGlossaryTeaching()` returns
    /// on its first line when a pass is already in flight.
    func learnNowMenuItem(prominent: Bool) -> NSMenuItem {
        let title = glossaryTeachingInFlight ? "Learning…" : "Learn from dictation now"
        let item = NSMenuItem(title: title, action: #selector(teachGlossaryNow), keyEquivalent: "")
        item.target = self
        item.isEnabled = prominent || !glossaryTeachingInFlight
        guard prominent else { return item }

        item.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
                .foregroundColor: Self.learningTint
            ]
        )
        item.image = Self.statusImage(
            symbol: glossaryTeachingInFlight ? "graduationcap.fill" : "graduationcap",
            colour: Self.learningTint
        )
        return item
    }

    private func meetingElapsedText() -> String {
        // The session's own start, with the in-memory copy only as a
        // fallback: see MeetingCoordinator.startedAt for why the copy alone
        // showed 00:00 through an entire meeting after a relaunch.
        guard let started = meetingCoordinator?.startedAt ?? meetingStartedAt else { return "00:00" }
        return Self.elapsedText(since: started)
    }

    /// Split out from the clock so it can be tested without waiting for time to
    /// pass. Hours are spelled out once a meeting runs that long, because
    /// "84:12" is a worse answer than "1:24:12" for anyone glancing at it.
    static func elapsedText(since started: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(started)))
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds % 60)
        }
        return String(format: "%02d:%02d", minutes, seconds % 60)
    }

    /// Mirrors `UnifiedSearch`'s own private `defaultKnowledgeDatabaseURL()`
    /// and `AssistantContext`'s own copy of the same helper exactly (same
    /// "AED Whisper" directory, same filename) - duplicated rather than
    /// reached into, since both of those files may be called but not
    /// edited for this task and the helper is private to each of them.
    private static func assistantKnowledgeDatabaseURL(fileManager: FileManager = .default) -> URL {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("AED Whisper/knowledge.sqlite", isDirectory: false)
    }

    /// Everything that only describes the current state, in grey, at the bottom:
    /// which recogniser will run, in which language, with how much polishing;
    /// which key starts it; which build this is. None of it is clickable, so it
    /// belongs below the things that are.
    private func appendStatusFooter(to menu: NSMenu) {
        let polishSummary = DictationMode.from(
            glossaryEnabled: textCorrector?.glossaryEnabled == true,
            modelEnabled: textCorrector?.isEnabled == true,
            modelTier: textCorrector?.modelTier ?? .quick
        ).label
        let languageSummary = whisperEngine?.language ?? "auto"
        let modelStatus: String
        switch whisperEngine?.status {
        case .downloading: modelStatus = "Preparing \(whisperEngine.selectedModel.label)…"
        case .ready:
            modelStatus = "\(whisperEngine.selectedModel.label) · \(languageSummary) · \(polishSummary)"
        case .failed(let e): modelStatus = "✗ \(e)"
        default:           modelStatus = "○ Initializing…"
        }
        menu.addItem(footerLine(modelStatus))

        // The trigger hint used to sit at the top, where it was the first thing
        // read every single time and useful about twice. It says the same thing
        // down here, next to the rest of the state.
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let trigger = hotkeyManager?.triggerLabel ?? TriggerKey.fn.label
        let ready = AXIsProcessTrusted() && hotkeyManager?.tapActive == true
        let holdLine = ready ? "Hold \(trigger) to record" : "Dictation is not armed"
        menu.addItem(footerLine("\(holdLine)  ·  tinyVoice \(version) (\(build))"))
    }

    private func footerLine(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.tertiaryLabelColor
            ]
        )
        item.isEnabled = false
        return item
    }

    /// Only shown when something needs the eye: a broken permission, or the
    /// moment the app is waiting for a new trigger key. The everyday "hold this
    /// key" hint moved to the footer - it is state, not an alert.
    private func appendAlert(to menu: NSMenu) {
        guard AXIsProcessTrusted() && hotkeyManager?.tapActive == true else {
            let fix = NSMenuItem(
                title: AXIsProcessTrusted() ? "⚠ Tap inactive - click to fix" : "⚠ Accessibility needed - click to fix",
                action: #selector(fixAccessibility),
                keyEquivalent: ""
            )
            fix.target = self
            menu.addItem(fix)
            menu.addItem(.separator())
            return
        }

        // 20 October: the Polish tier's model had been missing from Ollama
        // since the 15th and nothing in the menu said so; every dictation was
        // pasted glossary-only while the log whispered "model stage skipped".
        // A missing model is said here, where the next dictation is started.
        if case .glossaryOnly(let reason) = textCorrector?.status ?? .idle, reason.contains("not installed") {
            let missing = NSMenuItem(
                title: "⚠ Polish is glossary-only: \(reason)",
                action: #selector(openSettings),
                keyEquivalent: ""
            )
            missing.target = self
            missing.isEnabled = true
            menu.addItem(missing)
            menu.addItem(.separator())
        }

        let transient = triggerStatusMessage
            ?? (hotkeyManager?.isLearningTrigger == true ? "Press any key to set trigger..." : nil)
        guard let transient else { return }
        let hint = NSMenuItem(title: transient, action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        menu.addItem(.separator())
    }

    private func appendRetryItem(to menu: NSMenu) {
        // Always offered, not just after a failure: the common case is a
        // transcript that came back wrong, which the app considers a success.
        if recordingStore?.lastFailedRecordingURL != nil || recordingStore?.lastRecordingURL != nil {
            let failed = recordingStore?.lastFailedRecordingURL != nil
            let retryItem = NSMenuItem(
                title: failed
                    ? "Try the last recording again - it did not come back"
                    : "Transcribe the last recording again",
                action: #selector(retryLastRecording),
                keyEquivalent: ""
            )
            retryItem.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
            retryItem.target = self
            menu.addItem(retryItem)
        }
    }

    private func liveWordsMenuItem() -> NSMenuItem {
        let liveItem = NSMenuItem(
            title: livePreview?.isEnabled == true
                ? "Live words: ON (experimental)"
                : "Live words: OFF (experimental)",
            action: #selector(toggleLivePreview),
            keyEquivalent: ""
        )
        liveItem.target = self
        liveItem.identifier = NSUserInterfaceItemIdentifier("settings.toggle")
        liveItem.state = (livePreview?.isEnabled == true) ? .on : .off
        return liveItem
    }

    func appendAppItems(to menu: NSMenu) {
        menu.addItem(.separator())

        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        let about = NSMenuItem(title: "About tinyVoice", action: #selector(openAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)

        let updates: NSMenuItem
        if let updaterController {
            updates = NSMenuItem(
                title: "Check for Updates…",
                action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                keyEquivalent: ""
            )
            updates.target = updaterController
        } else {
            updates = NSMenuItem(title: "Check for Updates…", action: nil, keyEquivalent: "")
            updates.isEnabled = false
        }
        menu.addItem(updates)

        menu.addItem(.separator())

        let loginItem = NSMenuItem(
            title: "Start at login",
            action: #selector(toggleLoginItem),
            keyEquivalent: ""
        )
        loginItem.target = self
        loginItem.identifier = NSUserInterfaceItemIdentifier("settings.toggle")
        loginItem.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(loginItem)

        // The recovery lever for the day the mic opens and hears nothing: under
        // memory pressure the audio engine or the event tap comes back broken,
        // and a clean relaunch is the one fix that repairs every layer at once.
        let restart = NSMenuItem(
            title: "Restart the app - fixes a stuck microphone",
            action: #selector(restartApp),
            keyEquivalent: ""
        )
        restart.target = self
        menu.addItem(restart)

        menu.addItem(NSMenuItem(title: "Quit tinyVoice",
                                action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
    }

    func triggerMenuItem() -> NSMenuItem {
        // Trigger key submenu
        let triggerMenu = NSMenu()
        let currentTrigger = hotkeyManager?.triggerKey ?? .fn
        let learnItem = NSMenuItem(
            title: hotkeyManager?.isLearningTrigger == true ? "Listening for key..." : "Press a key to set trigger",
            action: #selector(beginLearningTrigger),
            keyEquivalent: ""
        )
        learnItem.target = self
        learnItem.isEnabled = hotkeyManager?.tapActive == true && hotkeyManager?.isLearningTrigger != true
        triggerMenu.addItem(learnItem)
        triggerMenu.addItem(.separator())

        for trigger in TriggerKey.presets {
            let item = NSMenuItem(title: trigger.label, action: #selector(setTriggerKey(_:)), keyEquivalent: "")
            item.representedObject = trigger.rawValue
            item.target = self
            item.state = (currentTrigger == trigger) ? .on : .off
            triggerMenu.addItem(item)
        }
        if currentTrigger == .custom {
            let item = NSMenuItem(title: hotkeyManager?.triggerLabel ?? "Custom Key", action: nil, keyEquivalent: "")
            item.state = .on
            item.isEnabled = false
            triggerMenu.addItem(item)
        }
        let triggerItem = NSMenuItem(title: "Trigger: \(hotkeyManager?.triggerLabel ?? currentTrigger.label)", action: nil, keyEquivalent: "")
        triggerItem.submenu = triggerMenu
        return triggerItem
    }

    func transcriptionMenuItem() -> NSMenuItem {
        // Transcription model submenu
        let modelMenu = NSMenu()
        let currentModel = whisperEngine?.selectedModel ?? .parakeetTDTv3
        for model in TranscriptionModel.allCases {
            let item = NSMenuItem(title: model.label, action: #selector(setTranscriptionModel(_:)), keyEquivalent: "")
            item.representedObject = model.rawValue
            item.target = self
            item.state = (currentModel == model) ? .on : .off
            modelMenu.addItem(item)
        }
        let modelItem = NSMenuItem(title: "Transcription: \(currentModel.label)", action: nil, keyEquivalent: "")
        modelItem.submenu = modelMenu
        return modelItem
    }

    func languageMenuItem() -> NSMenuItem {
        // Language submenu
        let langMenu = NSMenu()
        let langs: [(String, String)] = [
            ("Українська", "uk"),
            ("English", "en"),
            ("Русский", "ru"),
            ("Auto", "auto"),
        ]
        let currentLang = whisperEngine?.language ?? "auto"
        for (title, code) in langs {
            let item = NSMenuItem(title: title, action: #selector(setLanguage(_:)), keyEquivalent: "")
            item.representedObject = code
            item.target = self
            item.state = (currentLang == code) ? .on : .off
            langMenu.addItem(item)
        }
        let langItem = NSMenuItem(title: "Language: \(langs.first(where: { $0.1 == currentLang })?.0 ?? "Auto")",
                                  action: nil, keyEquivalent: "")
        langItem.submenu = langMenu
        return langItem
    }

    /// The rung the correction chain is on right now - the one piece of
    /// Polish that reads live state without touching the network or a model
    /// file, so both `polishQuickFlipMenuItem` (the menu) and `polishMenuItem`
    /// (Settings) can ask for it as often as they like.
    func currentDictationMode() -> DictationMode {
        DictationMode.from(
            glossaryEnabled: textCorrector?.glossaryEnabled == true,
            modelEnabled: textCorrector?.isEnabled == true,
            modelTier: textCorrector?.modelTier ?? .quick
        )
    }

    /// The four rungs alone, radio-style - what `polishQuickFlipMenuItem`
    /// wraps for the menu's quick pick, and the first part of what
    /// `polishMenuItem` wraps for Settings. One list, not two: both callers
    /// get the identical `NSMenuItem`s, wired to the identical action.
    /// The recommended rung is said and shown: the word in the title, and
    /// the whole line in green. One helper for every picker that lists rungs,
    /// so the two menus and Settings can never disagree about which one it is.
    static func markRecommended(_ item: NSMenuItem, mode: DictationMode) {
        guard mode.isRecommended else { return }
        let title = "\(mode.label)  -  \(mode.detail)  ·  recommended"
        item.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .foregroundColor: NSColor.systemGreen,
                .font: NSFont.menuFont(ofSize: 0)
            ]
        )
    }

    func polishLevelItems() -> [NSMenuItem] {
        let currentMode = currentDictationMode()
        return DictationMode.selectable.map { mode in
            let item = NSMenuItem(title: "\(mode.label)  -  \(mode.detail)",
                                  action: #selector(setDictationMode(_:)), keyEquivalent: "")
            item.representedObject = mode.rawValue
            item.target = self
            item.state = (mode == currentMode) ? .on : .off
            Self.markRecommended(item, mode: mode)
            return item
        }
    }

    /// The meeting lane's own rung of the same ladder - see
    /// `MeetingPolishSettings` for why it is separate from dictation's. Built
    /// from the same `DictationMode` cases with the same labels, so a person
    /// who knows one knows the other; only what it writes differs.
    /// The live lane's language. Auto votes over the first sentences and
    /// locks; an explicit choice pins every window from the first. Its own
    /// setting, not dictation's: the owner dictates in one language and
    /// takes calls in another.
    func meetingLanguageMenuItem() -> NSMenuItem {
        let current = MeetingLanguageSettings.choice()
        let submenu = NSMenu()
        for choice in MeetingLanguageSettings.Choice.allCases {
            let item = NSMenuItem(title: choice.label, action: #selector(setMeetingLanguage(_:)), keyEquivalent: "")
            item.representedObject = choice.rawValue
            item.target = self
            item.state = (choice == current) ? .on : .off
            submenu.addItem(item)
        }
        let item = NSMenuItem(title: "Meeting language: \(current.label)", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func setMeetingLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let choice = MeetingLanguageSettings.Choice(rawValue: raw) else { return }
        MeetingLanguageSettings.setChoice(choice)
        rebuildMenu()
    }

    /// Which model answers the meeting's questions - the local 12B, one of
    /// the two logged-in CLIs, or a race between all that are available.
    func meetingBrainMenuItem() -> NSMenuItem {
        let current = MeetingBrainSettings.choice()
        let submenu = NSMenu()
        for choice in MeetingBrainSettings.Choice.allCases {
            let item = NSMenuItem(title: choice.label, action: #selector(setMeetingBrain(_:)), keyEquivalent: "")
            item.representedObject = choice.rawValue
            item.target = self
            item.state = (choice == current) ? .on : .off
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        let status = NSMenuItem(title: currentBrainReadinessSummary(for: current), action: nil, keyEquivalent: "")
        status.isEnabled = false
        submenu.addItem(status)
        let item = NSMenuItem(title: "Meeting brain: \(current.label)", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    func phraseEndMenuItem(defaults: UserDefaults = .standard) -> NSMenuItem {
        let item = NSMenuItem(title: "Phrase-end agent (experimental)", action: #selector(togglePhraseEnd), keyEquivalent: "")
        item.target = self
        item.state = MeetingPhraseEndSettings.enabled(defaults: defaults) ? .on : .off
        item.toolTip = "Applies when a meeting starts. Off keeps the existing live behaviour."
        return item
    }

    @objc private func togglePhraseEnd(_ sender: NSMenuItem) {
        MeetingPhraseEndSettings.setEnabled(!MeetingPhraseEndSettings.enabled())
        sender.state = MeetingPhraseEndSettings.enabled() ? .on : .off
        rebuildMenu()
    }

    func phraseCompletionMenuItem(defaults: UserDefaults = .standard) -> NSMenuItem {
        let current = LivePhraseSemanticSettings.choice(defaults: defaults)
        let submenu = NSMenu()
        for choice in LivePhraseSemanticSettings.Choice.allCases {
            let item = NSMenuItem(title: choice.label, action: #selector(setPhraseCompletionProvider(_:)), keyEquivalent: "")
            item.representedObject = choice.rawValue
            item.target = self
            item.state = choice == current ? .on : .off
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        let privacy = NSMenuItem(title: "CLI options send transcript text to the selected service", action: nil, keyEquivalent: "")
        privacy.isEnabled = false
        submenu.addItem(privacy)
        let item = NSMenuItem(title: "Phrase completion: \(current.label)", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func setPhraseCompletionProvider(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let choice = LivePhraseSemanticSettings.Choice(rawValue: raw) else { return }
        LivePhraseSemanticSettings.setChoice(choice)
        rebuildMenu()
    }

    private var cachedBrainReadiness: [MeetingBrainSettings.Choice: String] = [:]
    private(set) var brainReadinessProbeTask: Task<Void, Never>?

    private func currentBrainReadinessSummary(for choice: MeetingBrainSettings.Choice) -> String {
        if let cached = cachedBrainReadiness[choice] {
            return cached
        }
        refreshBrainReadiness(for: choice)
        return BrainReadiness(choice: choice, state: .unknown).summary
    }

    private func refreshBrainReadiness(for choice: MeetingBrainSettings.Choice) {
        guard !DebugLogger.isRunningUnderXCTest else { return }
        brainReadinessProbeTask?.cancel()
        brainReadinessProbeTask = Task { @MainActor [weak self] in
            let readiness = await BrainReadinessProbe.shared.probe(choice)
            guard !Task.isCancelled, let self else { return }
            if self.cachedBrainReadiness[choice] != readiness.summary {
                self.cachedBrainReadiness[choice] = readiness.summary
                self.rebuildMenu()
            }
        }
    }

    @objc private func setMeetingBrain(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let choice = MeetingBrainSettings.Choice(rawValue: raw) else { return }
        MeetingBrainSettings.setChoice(choice)
        refreshBrainReadiness(for: choice)
        rebuildMenu()
    }

    func meetingPolishMenuItem() -> NSMenuItem {
        let current = MeetingPolishSettings.mode()
        let submenu = NSMenu()
        for mode in DictationMode.selectable {
            let item = NSMenuItem(title: "\(mode.label)  -  \(mode.detail)",
                                  action: #selector(setMeetingPolishMode(_:)), keyEquivalent: "")
            item.representedObject = mode.rawValue
            item.target = self
            item.state = (mode == current) ? .on : .off
            Self.markRecommended(item, mode: mode)
            submenu.addItem(item)
        }
        let item = NSMenuItem(title: "Meeting polish: \(current.label)", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func setMeetingPolishMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = DictationMode(rawValue: raw) else { return }
        MeetingPolishSettings.setMode(mode)
        rebuildMenu()
        if mode.modelEnabled {
            Task { [weak self] in
                await self?.textCorrector.warmUp()
                await MainActor.run { self?.rebuildMenu() }
            }
        }
    }

    /// Polish reduced to the one thing worth flipping mid-thought: which
    /// rung is running right now. Which model backs a rung and the warm-up
    /// button are maintenance - see `PROJECT.md`'s "choose once and forget" -
    /// and live only in Settings now; this submenu is built from the exact
    /// same `polishLevelItems()` Settings uses; it is thinner, not different.
    func polishQuickFlipMenuItem() -> NSMenuItem {
        let polishMenu = NSMenu()
        for item in polishLevelItems() {
            polishMenu.addItem(item)
        }
        let polishItem = NSMenuItem(title: "Polish: \(currentDictationMode().label)", action: nil, keyEquivalent: "")
        polishItem.submenu = polishMenu
        return polishItem
    }

    /// One tier's model picker, named for which rung it backs. The bound
    /// model is always shown, listed or not: a menu that hides the current
    /// choice is worse than one that admits it cannot reach the daemon.
    private func polishTierItem(_ tier: TextCorrector.ModelTier, installed: [String]) -> NSMenuItem {
        let bound = textCorrector?.model(for: tier) ?? tier.defaultModel
        let tierMenu = NSMenu()
        let names = installed.contains(bound) ? installed : [bound] + installed
        if installed.isEmpty {
            let hint = NSMenuItem(
                title: "Could not check what is installed - list may be incomplete",
                action: nil,
                keyEquivalent: ""
            )
            hint.isEnabled = false
            tierMenu.addItem(hint)
        }
        for name in names {
            let item = NSMenuItem(title: name, action: #selector(setTierModel(_:)), keyEquivalent: "")
            item.representedObject = "\(tier.rawValue)|\(name)"
            item.target = self
            item.state = (name == bound) ? .on : .off
            tierMenu.addItem(item)
        }
        let tierItem = NSMenuItem(
            title: tier == .quick ? "Quick: \(bound)" : "Full: \(bound)",
            action: nil,
            keyEquivalent: ""
        )
        tierItem.submenu = tierMenu
        return tierItem
    }

    /// Warm-up plus the two read-only lines beneath it: the last correction
    /// result, and - only when it matters - the missing-model hint. Never
    /// fail silently: both are visible here rather than only in a log.
    private func polishStatusItems(installed: [String], currentMode: DictationMode) -> [NSMenuItem] {
        var items: [NSMenuItem] = []

        let warmUp = NSMenuItem(title: "Warm up now", action: #selector(warmUpCorrector), keyEquivalent: "")
        warmUp.target = self
        items.append(warmUp)

        let stateLabel: String
        switch textCorrector?.status ?? .idle {
        case .idle:              stateLabel = "Not used yet"
        case .full:              stateLabel = "Glossary + model"
        case .glossaryOnly(let reason): stateLabel = "Glossary only - \(reason)"
        }
        let stateHint = NSMenuItem(title: stateLabel, action: nil, keyEquivalent: "")
        stateHint.isEnabled = false
        items.append(stateHint)

        let activeTier = textCorrector?.modelTier ?? .quick
        let activeModel = textCorrector?.model(for: activeTier) ?? activeTier.defaultModel
        if currentMode.modelEnabled, !installed.contains(activeModel) {
            let pullHint = NSMenuItem(
                title: "\(activeModel) is not installed yet",
                action: nil,
                keyEquivalent: ""
            )
            pullHint.isEnabled = false
            items.append(pullHint)
        }
        return items
    }

    /// The full Polish picture, for Settings: the ladder, which model backs
    /// each rung, the warm-up action, and the two status lines. Built from
    /// the same `polishLevelItems()` the menu's quick pick uses, plus the
    /// maintenance pieces that no longer live in the menu at all.
    func polishMenuItem() -> NSMenuItem {
        let currentMode = currentDictationMode()
        let polishMenu = NSMenu()
        for item in polishLevelItems() {
            polishMenu.addItem(item)
        }

        polishMenu.addItem(.separator())

        let installed = textCorrector?.installedModels ?? []
        for tier in TextCorrector.ModelTier.allCases {
            polishMenu.addItem(polishTierItem(tier, installed: installed))
        }

        for item in polishStatusItems(installed: installed, currentMode: currentMode) {
            polishMenu.addItem(item)
        }

        let polishItem = NSMenuItem(title: "Polish: \(currentMode.label)", action: nil, keyEquivalent: "")
        polishItem.submenu = polishMenu
        return polishItem
    }

    private func assistantMenuItem() -> NSMenuItem {
        let submenu = NSMenu()
        for level in AssistantLevel.allCases {
            let item = NSMenuItem(
                title: AssistantModeMenuText.levelLabel(level),
                action: #selector(setAssistantLevel(_:)),
                keyEquivalent: ""
            )
            item.representedObject = level.rawValue
            item.target = self
            item.state = (assistantModeState.level == level) ? .on : .off
            submenu.addItem(item)
        }

        let current = AssistantModeMenuText.levelLabel(assistantModeState.level)
        let item = NSMenuItem(title: "Assistant: \(current)", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    private func notchAssistantPanelMenuItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: "Show under the notch",
            action: #selector(toggleNotchAssistantPanel(_:)),
            keyEquivalent: ""
        )
        item.target = self
        item.state = NotchAssistantPanelSettings.isVisible() ? .on : .off
        item.identifier = NSUserInterfaceItemIdentifier("settings.toggle")
        return item
    }

    func learningMenuItem() -> NSMenuItem {
        // Everything the app teaches itself, in one place.
        let stats = LearningStats.current()
        let learningMenu = NSMenu()
        learningMenu.addItem(learnNowMenuItem(prominent: false))
        learningMenu.addItem(glossaryLearningBrainMenuItem())

        // The other direction: not the app re-reading its own transcripts,
        // but a human correction caught the moment it happens. See
        // `learnFromLastFix()`'s doc comment for why this exists at all.
        let fixPasteLabel = hotkeyManager?.fixPasteBinding.label ?? MeetingToggleBinding.fixPasteDefault.label
        let fixPaste = NSMenuItem(
            title: "Learn from my fix  \(fixPasteLabel)",
            action: #selector(learnFromFixNow),
            keyEquivalent: ""
        )
        fixPaste.target = self
        learningMenu.addItem(fixPaste)

        // What the teacher proposes, shown and decided here rather than
        // written silently (decision 87). One item per pair, Accept/Reject.
        learningMenu.addItem(.separator())
        let proposalsHeader = NSMenuItem(title: "Proposed by the teacher", action: nil, keyEquivalent: "")
        proposalsHeader.isEnabled = false
        learningMenu.addItem(proposalsHeader)
        for item in GlossaryProposalsMenu.items(
            pending: GlossaryProposals.pending(),
            onAccept: { [weak self] proposal in
                if GlossaryProposals.accept(proposal) {
                    self?.textCorrector.reloadGlossary()
                    self?.triggerStatusMessage = "Learned: \(proposal.source) -> \(proposal.replacement)"
                } else {
                    self?.triggerStatusMessage = "Could not save this word. The proposal is still waiting."
                }
                self?.rebuildMenu()
            },
            onReject: { [weak self] proposal in
                GlossaryProposals.reject(proposal)
                self?.rebuildMenu()
            }
        ) {
            learningMenu.addItem(item)
        }

        let passHint = NSMenuItem(
            title: "Last pass: \(lastTeachingSummary ?? "not yet")",
            action: nil,
            keyEquivalent: ""
        )
        passHint.isEnabled = false
        learningMenu.addItem(passHint)

        learningMenu.addItem(.separator())
        for line in stats.lines {
            let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            item.isEnabled = false
            learningMenu.addItem(item)
        }

        let review = NSMenuItem(
            title: glossaryReviewInFlight ? "Reviewing…" : "Review the glossary now",
            action: #selector(reviewGlossaryNow),
            keyEquivalent: ""
        )
        review.target = self
        review.isEnabled = !glossaryReviewInFlight
        learningMenu.addItem(review)

        if let lastReviewSummary {
            let reviewHint = NSMenuItem(title: "Last review: \(lastReviewSummary)", action: nil, keyEquivalent: "")
            reviewHint.isEnabled = false
            learningMenu.addItem(reviewHint)

            let openReview = NSMenuItem(
                title: "Open review notes…",
                action: #selector(openGlossaryReview),
                keyEquivalent: ""
            )
            openReview.target = self
            learningMenu.addItem(openReview)
        }

        learningMenu.addItem(.separator())

        let editGlossary = NSMenuItem(title: "Edit glossary…", action: #selector(editGlossary), keyEquivalent: "")
        editGlossary.target = self
        learningMenu.addItem(editGlossary)

        let editRules = NSMenuItem(title: "Edit style rules…", action: #selector(editStyleRules), keyEquivalent: "")
        editRules.target = self
        learningMenu.addItem(editRules)

        let learningItem = NSMenuItem(
            title: glossaryTeachingInFlight ? "Learning: running…" : "Learning: \(stats.headline)",
            action: nil,
            keyEquivalent: ""
        )
        learningItem.submenu = learningMenu
        return learningItem
    }

    func glossaryLearningBrainMenuItem(
        defaults: UserDefaults = .standard,
        ollamaModels: [String]? = nil,
        codexModels: [String]? = nil
    ) -> NSMenuItem {
        let current = GlossaryLearningSettings.choice(defaults: defaults)
        let currentModel = GlossaryLearningSettings.model(for: current, defaults: defaults)
        let localNames = ollamaModels ?? textCorrector?.installedModels ?? []
        let codexNames = codexModels ?? codexLearningModels
        let submenu = NSMenu()

        func add(_ choice: GlossaryLearningSettings.Choice, model: String?, title: String) {
            let item = NSMenuItem(
                title: title,
                action: #selector(setGlossaryLearningBrain(_:)),
                keyEquivalent: ""
            )
            item.representedObject = [choice.rawValue, model ?? ""]
            item.target = self
            item.state = (choice == current && model == currentModel) ? .on : .off
            submenu.addItem(item)
        }

        add(.ollama, model: nil, title: "Local Ollama (Full default)")
        for model in localNames { add(.ollama, model: model, title: "Ollama: \(model)") }
        if localNames.isEmpty {
            let hint = NSMenuItem(title: "Ollama model list loading or unavailable", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            submenu.addItem(hint)
        }
        if current == .ollama, let currentModel, !localNames.contains(currentModel) {
            add(.ollama, model: currentModel, title: "Ollama: \(currentModel) (not listed)")
        }
        submenu.addItem(.separator())
        add(.claude, model: nil, title: "Claude Code (CLI default)")
        for model in ["haiku", "sonnet", "opus"] {
            add(.claude, model: model, title: "Claude: \(model.capitalized)")
        }
        let creditHint = NSMenuItem(title: "Fable omitted - background calls may use credits", action: nil, keyEquivalent: "")
        creditHint.isEnabled = false
        submenu.addItem(creditHint)
        submenu.addItem(.separator())
        add(.codex, model: nil, title: "Codex (CLI default)")
        for model in codexNames { add(.codex, model: model, title: "Codex: \(model)") }
        if codexNames.isEmpty {
            let hint = NSMenuItem(title: "Codex model list loading or unavailable", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            submenu.addItem(hint)
        }
        if current == .codex, let currentModel, !codexNames.contains(currentModel) {
            add(.codex, model: currentModel, title: "Codex: \(currentModel) (not listed)")
        }
        submenu.addItem(.separator())
        let refresh = NSMenuItem(title: "Refresh model lists", action: #selector(refreshGlossaryLearningModels), keyEquivalent: "")
        refresh.target = self
        submenu.addItem(refresh)
        let privacy = NSMenuItem(
            title: "Claude Code and Codex send raw dictation examples to cloud services.",
            action: nil,
            keyEquivalent: ""
        )
        privacy.isEnabled = false
        submenu.addItem(privacy)

        let label = submenu.items.first(where: { $0.state == .on })?.title ?? current.label
        let summary = currentModel == nil && current == .ollama ? current.label : label
        let item = NSMenuItem(title: "Learning model: \(summary)", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func setGlossaryLearningBrain(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? [String], value.count == 2,
              let choice = GlossaryLearningSettings.Choice(rawValue: value[0]) else { return }
        GlossaryLearningSettings.setChoice(choice)
        GlossaryLearningSettings.setModel(value[1].isEmpty ? nil : value[1], for: choice)
        rebuildMenu()
    }

    @objc private func refreshGlossaryLearningModels() {
        Task { [weak self] in
            guard let self else { return }
            await self.textCorrector.refreshInstalledModels()
            self.codexLearningModels = await CodexModelCatalog.fetch()
            self.rebuildMenu()
        }
    }

    func animationMenuItem() -> NSMenuItem {
        // Animation style submenu
        let animationMenu = NSMenu()
        let currentOverlayStyle = overlayController?.style ?? OverlayStyle.defaultStyle
        for style in OverlayStyle.allCases {
            let item = NSMenuItem(title: style.label, action: #selector(setOverlayStyle(_:)), keyEquivalent: "")
            item.representedObject = style.rawValue
            item.target = self
            item.state = (currentOverlayStyle == style) ? .on : .off
            animationMenu.addItem(item)
        }
        let animationItem = NSMenuItem(title: "Animation: \(currentOverlayStyle.label)", action: nil, keyEquivalent: "")
        animationItem.submenu = animationMenu
        return animationItem
    }

    /// The glow element of the Elements style. One builder, drawn in the
    /// Appearance tab; the status bar menu does not show it (20 October, the
    /// short menu).
    func glowMenuItem() -> NSMenuItem {
        let glowMenu = NSMenu()
        let current = overlayController?.glow ?? OverlayGlow.defaultGlow
        for glow in OverlayGlow.allCases {
            let item = NSMenuItem(title: glow.label, action: #selector(setOverlayGlow(_:)), keyEquivalent: "")
            item.representedObject = glow.rawValue
            item.target = self
            item.state = (current == glow) ? .on : .off
            glowMenu.addItem(item)
        }
        let glowItem = NSMenuItem(title: "Glow: \(current.label)", action: nil, keyEquivalent: "")
        glowItem.submenu = glowMenu
        return glowItem
    }

    /// The texture element of the Elements style; same shape as the glow.
    func textureMenuItem() -> NSMenuItem {
        let textureMenu = NSMenu()
        let current = overlayController?.texture ?? OverlayTexture.defaultTexture
        for texture in OverlayTexture.allCases {
            let item = NSMenuItem(title: texture.label, action: #selector(setOverlayTexture(_:)), keyEquivalent: "")
            item.representedObject = texture.rawValue
            item.target = self
            item.state = (current == texture) ? .on : .off
            textureMenu.addItem(item)
        }
        let textureItem = NSMenuItem(title: "Texture: \(current.label)", action: nil, keyEquivalent: "")
        textureItem.submenu = textureMenu
        return textureItem
    }

    /// Which brain polishes a dictation: local Ollama, or one of the owner's
    /// CLIs, whose answer lands after the paste. One builder, drawn in the
    /// Dictation tab of Settings.
    func polishBrainMenuItem() -> NSMenuItem {
        let brainMenu = NSMenu()
        let current = textCorrector?.polishBrain ?? .ollama
        for brain in TextCorrector.PolishBrain.allCases {
            let item = NSMenuItem(title: brain.label, action: #selector(setPolishBrain(_:)), keyEquivalent: "")
            item.representedObject = brain.rawValue
            item.target = self
            item.state = (current == brain) ? .on : .off
            brainMenu.addItem(item)
        }
        let brainItem = NSMenuItem(title: "Polish brain: \(current.label)", action: nil, keyEquivalent: "")
        brainItem.submenu = brainMenu
        return brainItem
    }

    func soundMenuItem() -> NSMenuItem {
        // Procedural sound feedback submenu
        let soundMenu = NSMenu()
        let currentSoundTheme = soundFeedback?.selectedTheme ?? .defaultTheme
        for theme in SoundTheme.allCases {
            let item = NSMenuItem(title: theme.label, action: #selector(setSoundTheme(_:)), keyEquivalent: "")
            item.representedObject = theme.rawValue
            item.target = self
            item.state = (currentSoundTheme == theme) ? .on : .off
            soundMenu.addItem(item)
        }
        let soundItem = NSMenuItem(title: "Sound: \(currentSoundTheme.label)", action: nil, keyEquivalent: "")
        soundItem.submenu = soundMenu
        return soundItem
    }

    func screenDimMenuItem() -> NSMenuItem {
        // Screen Dim submenu
        let dimMenu = NSMenu()

        let toggleItem = NSMenuItem(title: "Enable Dimming", action: #selector(toggleDim), keyEquivalent: "")
        toggleItem.target = self
        toggleItem.identifier = NSUserInterfaceItemIdentifier("settings.toggle")
        toggleItem.state = (screenDimmer?.dimEnabled == true) ? .on : .off
        dimMenu.addItem(toggleItem)

        dimMenu.addItem(.separator())

        // A slider rather than a list of presets: the value is continuous, and
        // the screen dims live while it is dragged, so the number is checked
        // against the actual darkness instead of being guessed.
        let currentOpacity = screenDimmer?.dimOpacity ?? 0.15
        let sliderItem = NSMenuItem()
        sliderItem.view = makeDimSliderView(opacity: currentOpacity)
        dimMenu.addItem(sliderItem)

        let dimEnabled = screenDimmer?.dimEnabled ?? false
        let dimItem = NSMenuItem(
            title: dimEnabled ? "Screen Dim: \(Int((currentOpacity * 100).rounded()))%" : "Screen Dim: OFF",
            action: nil,
            keyEquivalent: ""
        )
        dimItem.submenu = dimMenu
        return dimItem
    }

    // MARK: - Recording flow

    @objc private func handleStatusButtonEvent(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }

        let nextEvent: StatusButtonInteractionStateMachine.Event?
        switch event.type {
        case .leftMouseDown: nextEvent = .leftMouseDown
        case .leftMouseUp: nextEvent = .leftMouseUp
        case .rightMouseDown: nextEvent = .rightMouseDown
        default: nextEvent = nil
        }

        if let nextEvent {
            // `StatusButtonInteractionStateMachine` reports every menu-opening
            // transition as the same `.openMenu` effect, left-click and
            // right-click alike - it is out of scope for this task to teach
            // it a second kind of "open a menu". Which physical button
            // actually triggered this call is known right here, from the one
            // raw `NSEvent` this method already reads, so it is recorded here
            // instead and read back in `applyStatusButtonEffects(_:)` when
            // `.openMenu` arrives. A right-click always starts on
            // `.rightMouseDown` (see the state machine's own `.idle` and
            // `.pressed` cases), so this flag is correct for every path that
            // can produce `.openMenu`, including the one that comes back
            // through `handleMonitoredStatusMouseUp` after a left-click.
            pendingMenuIsRightClick = (event.type == .rightMouseDown)
            applyStatusButtonEffects(statusButtonInteraction.handle(nextEvent))
        }
    }

    private func applyStatusButtonEffects(_ effects: [StatusButtonInteractionStateMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .scheduleLongPress:
                scheduleStatusLongPress()
            case .cancelLongPress:
                cancelStatusLongPress()
            case .installMouseUpMonitors:
                installStatusMouseUpMonitors()
            case .removeMouseUpMonitors:
                removeStatusMouseUpMonitors()
            case .startRecording:
                beginRecordingSequence()
            case .stopRecording:
                stopAndTranscribe()
            case .openMenu:
                if pendingMenuIsRightClick {
                    openDeviceMenu()
                } else {
                    openStatusMenu()
                }
            }
        }
    }

    private func scheduleStatusLongPress() {
        cancelStatusLongPress()
        let timer = Timer(
            timeInterval: statusLongPressDelay,
            target: self,
            selector: #selector(statusLongPressTimerFired(_:)),
            userInfo: nil,
            repeats: false
        )
        statusPressTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    // A selector timer fires inside the status item's event-tracking loop, before mouse-up.
    @objc private func statusLongPressTimerFired(_ timer: Timer) {
        guard timer === statusPressTimer else { return }
        statusPressTimer = nil
        applyStatusButtonEffects(statusButtonInteraction.handle(.longPressElapsed))
    }

    private func cancelStatusLongPress() {
        statusPressTimer?.invalidate()
        statusPressTimer = nil
    }

    private func installStatusMouseUpMonitors() {
        guard statusLocalMouseUpMonitor == nil, statusGlobalMouseUpMonitor == nil else { return }

        statusLocalMouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            self?.handleMonitoredStatusMouseUp(screenPoint: NSEvent.mouseLocation)
            return event
        }

        statusGlobalMouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            DispatchQueue.main.async {
                self?.handleMonitoredStatusMouseUp(screenPoint: NSEvent.mouseLocation)
            }
        }
    }

    private func removeStatusMouseUpMonitors() {
        if let statusLocalMouseUpMonitor {
            NSEvent.removeMonitor(statusLocalMouseUpMonitor)
            self.statusLocalMouseUpMonitor = nil
        }
        if let statusGlobalMouseUpMonitor {
            NSEvent.removeMonitor(statusGlobalMouseUpMonitor)
            self.statusGlobalMouseUpMonitor = nil
        }
    }

    private func handleMonitoredStatusMouseUp(screenPoint: NSPoint) {
        let nextEvent: StatusButtonInteractionStateMachine.Event =
            statusButtonContainsScreenPoint(screenPoint) ? .leftMouseUp : .cancel
        applyStatusButtonEffects(statusButtonInteraction.handle(nextEvent))
    }

    private func statusButtonContainsScreenPoint(_ screenPoint: NSPoint) -> Bool {
        guard let button = statusItem.button,
              let window = button.window else { return false }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let buttonPoint = button.convert(windowPoint, from: nil)
        return button.bounds.contains(buttonPoint)
    }

    private func openStatusMenu() {
        // Rebuilt on the way open, every time. The menu holds live things - how
        // long the meeting has been running, what the trigger last said - and
        // they were computed once, when something last changed the app's state.
        // For a meeting that meant the clock was read at the instant it started
        // and never again, so it sat at 00:00 for the whole call.
        rebuildMenu()
        guard let statusMenu, let button = statusItem.button else { return }
        startMeetingClockTicking()
        defer { stopMeetingClockTicking() }
        statusMenu.popUp(
            positioning: nil,
            at: NSPoint(x: 0, y: button.bounds.height + 2),
            in: button
        )
    }

    /// The second menu the status item shows - right-click only, left-click
    /// untouched. Two things live here and nothing else for now: which real
    /// input device recording is pinned to, and the volume of the sound
    /// theme's cues and gesture confirmations. Built fresh on every open,
    /// the same reason `rebuildMenu()` rebuilds fresh on every open - a
    /// device that was just plugged in or unplugged should show up, or drop
    /// out, the next time this menu is opened.
    private func openDeviceMenu() {
        guard let button = statusItem.button else { return }
        deviceMenu().popUp(
            positioning: nil,
            at: NSPoint(x: 0, y: button.bounds.height + 2),
            in: button
        )
    }

    /// Exposed (not `private`) so a test can build this menu directly rather
    /// than simulating a real right-click `NSEvent` through a blocking
    /// `popUp` call, which is not something an automated test can do.
    func deviceMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(sectionHeader("Input Device"))
        for item in inputDeviceMenuItems() {
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(sectionHeader("Effects Volume"))
        menu.addItem(effectsVolumeMenuItem())
        return menu
    }

    /// "Automatic" - today's behaviour, whatever macOS currently calls the
    /// default input - plus every real input device Core Audio reports
    /// right now. Selecting a device pins `audioRecorder` to it by UID (see
    /// `AudioRecorder.preferredInputDeviceUID`); selecting Automatic clears
    /// the pin. Neither choice ever touches this Mac's own default input -
    /// that is the setting every other app on the machine reads, and this
    /// menu only ever affects tinyVoice's own recording.
    ///
    /// The row-building itself (`AudioInputDeviceMenuBuilder.rows`) is pure
    /// and covered by `AudioInputDevicesTests`; only the Core Audio call
    /// (`AudioInputDeviceLister.listInputDevices()`) and the `NSMenuItem`
    /// wrapping happen here, uncovered for the same reason the enumeration
    /// itself is uncovered - see that type's own doc comment.
    func inputDeviceMenuItems() -> [NSMenuItem] {
        let available = AudioInputDeviceLister.listInputDevices()
        let pinnedUID = audioRecorder?.preferredInputDeviceUID
        var items = AudioInputDeviceMenuBuilder.rows(pinnedUID: pinnedUID, available: available).map { row -> NSMenuItem in
            let item = NSMenuItem(title: row.name, action: #selector(setInputDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = row.uid
            item.state = row.isSelected ? .on : .off
            return item
        }

        // Said here, not just silently recorded on the system default - a
        // pinned device disappearing must never fail a recording, but it
        // must also never go unnoticed. See this task's own requirement,
        // "must not break recording".
        if let pinnedUID, !available.contains(where: { $0.uid == pinnedUID }) {
            let notice = NSMenuItem(
                title: "Pinned device is not connected - recording on Automatic instead",
                action: nil,
                keyEquivalent: ""
            )
            notice.isEnabled = false
            items.append(notice)
        }
        return items
    }

    func inputDeviceMenuItem() -> NSMenuItem {
        let rows = inputDeviceMenuItems()
        let submenu = NSMenu()
        for row in rows {
            submenu.addItem(row)
        }
        let selected = rows.first(where: { $0.state == .on })?.title ?? "Automatic"
        let item = NSMenuItem(title: "Input device: \(selected)", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func setInputDevice(_ sender: NSMenuItem) {
        audioRecorder?.preferredInputDeviceUID = sender.representedObject as? String
    }

    /// One slider, 0 to 100 as a percentage, for the sound theme's two cue
    /// sounds and every gesture confirmation - see
    /// `SoundFeedbackController.effectsVolume`. Zero is silence; the
    /// theme's own "Off" choice (in the left-click menu and Settings) keeps
    /// working exactly as before - this is a second way to reach quiet, not
    /// a replacement for it.
    func effectsVolumeMenuItem() -> NSMenuItem {
        let item = NSMenuItem()
        item.view = makeEffectsVolumeSliderView(volume: soundFeedback?.effectsVolume ?? EffectsVolume.defaultValue)
        return item
    }

    private func makeEffectsVolumeSliderView(volume: Float) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 44))

        let label = NSTextField(labelWithString: "Volume \(Int((volume * 100).rounded()))%")
        label.frame = NSRect(x: 20, y: 24, width: 200, height: 16)
        label.font = .menuFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        container.addSubview(label)
        effectsVolumeLabel = label

        let slider = NSSlider(
            value: Double(volume) * 100, minValue: 0, maxValue: 100, target: self,
            action: #selector(effectsVolumeSliderChanged(_:))
        )
        slider.frame = NSRect(x: 20, y: 4, width: 200, height: 20)
        slider.isContinuous = true
        container.addSubview(slider)

        return container
    }

    @objc private func effectsVolumeSliderChanged(_ sender: NSSlider) {
        let volume = Float(min(100, max(0, sender.doubleValue)) / 100)
        soundFeedback.effectsVolume = volume
        effectsVolumeLabel?.stringValue = "Volume \(Int((volume * 100).rounded()))%"
        if volume > 0 {
            // A quiet preview so the new level is heard, not just read - the
            // dim slider's own live preview does the visual equivalent.
            soundFeedback.previewSelectedTheme()
        }
    }

    /// `popUp` blocks until the menu closes, so the timer has to be added to the
    /// event-tracking run loop mode or it never fires while the menu is up.
    private func startMeetingClockTicking() {
        guard meetingCoordinator?.isRecording == true,
              meetingCoordinator?.startedAt ?? meetingStartedAt != nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshMeetingClock() }
        }
        RunLoop.current.add(timer, forMode: .eventTracking)
        meetingClockTimer = timer
    }

    private func stopMeetingClockTicking() {
        meetingClockTimer?.invalidate()
        meetingClockTimer = nil
    }

    private func refreshMeetingClock() {
        guard let item = meetingClockItem,
              let started = meetingCoordinator?.startedAt ?? meetingStartedAt else { return }
        let title = "Stop meeting  ·  \(Self.elapsedText(since: started))"
        item.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
                .foregroundColor: Self.meetingRecordTint
            ]
        )
    }

    /// A hold while the last take is still being transcribed starts nothing.
    /// Say so, but only to a key that is still down: a tap is a gesture.
    private func sayTakeStillTranscribing() {
        let pressedAt = triggerPressedAt
        DispatchQueue.main.asyncAfter(deadline: .now() + RecordingStartPolicy.busyNoticeDelay) { [weak self] in
            guard let self, self.isProcessingRecording,
                  self.triggerPressedAt != nil, self.triggerPressedAt == pressedAt else { return }
            DebugLogger.shared.log("hold ignored: a take is still being transcribed", source: "Recorder")
            let messageID = self.overlayController.showMessage("Still transcribing the last take", isListening: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.overlayController.hideMessage(messageID)
            }
        }
    }

    private func beginRecordingSequence() {
        guard meetingCoordinator?.isRecording != true else {
            // F2 (31 October): during a meeting the key asks the assistant.
            beginQuietQuestion()
            return
        }
        switch RecordingStartPolicy.decision(
            isRecording: audioRecorder.isRecording,
            isProcessing: isProcessingRecording
        ) {
        case .ignore:
            return
        case .sayBusy:
            sayTakeStillTranscribing()
            return
        case .start:
            break
        }
        guard let token = recordingStartGate.begin() else { return }

        pastePendingOnClipboard = false
        triggerStatusMessage = nil
        triggerDownAt = Date()
        textCorrector.prepareLatePolish()
        updateStatusAppearance()
        rebuildMenu()
        overlayController.show(state: .recording)
        screenDimmer.dim()
        soundFeedback.playOpenCue()

        DispatchQueue.main.asyncAfter(deadline: .now() + recordingStartDelay) { [weak self] in
            guard let self, self.recordingStartGate.startIfPending(token) else { return }
            self.startRecorderAfterCue()
        }
    }

    private func startRecorderAfterCue() {
        recordingStartedAt = Date()
        let armCallStartedAt = Date()
        let started = audioRecorder.startRecording()
        if started {
            let now = Date()
            lastRecorderArmMs = triggerDownAt.map { Int(now.timeIntervalSince($0) * 1000) } ?? -1
            let callMs = Int(now.timeIntervalSince(armCallStartedAt) * 1000)
            DebugLogger.shared.log(
                "recorder armed \(lastRecorderArmMs) ms after the key (start call \(callMs) ms, cue delay \(Int(recordingStartDelay * 1000)) ms)",
                source: "Recorder"
            )
        }
        guard started else {
            recordingStartGate.failStart()
            screenDimmer.undim()
            let messageID = overlayController.showMessage("Microphone unavailable", isListening: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                self?.overlayController.hideMessage(messageID)
            }
            return
        }
        recordingGeneration += 1
        startMetering()
        // Experimental, off by default, and deliberately downstream of the real
        // recording: it only reads copies of the file the recorder is writing.
        if let url = audioRecorder.currentRecordingURL {
            livePreview.start(recordingURL: url)
        }
    }

    private func stopAndTranscribe() {
        if quietQuestion != nil {
            endQuietQuestion()
            return
        }
        livePreview.stop()
        let recordingOverlayID = overlayController.currentDictationLayerID
        switch recordingStartGate.release() {
        case .cancelPending:
            stopMetering()
            screenDimmer.undim()
            overlayController.hide(ifCurrent: recordingOverlayID)
            return
        case .none:
            guard !isProcessingRecording else { return }
        case .stopRecording:
            break
        }

        // Undim immediately on key release — don't wait for transcription
        stopMetering()
        screenDimmer.undim()

        guard audioRecorder.isRecording else {
            overlayController.hide(ifCurrent: recordingOverlayID)
            return
        }

        let duration = recordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        recordingStartedAt = nil

        audioRecorder.stopRecording { [weak self] audioURL in
            guard let self else { return }
            // The next take starts warm - see `AudioRecorder.prepareNextTake`.
            DispatchQueue.main.async { self.audioRecorder.prepareNextTake() }
            guard let url = audioURL else {
                DispatchQueue.main.async { self.overlayController.hide(ifCurrent: recordingOverlayID) }
                return
            }
            // A stray tap on the trigger is not a failed dictation: drop it
            // without transcribing, without an error, without a Retry entry.
            guard !RecordingDurationPolicy.isStrayTap(duration: duration) else {
                DispatchQueue.main.async {
                    // A fraction of a second of nothing is not worth keeping.
                    // Tap detection lives in noteTriggerRelease(), not here.
                    self.recordingStore.discard(url)
                    self.overlayController.hide(ifCurrent: recordingOverlayID)
                }
                return
            }
            DispatchQueue.main.async { self.processRecording(url, duration: duration) }
        }
    }

    private func processRecording(
        _ url: URL,
        duration: TimeInterval = .greatestFiniteMagnitude,
        isRetry: Bool = false
    ) {
        guard !isProcessingRecording else { return }
        isProcessingRecording = true
        overlayController.show(state: .processing)
        let processingOverlayID = overlayController.currentDictationLayerID

        Task { [weak self] in
            guard let self else { return }
            var awaitingPasteResult = false
            defer { if !awaitingPasteResult { self.isProcessingRecording = false } }
            let startedAt = Date()
            do {
                let text = try await whisperEngine.transcribe(audioURL: url)
                let transcribedAt = Date()
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    // Short take with nothing in it: expected, not an error.
                    if RecordingDurationPolicy.emptyTranscriptIsExpected(duration: duration) {
                        recordingStore.markSucceeded(url)
                        overlayController.hide(ifCurrent: processingOverlayID)
                        return
                    }
                    // A retry that comes back empty again will never succeed:
                    // drop it instead of leaving a permanent Retry entry.
                    if isRetry {
                        recordingStore.markSucceeded(url)
                        triggerStatusMessage = nil
                        let messageID = overlayController.showMessage("Nothing to transcribe", isListening: false)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                            self?.overlayController.hideMessage(messageID)
                        }
                        rebuildMenu()
                        return
                    }
                    throw NSError(
                        domain: "AEDWhisper",
                        code: 30,
                        userInfo: [NSLocalizedDescriptionKey: "Transcription returned no text"]
                    )
                }

                let corrected = await textCorrector.correct(trimmed, language: whisperEngine.language)
                let correctedAt = Date()
                let pasteText = corrected.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !pasteText.isEmpty else {
                    throw NSError(
                        domain: "AEDWhisper",
                        code: 31,
                        userInfo: [NSLocalizedDescriptionKey: "Autocorrection returned no text"]
                    )
                }

                // The focus guard leaves the text on the clipboard if another
                // app takes focus before Cmd-V. Report that in the menu bar;
                // long text across the physical notch cannot be read.
                awaitingPasteResult = true
                textPaster.paste(text: pasteText) { [weak self] result in
                    guard let self else { return }
                    self.isProcessingRecording = false
                    let status = PasteDeliveryStatus.outcome(for: result)
                    self.pastePendingOnClipboard = status.pendingOnClipboard
                    self.triggerStatusMessage = status.message
                    switch result {
                    case .posted:
                        self.lastPasteAt = Date()
                        self.soundFeedback.playCloseCue()
                        self.overlayController.burst(ifCurrent: processingOverlayID, reason: "dictation pasted")
                        self.schedulePolish(for: pasteText, raw: trimmed)
                    case .focusChanged:
                        self.lastPasteAt = nil
                        self.overlayController.hide(ifCurrent: processingOverlayID, force: true)
                    case .clipboardUnavailable:
                        self.lastPasteAt = nil
                        self.overlayController.hide(ifCurrent: processingOverlayID, force: true)
                    case .keyEventUnavailable:
                        self.lastPasteAt = nil
                        self.overlayController.hide(ifCurrent: processingOverlayID, force: true)
                    case .superseded:
                        self.lastPasteAt = nil
                        self.overlayController.hide(ifCurrent: processingOverlayID, force: true)
                    }
                    let finishedAt = Date()
                    let ms: (Date, Date) -> Int = { from, to in Int(to.timeIntervalSince(from) * 1000) }
                    DebugLogger.shared.log(
                        "timing stt=\(ms(startedAt, transcribedAt))ms"
                            + " correct=\(ms(transcribedAt, correctedAt))ms"
                            + " paste=\(ms(correctedAt, finishedAt))ms"
                            + " total=\(ms(startedAt, finishedAt))ms"
                            + " chars=\(pasteText.count) delivery=\(result)"
                            + " arm=\(self.lastRecorderArmMs)ms",
                        source: "Timing"
                    )
                    self.updateStatusAppearance()
                    self.rebuildMenu()
                }
                // Teaching material: the recogniser's words next to the words
                // that were actually pasted.
                TranscriptLog.append(raw: trimmed, corrected: pasteText)
                lastPastedText = pasteText
                tapGestureDetector.reset()
                recordingStore.markSucceeded(url)
            } catch where WhisperEngine.isNothingToTranscribeError(error) {
                // Nothing was said. Not a failure, nothing to retry, nothing to
                // paste — least of all a hallucination invented from the silence.
                //
                // It is still written down. On 4 September two takes vanished
                // with no line anywhere in the log, and the only way to find
                // out why was to measure the WAV by hand: a 1.94 s hold had
                // produced 0.56 s of audio. A held key that yields nothing is
                // worth one line, and when the file is much shorter than the
                // hold, that line says so.
                let heldFor = duration
                let captured = WhisperEngine.audioDurationSeconds(url: url) ?? 0
                DebugLogger.shared.log(
                    String(format: "nothing to transcribe: held %.2fs, captured %.2fs (%@)",
                           heldFor, captured, (error as NSError).localizedDescription),
                    source: "Recording"
                )
                if heldFor - captured > 0.5 {
                    DebugLogger.shared.log(
                        String(format: "capture lost %.2fs at the start of this take", heldFor - captured),
                        source: "Recording"
                    )
                    let messageID = overlayController.showMessage("Missed the start - try again", isListening: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                        self?.overlayController.hideMessage(messageID)
                    }
                }
                recordingStore.markSucceeded(url)
                triggerStatusMessage = nil
                if heldFor - captured <= 0.5 { overlayController.hide(ifCurrent: processingOverlayID) }
                rebuildMenu()
            } catch {
                DebugLogger.shared.log("Transcription error: \(error)", source: "Recording")
                recordingStore.markFailed(url)
                triggerStatusMessage = "Retry available"
                rebuildMenu()
                soundFeedback.playErrorCue()
                // Same reasoning as the success path above: a strip the physical
                // notch cuts in half is not where anyone reads a message. The
                // menu's "Retry available" line (triggerStatusMessage, set above)
                // is the readable one.
                overlayController.hide(ifCurrent: processingOverlayID)
            }
        }
    }

    /// Two taps repeat the last paste; three run it through the full model and
    /// swap the text already on screen for the result. A single stray tap still
    /// does nothing.
    private func noteTriggerRelease() {
        let now = Date()
        let held = triggerPressedAt.map { now.timeIntervalSince($0) } ?? .greatestFiniteMagnitude
        triggerPressedAt = nil
        guard !isRefiningLastPaste else {
            tapGestureDetector.reset()
            return
        }
        switch tapGestureDetector.register(held: held, at: now) {
        case .none:
            break

        case .cancelPendingTap:
            pendingTapGestureWorkItem?.cancel()
            pendingTapGestureWorkItem = nil

        case .refineLastPaste:
            pendingTapGestureWorkItem?.cancel()
            pendingTapGestureWorkItem = nil
            DebugLogger.shared.log("triple tap detected, hold \(Int(held * 1000))ms", source: "Paste")
            refineLastPaste()

        case .awaitSingleTap:
            // Every gesture starts with the same tap, so a single tap can only be
            // acted on once the window for a second one has passed.
            scheduleTapGesture(after: RecordingDurationPolicy.windowAfter(tapCount: 1)) { [weak self] in
                self?.submitAfterSingleTap()
            }

        case .awaitDoubleTap:
            // Same reason one step later, with the longer window: a third tap
            // turns this into a refine, and it is allowed to be slow.
            DebugLogger.shared.log("double tap detected, hold \(Int(held * 1000))ms", source: "Paste")
            scheduleTapGesture(after: RecordingDurationPolicy.windowAfter(tapCount: 2)) { [weak self] in
                self?.pasteLastTranscriptAgain()
            }
        }
    }

    private func scheduleTapGesture(after delay: TimeInterval, _ body: @escaping () -> Void) {
        pendingTapGestureWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.triggerPressedAt == nil else { return }
            body()
        }
        pendingTapGestureWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// A lone tap shortly after a paste means "send it".
    private func submitAfterSingleTap() {
        pendingTapGestureWorkItem = nil
        guard let pastedAt = lastPasteAt,
              RecordingDurationPolicy.isWithinSubmitWindow(
                sincePaste: Date().timeIntervalSince(pastedAt))
        else { return }
        DebugLogger.shared.log("single tap after paste, sending Return", source: "Paste")
        guard textPaster.pressReturn() else { return }
        soundFeedback.playGesture(.submit)
        lastPasteAt = nil
    }

    /// Two taps: the same text again — for when it landed in the wrong window,
    /// or the app you meant to type into had not taken focus yet.
    private func pasteLastTranscriptAgain() {
        pendingTapGestureWorkItem = nil
        // 2 November: a double tap while a take was still being transcribed
        // (the 25 s fallback) re-pasted the previous dictation on top of the
        // wait. The gesture is for after a take, not during one.
        if isProcessingRecording {
            DebugLogger.shared.log("double tap ignored: a take is still being transcribed", source: "Paste")
            let messageID = overlayController.showMessage("Still transcribing the last take", isListening: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.overlayController.hideMessage(messageID)
            }
            return
        }
        guard let text = lastPastedText, !text.isEmpty else {
            let messageID = overlayController.showMessage("Nothing dictated yet", isListening: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.overlayController.hideMessage(messageID)
            }
            return
        }
        textPaster.paste(text: text) { [weak self] result in
            guard let self else { return }
            if result == .posted {
                self.lastPasteAt = Date()
                self.soundFeedback.playGesture(.success)
            } else {
                self.lastPasteAt = nil
            }
            // A re-paste that lands clears the "on the clipboard" mark; one
            // that fails is said in the menu bar like the first paste.
            let status = PasteDeliveryStatus.outcome(for: result)
            self.pastePendingOnClipboard = status.pendingOnClipboard
            self.triggerStatusMessage = status.message
            self.updateStatusAppearance()
            self.rebuildMenu()
            DebugLogger.shared.log("double tap re-paste: \(result), \(text.count) chars", source: "Paste")
        }
        // No impulse here. The edge-tracing one was tried on this gesture
        // first and moved to the triple tap on 30 August, because the re-paste
        // never had an impulse to begin with - there is nothing being finished
        // that would justify one, the text simply lands again.
        overlayController.hide()
    }

    /// Three taps. The last dictation goes through the full model, and
    /// the result replaces the text already sitting in the field. When the field
    /// no longer holds that text — different window, edited since, an app that
    /// exposes nothing — it is pasted instead, which is the old behaviour and
    /// still the right answer for "it landed in the wrong window".
    /// The CLI polish lands seconds after the raw paste and replaces it in
    /// place, the way the triple tap does, as long as the text is still the
    /// last thing pasted, the field still ends with it, and no new take has
    /// started. Quiet on purpose: no comet (that belongs to the triple tap),
    /// no sound; the log and the menu footer carry the outcome.
    private func schedulePolish(for pasted: String, raw: String) {
        guard textCorrector.polishBrain.isLate else { return }
        let started = Date()
        Task { [weak self] in
            guard let self else { return }
            let answer = await self.textCorrector.polishLate(pasted, language: self.whisperEngine.language)
            await MainActor.run {
                let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                let brain = self.textCorrector.polishBrain.rawValue
                guard let answer else {
                    DebugLogger.shared.log("timing polish=\(elapsed)ms brain=\(brain) delivery=nothing to change", source: "Timing")
                    return
                }
                // The paste may be anywhere before the caret by now: the owner
                // keeps typing while the CLI thinks (p50 9.9 s measured 20-30
                // October). An exact match is the only key; a take in progress
                // is the only reason to stand down, so its own paste and this
                // swap never race for the same field.
                let takeInProgress = self.recordingStartGate.isPending
                let replaced = !takeInProgress && FocusedTextReplacer.replaceLastOccurrence(pasted, with: answer.text)
                if replaced {
                    if self.lastPastedText == pasted { self.lastPastedText = answer.text }
                    TranscriptLog.append(raw: raw, corrected: answer.text)
                }
                let delivery = replaced
                    ? "replaced in place"
                    : (takeInProgress ? "a take is in progress, left as pasted" : "paste no longer in the field, left as pasted")
                DebugLogger.shared.log(
                    "timing polish=\(elapsed)ms brain=\(answer.brain) chars=\(pasted.count)>\(answer.text.count) delivery=\(delivery)",
                    source: "Timing"
                )
                self.rebuildMenu()
            }
        }
    }

    private func refineLastPaste() {
        guard let text = lastPastedText, !text.isEmpty else {
            let messageID = overlayController.showMessage("Nothing dictated yet", isListening: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.overlayController.hideMessage(messageID)
            }
            return
        }
        guard !isRefiningLastPaste else { return }
        isRefiningLastPaste = true
        // No dimming here: the text being improved is on screen and the user is
        // reading it. The overlay builds towards the burst instead.
        // No label either: the lit notch is the whole signal.
        overlayController.showRefining(message: nil)
        soundFeedback.playGesture(.refineBegin)
        let recordingGenerationAtStart = recordingGeneration

        Task { [weak self] in
            guard let self else { return }
            let started = Date()
            let refined = await self.textCorrector.refine(text, language: self.whisperEngine.language)
            await MainActor.run {
                let refiningVisible = self.overlayController.isShowingRefining
                let anotherTakeStarted = self.recordingGeneration != recordingGenerationAtStart
                self.isRefiningLastPaste = false
                let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                guard let refined, !refined.isEmpty else {
                    DebugLogger.shared.log("triple tap refine returned nothing in \(elapsed)ms", source: "Paste")
                    if refiningVisible { self.overlayController.hide(force: true) }
                    self.triggerStatusMessage = "Already clean"
                    self.rebuildMenu()
                    return
                }
                if refiningVisible { self.overlayController.burst(reason: "triple tap refine landed") }
                let replacedInPlace = FocusedTextReplacer.replaceTrailing(text, with: refined)
                let canFallbackPaste = RefinementDeliveryPolicy.allowsFallbackPaste(
                    sourceIsCurrent: self.lastPastedText == text,
                    anotherTakeStarted: anotherTakeStarted,
                    recordingPending: self.recordingStartGate.isPending
                )
                let delivery: String
                if replacedInPlace {
                    if self.lastPastedText == text { self.lastPastedText = refined }
                    if !anotherTakeStarted && !self.recordingStartGate.isPending {
                        self.lastPasteAt = Date()
                    }
                    delivery = "replaced in place"
                } else if canFallbackPaste {
                    self.textPaster.paste(text: refined, shouldPost: { [weak self] in
                        guard let self else { return false }
                        return self.recordingGeneration == recordingGenerationAtStart
                            && !self.recordingStartGate.isPending
                            && self.lastPastedText == text
                    }) { [weak self] result in
                        guard let self else { return }
                        if result == .posted && self.recordingGeneration == recordingGenerationAtStart {
                            if self.lastPastedText == text { self.lastPastedText = refined }
                            self.lastPasteAt = Date()
                        } else {
                            self.holdFinishedRefinement(refined)
                        }
                    }
                    delivery = "paste requested"
                } else {
                    self.holdFinishedRefinement(refined)
                    delivery = "held for manual copy"
                }
                TranscriptLog.append(raw: text, corrected: refined)
                DebugLogger.shared.log(
                    "triple tap refined \(text.count)→\(refined.count) chars in \(elapsed)ms, "
                        + delivery,
                    source: "Paste"
                )
                if refiningVisible { self.soundFeedback.playGesture(.refineEnd) }
            }
        }
    }

    @objc private func retryLastRecording() {
        guard !audioRecorder.isRecording, !isProcessingRecording else { return }
        guard let url = recordingStore.lastFailedRecordingURL ?? recordingStore.lastRecordingURL else { return }
        triggerStatusMessage = nil
        processRecording(url, isRetry: true)
    }

    /// Mirrors the meeting state machine onto the notch. Driven from
    /// `onStateChange` rather than from the menu action, so the summary finishing
    /// on its own also ends the violet glow with a burst.
    /// Recomputes what hangs under the notch from the four things that
    /// decide it. Called on every partial, every observation, every level
    /// change and every meeting phase change - the model is pure and cheap,
    /// and the controller ignores a state it is already showing.
    private func produceCaptureEvidence(into dir: URL) async {
        let log = { (m: String) in DebugLogger.shared.log(m, source: "CaptureEvidence") }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mic = dir.appendingPathComponent("capture-mic.wav")
        let sys = dir.appendingPathComponent("capture-system.wav")
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("capture-evidence-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let recorder = AudioRecorder(recordingStore: RecordingStore(directory: scratch))
        guard recorder.startRecording() else { log("mic failed to start"); return }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let recorded: URL? = await withCheckedContinuation { cont in recorder.stopRecording { cont.resume(returning: $0) } }
        if let recorded {
            try? FileManager.default.removeItem(at: mic)
            try? FileManager.default.copyItem(at: recorded, to: mic)
            log("wrote \(mic.path)")
        } else { log("mic produced no file") }
        let availability = SystemAudioTap.probe()
        guard availability == .available else { log("system tap unavailable: \(availability)"); return }
        let tap = SystemAudioTap()
        try? FileManager.default.removeItem(at: sys)
        do { try tap.start(writingTo: sys) } catch { log("system tap failed: \(error)"); return }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        tap.stop()
        log("wrote \(sys.path)")
        try? FileManager.default.removeItem(at: scratch)
    }

    /// F1 (31 October): the rows under the notch carry the answer to the
    /// question still on the call. A new question is asked once, in the
    /// background, through the same builder and brain the ask field uses;
    /// the answer lands in the rows when it arrives and leaves with its
    /// question.
    private func rebuildNotchObservations(modeState: AssistantModeState, observations: AssistantObservations) {
        if let request = notchAnswers.observe(observations, level: modeState.level) {
            DebugLogger.shared.log("notch answer: asking «\(request.question.prefix(80))»", source: "Assistant")
            let askedAt = Date()
            Task { [weak self] in
                guard let self else { return }
                let outcome = await self.assistantSession.ask(request.question)
                let latestModeState = await self.assistantSession.modeState
                await MainActor.run {
                    let latest = self.notchLatestObservations ?? observations
                    self.notchAnswers.record(outcome, for: request, stillOnCall: latest)
                    let elapsed = Int(Date().timeIntervalSince(askedAt) * 1000)
                    switch outcome {
                    case .answer(let answer):
                        let cited = answer.shortAnswer.filter { $0.grounding != .guess }.count
                        DebugLogger.shared.log(
                            "notch answer: \(answer.shortAnswer.count) statements, \(cited) cited, in \(elapsed) ms, held=\(self.notchAnswers.current != nil)",
                            source: "Assistant"
                        )
                    case .refused(let reason):
                        DebugLogger.shared.log("notch answer: refused (\(reason)) after \(elapsed) ms", source: "Assistant")
                    }
                    self.rebuildNotchObservations(modeState: latestModeState, observations: latest)
                    self.syncNotchAssistantPanel()
                }
            }
        }
        let target = NotchGlossKeeper.target(meetingLanguageCode: MeetingLanguageSettings.choice().explicitCode)
        if let request = notchGlosses.observe(observations, level: modeState.level, target: target) {
            DebugLogger.shared.log("notch gloss: translating «\(request.text.prefix(80))» into \(request.target)", source: "Assistant")
            let brain: MeetingBrain? = meetingBrain
            Task { [weak self] in
                let answer = try? await brain?.ask(NotchGlossKeeper.prompt(for: request), timeout: 15)
                let gloss = answer.map { ModelTextSanitizer.stripReasoning($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                await MainActor.run {
                    guard let self else { return }
                    let latest = self.notchLatestObservations ?? observations
                    self.notchGlosses.record(gloss, for: request, stillOnCall: latest)
                    DebugLogger.shared.log("notch gloss: \(gloss.map { "«\($0.prefix(80))»" } ?? "no answer")", source: "Assistant")
                    self.rebuildNotchObservations(modeState: modeState, observations: latest)
                    self.syncNotchAssistantPanel()
                }
            }
        }
        notchObservations = AssistantPanelBuilder.build(
            modeState: modeState,
            observations: observations,
            answer: notchAnswers.current?.answer,
            question: notchAnswers.current?.question,
            glosses: notchGlosses.glosses
        )
    }

    // MARK: - F2: a quiet question to the assistant during a meeting (31 October)

    private var meetingLanguageCode: String? { MeetingLanguageSettings.choice().explicitCode }

    private func beginQuietQuestion() {
        guard let startedAt = meetingCoordinator?.startedAt else { return }
        let nowMs = Int(Date().timeIntervalSince(startedAt) * 1000)
        quietQuestionTimer?.invalidate()
        quietQuestion = NotchQuietQuestion(startedAtMs: nowMs)
        soundFeedback.playOpenCue()
        notchAssistantPanel.flashHint(NotchQuietQuestionWording.listening(meetingLanguageCode), importance: 0.6)
        DebugLogger.shared.log("quiet question: listening from \(nowMs) ms", source: "Assistant")
    }

    private func endQuietQuestion() {
        guard var question = quietQuestion, let startedAt = meetingCoordinator?.startedAt else {
            quietQuestion = nil
            return
        }
        question.end(atMs: Int(Date().timeIntervalSince(startedAt) * 1000))
        quietQuestion = question
        quietQuestionTimer?.invalidate()
        quietQuestionTimer = Timer.scheduledTimer(withTimeInterval: NotchQuietQuestion.graceSeconds, repeats: false) { [weak self] _ in
            self?.finishQuietQuestion()
        }
    }

    private func finishQuietQuestion() {
        guard let question = quietQuestion else { return }
        quietQuestion = nil
        let text = question.text
        guard !text.isEmpty else {
            DebugLogger.shared.log("quiet question: nothing heard in the window", source: "Assistant")
            notchAssistantPanel.flashHint(NotchQuietQuestionWording.nothingHeard(meetingLanguageCode), importance: 0.4)
            return
        }
        DebugLogger.shared.log("quiet question: asking «\(text.prefix(80))»", source: "Assistant")
        let askedAt = Date()
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.assistantSession.ask(text)
            let modeState = await self.assistantSession.modeState
            await MainActor.run {
                let elapsed = Int(Date().timeIntervalSince(askedAt) * 1000)
                switch outcome {
                case .answer(let answer):
                    self.notchAnswers.pin(question: text, answer: answer)
                    self.pinnedAnswerTimer?.invalidate()
                    self.pinnedAnswerTimer = Timer.scheduledTimer(withTimeInterval: Self.pinnedAnswerSeconds, repeats: false) { [weak self] _ in
                        self?.notchAnswers.unpin()
                        self?.refreshNotchObservations()
                    }
                    DebugLogger.shared.log("quiet question: \(answer.shortAnswer.count) statements in \(elapsed) ms", source: "Assistant")
                case .refused(let reason):
                    DebugLogger.shared.log("quiet question: refused (\(reason)) after \(elapsed) ms", source: "Assistant")
                    self.notchAssistantPanel.flashHint(NotchQuietQuestionWording.refused(self.meetingLanguageCode), importance: 0.8)
                }
                self.refreshNotchObservations(modeState: modeState)
            }
        }
    }

    /// Rebuilds the rows under the notch from the latest observations (or
    /// none) and shows them.
    private func refreshNotchObservations(modeState: AssistantModeState? = nil) {
        let observations = notchLatestObservations ?? AssistantObservations(topic: nil, unansweredQuestions: [], contradictions: [])
        if let modeState {
            rebuildNotchObservations(modeState: modeState, observations: observations)
            syncNotchAssistantPanel()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let state = await self.assistantSession.modeState
            await MainActor.run {
                self.rebuildNotchObservations(modeState: state, observations: observations)
                self.syncNotchAssistantPanel()
            }
        }
    }

    // MARK: - F5: the card when the summary is ready (31 October)

    /// After ingestion, so the task count is the real one. The open
    /// questions are the ones still waiting when the meeting stopped.
    private func showNotchCard(for meetingID: String) {
        var tasks = 0
        if let store = try? KnowledgeStore(databaseURL: Self.assistantKnowledgeDatabaseURL()),
           let found = try? store.tasks(forMeeting: meetingID) {
            tasks = found.count
        }
        let summaryURL = MeetingStore().directory(forMeetingID: meetingID).appendingPathComponent("summary.md")
        let opening = String(((try? String(contentsOf: summaryURL, encoding: .utf8)) ?? "").prefix(400))
        let card = NotchCard(meetingID: meetingID, tasks: tasks, openQuestions: notchOpenQuestionsAtEnd,
                             language: NotchRibbonWording.language(of: opening))
        DebugLogger.shared.log(
            "notch card: \(meetingID) tasks=\(tasks) open=\(notchOpenQuestionsAtEnd) language=\(card.language)",
            source: "Assistant"
        )
        notchAssistantPanel.onCardOpened = { [weak self] meetingID in
            guard let self else { return }
            self.dismissNotchCard()
            self.showLibrary(section: .meetings)
            _ = self.meetingWindow?.selectMeeting(meetingID: meetingID)
            DebugLogger.shared.log("notch card: opened \(meetingID)", source: "Assistant")
        }
        notchCard = card
        notchCardTimer?.invalidate()
        notchCardTimer = Timer.scheduledTimer(withTimeInterval: NotchCard.holdSeconds, repeats: false) { [weak self] _ in
            self?.dismissNotchCard()
        }
        // F4: the name hints of this meeting wait their turn after the card.
        notchNameHints = NotchNameHint.hints(meetingID: meetingID, store: MeetingStore(), directory: SpeakerDirectory.load(), language: card.language)
        if !notchNameHints.isEmpty {
            DebugLogger.shared.log(
                "notch name hint: \(notchNameHints.map { "\($0.speakerID)->\($0.profileName) \(Int(($0.score * 100).rounded()))%" }.joined(separator: ", "))",
                source: "Assistant"
            )
        }
        syncNotchAssistantPanel()
    }

    private func dismissNotchCard() {
        guard notchCard != nil else { return }
        notchCard = nil
        notchCardTimer?.invalidate()
        notchCardTimer = nil
        showNextNameHint()
        syncNotchAssistantPanel()
    }

    // MARK: - F4: "це Оля?" after the card (31 October)

    private func showNextNameHint() {
        guard notchNameHint == nil, !notchNameHints.isEmpty else { return }
        let hint = notchNameHints.removeFirst()
        notchNameHint = hint
        notchAssistantPanel.onNameHintDecided = { [weak self] hint, yes in
            self?.decideNameHint(hint, yes: yes)
        }
        notchNameHintTimer?.invalidate()
        notchNameHintTimer = Timer.scheduledTimer(withTimeInterval: NotchNameHint.holdSeconds, repeats: false) { [weak self] _ in
            self?.dismissNameHint()
        }
    }

    private func decideNameHint(_ hint: NotchNameHint, yes: Bool) {
        guard notchNameHint == hint else { return }
        if yes {
            var directory = SpeakerDirectory.load()
            let store = MeetingStore()
            let embedding = store.voicePrints(for: hint.meetingID)[hint.speakerID]
            do {
                let updated = try SpeakerAssignment.assign(
                    speaker: hint.speakerID, toProfileID: hint.profileID, meetingID: hint.meetingID,
                    store: store, directory: &directory, embedding: embedding
                )
                directory.save()
                DebugLogger.shared.log("notch name hint: \(hint.speakerID) named \(hint.profileName), \(updated) lines", source: "Assistant")
            } catch {
                DebugLogger.shared.log("notch name hint: naming \(hint.speakerID) failed: \(error.localizedDescription)", source: "Assistant")
            }
        } else {
            DebugLogger.shared.log("notch name hint: \(hint.speakerID) is not \(hint.profileName), left unnamed", source: "Assistant")
        }
        dismissNameHint()
    }

    private func dismissNameHint() {
        notchNameHintTimer?.invalidate()
        notchNameHintTimer = nil
        notchNameHint = nil
        showNextNameHint()
        syncNotchAssistantPanel()
    }

    func syncNotchAssistantPanel() {
        let recording = meetingCoordinator?.isRecording == true
        if recording {
            // The questions still waiting are counted while the meeting runs;
            // the last count before it stops is "open at the end".
            notchOpenQuestionsAtEnd = notchLatestObservations?.unansweredQuestions.count ?? 0
            if notchCard != nil {
                notchCard = nil
                notchCardTimer?.invalidate()
                notchCardTimer = nil
            }
            if notchNameHint != nil || !notchNameHints.isEmpty {
                notchNameHints = []
                notchNameHint = nil
                notchNameHintTimer?.invalidate()
                notchNameHintTimer = nil
            }
        }
        if !recording, !notchTranscript.isEmpty, meetingCoordinator?.isFinalizing != true {
            // A finished meeting does not carry its lines into the next one.
            notchTranscript = []
            notchObservations = .empty
            notchAnswers.reset()
            notchGlosses.reset()
            notchLatestObservations = nil
            pinnedAnswerTimer?.invalidate()
            pinnedAnswerTimer = nil
            quietQuestionTimer?.invalidate()
            quietQuestion = nil
        }
        if !recording, let card = notchCard {
            notchAssistantPanel.present(.card(card))
            return
        }
        if !recording, let hint = notchNameHint {
            notchAssistantPanel.present(.nameHint(hint))
            return
        }
        notchAssistantPanel.present(
            NotchAssistantPanelModel.state(
                level: assistantModeState.level,
                panelEnabled: NotchAssistantPanelSettings.isVisible(),
                isRecording: recording,
                transcript: notchTranscript,
                observations: notchObservations,
                layout: NotchAssistantPanelSettings.layout()
            )
        )
    }

    private func syncMeetingOverlay() {
        let recording = meetingCoordinator?.isRecording == true
        let summarizing = meetingCoordinator?.isFinalizing == true
        syncNotchAssistantPanel()

        if recording {
            if meetingOverlayPhase != .recording {
                meetingOverlayPhase = .recording
                overlayController.showMeeting()
            }
            return
        }

        if summarizing {
            if meetingOverlayPhase != .summarizing {
                meetingOverlayPhase = .summarizing
                overlayController.showMeetingSummarizing()
            }
            return
        }

        guard meetingOverlayPhase != .idle else { return }
        let wasSummarizing = meetingOverlayPhase == .summarizing
        meetingOverlayPhase = .idle
        // The summary landing gets the same payoff as a finished refine: the
        // notch flashes and the violet comet finishes. A meeting that was merely
        // cancelled before any summary just fades out.
        if overlayController.finishMeeting(
            shouldBurst: wasSummarizing && meetingCoordinator?.lastError == nil
        ) {
            soundFeedback.playGesture(.refineEnd)
        }
    }

    /// Opens the live meeting window the moment recording starts, and tells
    /// it once recording itself has stopped - mirrors `syncMeetingOverlay`'s
    /// own shape, driven from the same `onStateChange` hook, so the window
    /// tracks the coordinator's real state rather than only the explicit
    /// "Start/Stop meeting" action (a meeting that stops on its own leaves
    /// the window exactly as accurate as one stopped from the menu).
    private func syncLiveMeetingWindow() {
        guard meetingCoordinator?.isRecording == true else {
            liveMeetingWindow?.recordingStopped()
            return
        }
        if liveMeetingWindow == nil {
            // Closed by default (30 October): the window appears only when the
            // owner asked for it in Settings, or opens it by hand during a meeting.
            guard LiveMeetingWindowSettings.opensWithMeeting() else { return }
            makeLiveMeetingWindow()
        }
        liveMeetingWindow?.meetingStarted(at: meetingStartedAt ?? Date())
    }

    private func makeLiveMeetingWindow() {
        liveMeetingWindow = LiveMeetingWindowController(rollingSummaryModel: meetingBrain, assistantSession: assistantSession)
        liveMeetingWindow?.onStopMeeting = { [weak self] in
            guard let self, self.meetingCoordinator.isRecording else { return }
            self.toggleMeetingMode()
        }
    }

    /// The Meeting settings' "Open the meeting window now": only while a
    /// meeting records, since the window has nothing to show otherwise.
    @objc private func openLiveMeetingWindowNow() {
        guard meetingCoordinator?.isRecording == true else { return }
        if liveMeetingWindow == nil { makeLiveMeetingWindow() }
        liveMeetingWindow?.meetingStarted(at: meetingStartedAt ?? Date())
    }

    @objc private func setLiveMeetingWindowOpens(_ sender: NSMenuItem) {
        LiveMeetingWindowSettings.setOpensWithMeeting(sender.tag == 1)
        rebuildMenu()
    }

    // MARK: - Meeting audio retention (31 October)

    /// Meeting tab: how long a meeting's audio stays. The digest stays
    /// forever; `audio/` goes to the Trash after the chosen months.
    func meetingAudioRetentionMenuItem(defaults: UserDefaults = .standard) -> NSMenuItem {
        let months = MeetingAudioRetentionSettings.months(defaults: defaults)
        let submenu = NSMenu()
        for choice in MeetingAudioRetentionSettings.choices {
            let item = NSMenuItem(title: MeetingAudioRetentionSettings.label(for: choice), action: #selector(setMeetingAudioRetention(_:)), keyEquivalent: "")
            item.tag = choice
            item.target = self
            item.state = months == choice ? .on : .off
            submenu.addItem(item)
        }
        let forever = NSMenuItem(title: "Forever", action: #selector(setMeetingAudioRetention(_:)), keyEquivalent: "")
        forever.tag = 0
        forever.target = self
        forever.state = months == nil ? .on : .off
        submenu.addItem(forever)
        let item = NSMenuItem(title: "Keep recordings: \(MeetingAudioRetentionSettings.label(for: months))", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    // MARK: - F3: tasks to Reminders (31 October)

    /// Meeting tab: whether a meeting's new tasks go to a "tinyVoice" list
    /// in Reminders. Off by default; Reminders asks for access on first use.
    func meetingRemindersMenuItem(defaults: UserDefaults = .standard) -> NSMenuItem {
        let on = MeetingRemindersSettings.isOn(defaults: defaults)
        let submenu = NSMenu()
        let send = NSMenuItem(title: "Send new tasks to Reminders", action: #selector(setMeetingReminders(_:)), keyEquivalent: "")
        send.tag = 1
        send.target = self
        send.state = on ? .on : .off
        submenu.addItem(send)
        let keep = NSMenuItem(title: "Keep them in the Library only", action: #selector(setMeetingReminders(_:)), keyEquivalent: "")
        keep.tag = 0
        keep.target = self
        keep.state = on ? .off : .on
        submenu.addItem(keep)
        let item = NSMenuItem(title: "Tasks to Reminders: \(on ? "on" : "off")", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func setMeetingReminders(_ sender: NSMenuItem) {
        MeetingRemindersSettings.setOn(sender.tag == 1)
        rebuildMenu()
    }

    /// After ingestion, so the tasks are the stored ones. Silent when off.
    private func exportTasksToReminders(meetingID: String) async {
        guard MeetingRemindersSettings.isOn() else { return }
        guard let store = try? KnowledgeStore(databaseURL: Self.assistantKnowledgeDatabaseURL()),
              let tasks = try? store.tasks(forMeeting: meetingID) else { return }
        let report = await RemindersExport.export(tasks: tasks, meetingID: meetingID, writer: EventKitRemindersWriter())
        DebugLogger.shared.log(
            "reminders: \(meetingID) exported=\(report.exported) skipped=\(report.skipped) denied=\(report.denied) failure=\(report.failure ?? "none")",
            source: "Knowledge"
        )
        if report.denied {
            triggerStatusMessage = "Reminders access was declined; tasks stay in the Library"
            rebuildMenu()
        }
    }

    @objc private func setMeetingAudioRetention(_ sender: NSMenuItem) {
        MeetingAudioRetentionSettings.setMonths(sender.tag > 0 ? sender.tag : nil)
        rebuildMenu()
        sweepMeetingAudio(reason: "setting changed")
    }

    /// The sweep runs at launch and once a day after that.
    private func scheduleMeetingAudioRetention() {
        sweepMeetingAudio(reason: "launch")
        let timer = Timer.scheduledTimer(withTimeInterval: 86_400, repeats: true) { [weak self] _ in
            self?.sweepMeetingAudio(reason: "daily")
        }
        timer.tolerance = 3_600
        meetingAudioRetentionTimer = timer
    }

    /// Off the main thread, and never while a meeting records: a chunk
    /// being written must not sit under a folder on its way to the Trash.
    private func sweepMeetingAudio(reason: String) {
        guard let months = MeetingAudioRetentionSettings.months() else {
            DebugLogger.shared.log("retention \(reason): recordings are kept forever", source: "Retention")
            return
        }
        guard meetingCoordinator?.isRecording != true else {
            DebugLogger.shared.log("retention \(reason): a meeting is recording, sweep postponed", source: "Retention")
            return
        }
        let root = meetingCoordinator?.rootDirectory
        DispatchQueue.global(qos: .utility).async {
            let store = root.map { MeetingStore(rootDirectory: $0) } ?? MeetingStore()
            let report = MeetingAudioRetention.sweep(store: store, months: months)
            DebugLogger.shared.log("retention \(reason): \(report.summary)", source: "Retention")
            for meetingID in report.failed {
                DebugLogger.shared.log("retention: could not retire \(meetingID)", source: "Retention")
            }
        }
    }

    /// One builder for the live window's switch, drawn in the Meeting tab.
    func liveMeetingWindowMenuItem() -> NSMenuItem {
        let opens = LiveMeetingWindowSettings.opensWithMeeting()
        let windowMenu = NSMenu()
        let withMeeting = NSMenuItem(title: "Opens with every meeting", action: #selector(setLiveMeetingWindowOpens(_:)), keyEquivalent: "")
        withMeeting.tag = 1
        withMeeting.target = self
        withMeeting.state = opens ? .on : .off
        windowMenu.addItem(withMeeting)
        let closed = NSMenuItem(title: "Stays closed; open it from here", action: #selector(setLiveMeetingWindowOpens(_:)), keyEquivalent: "")
        closed.tag = 0
        closed.target = self
        closed.state = opens ? .off : .on
        windowMenu.addItem(closed)
        windowMenu.addItem(.separator())
        let openNow = NSMenuItem(title: "Open the meeting window now", action: #selector(openLiveMeetingWindowNow), keyEquivalent: "")
        openNow.target = self
        openNow.isEnabled = meetingCoordinator?.isRecording == true
        windowMenu.addItem(openNow)
        let item = NSMenuItem(title: "Meeting window: \(opens ? "opens with a meeting" : "stays closed")", action: nil, keyEquivalent: "")
        item.submenu = windowMenu
        return item
    }

    @objc private func toggleMeetingMode() {
        guard !audioRecorder.isRecording, !isProcessingRecording else {
            triggerStatusMessage = "Finish the current dictation before Meeting Mode"
            rebuildMenu()
            return
        }
        if meetingCoordinator.isRecording {
            meetingStartedAt = nil
            meetingCoordinator.stop()
            triggerStatusMessage = "Finishing meeting"
            // The dictation trigger's own close cue, reused rather than a
            // new sound invented for this - the only surface that closed a
            // meeting without any audible confirmation before now was the
            // keyboard shortcut, since a menu click is its own feedback.
            soundFeedback.playCloseCue()
        } else if meetingCoordinator.start() {
            meetingStartedAt = Date()
            triggerStatusMessage = "Meeting Mode records local 30-second chunks"
            soundFeedback.playGesture(.refineBegin)
            soundFeedback.playOpenCue()
        } else {
            triggerStatusMessage = meetingCoordinator.lastError ?? "Meeting Mode could not start"
        }
        updateStatusAppearance()
        rebuildMenu()
    }



    /// Reopens the live meeting window if it was closed while a meeting
    /// keeps recording - the menu item this backs only appears while
    /// recording (see `appendActions`), so `liveMeetingWindow` is already
    /// non-nil by the time this can be invoked; the guard is only for the
    /// same defensive reason every other `@objc` opener in this file has one.
    @objc private func openLiveMeeting() {
        liveMeetingWindow?.show()
    }


    /// Opens the one browsing window, on whichever section was last used.
    ///
    /// The four controllers are built here and handed over, so each one has
    /// exactly one host. That matters: a controller asked to build both its
    /// own panel and a hosted view rebinds its shared table and page
    /// properties to the second view tree, leaving the first silently stale.
    /// Nothing calls `show()` on these four any more, and the cross-links
    /// between them switch sections rather than opening windows - which is
    /// also the behaviour a person expects, since "Voices for this meeting"
    /// was never a request for a second window.
    /// The menu action. Separate from `openLibrary(section:)` because an
    /// Objective-C selector cannot carry a Swift enum, and the menu needs a
    /// selector.
    @objc private func openLibrary() {
        showLibrary(section: nil)
    }

    /// Cmd-, and the menu's own "Settings…" item both land here - the
    /// keyEquivalent on that item is what makes Cmd-, work, since this app
    /// has no main menu bar to hang a standard Preferences item off (see
    /// `Info.plist`'s `LSUIElement`). Built once and kept: its controls are
    /// rebuilt fresh from the live objects on every `refresh()`, so nothing
    /// about the window itself needs to be recreated to stay current.
    @objc private func openSettings() {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(appDelegate: self)
        }
        settingsWindowController?.showWindow()
    }

    @objc private func openAbout() {
        if aboutWindowController == nil {
            aboutWindowController = AboutWindowController()
        }
        aboutWindowController?.showWindow()
    }

    private func showLibrary(section: LibraryWindowController.Section?) {
        if libraryWindow == nil {
            let meetings = meetingWindow ?? MeetingWindowController()
            meetingWindow = meetings
            let knowledge = knowledgeWindow ?? KnowledgeWindowController()
            knowledgeWindow = knowledge
            let memory = memoryWindow ?? MemoryWindowController(engine: whisperEngine, corrector: textCorrector)
            memoryWindow = memory
            let voices = speakerWindow ?? SpeakerNamingWindowController()
            speakerWindow = voices

            meetings.openVoices = { [weak self] meetingID in
                guard let self else { return }
                let store = MeetingStore()
                voices.configure(
                    meetingID: meetingID,
                    store: store,
                    embeddings: store.voicePrints(for: meetingID)
                )
                self.libraryWindow?.show(section: .voices)
            }
            Self.wireMeetingNavigation(knowledge: knowledge, meetings: meetings) { [weak self] in
                self?.libraryWindow?.show(section: .meetings)
            }
            meetings.transcribeAgain = { [weak self, weak meetings] meetingID in
                guard let self else { return }
                guard self.meetingCoordinator.reprocess(meetingID: meetingID) else {
                    meetings?.transcribeAgainDidFinish(meetingID: meetingID,
                        message: self.meetingCoordinator.lastError ?? "Meeting retry is unavailable", failed: true)
                    return
                }
                self.triggerStatusMessage = "Transcribing meeting again"
                self.rebuildMenu()
            }

            // Voices opens on the most recent meeting with the voice prints
            // heard in it, so the review has something to compare against.
            // Without them every row can only ever say it has no idea who
            // this is.
            let store = MeetingStore()
            let latest = store.latestMeetingID()
            voices.configure(
                meetingID: latest,
                store: store,
                embeddings: latest.map { store.voicePrints(for: $0) } ?? [:]
            )

            libraryWindow = LibraryWindowController(sections: [
                .meetings: meetings,
                .knowledge: knowledge,
                .memory: memory,
                .voices: voices
            ])
        }
        libraryWindow?.show(section: section)
    }

    static func wireMeetingNavigation(
        knowledge: KnowledgeWindowController,
        meetings: MeetingWindowController,
        showMeetings: @escaping () -> Void
    ) {
        knowledge.openMeeting = { [weak meetings] meetingID in
            showMeetings()
            _ = meetings?.selectMeeting(meetingID: meetingID)
        }
    }


    private func startMetering() {
        meterTimer?.invalidate()
        meterTimer = Timer.scheduledTimer(timeInterval: 1.0 / 30.0,
                                          target: self,
                                          selector: #selector(updateMeter),
                                          userInfo: nil,
                                          repeats: true)
        if let meterTimer {
            RunLoop.main.add(meterTimer, forMode: .common)
        }
    }

    private func stopMetering() {
        meterTimer?.invalidate()
        meterTimer = nil
        overlayController.update(level: 0)
    }

    @objc private func updateMeter() {
        overlayController.update(level: audioRecorder.inputLevel())
    }

    // MARK: - Permissions

    private func requestMicrophoneAccess() {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            if !granted {
                DispatchQueue.main.async { self.showMicAlert() }
            }
        }
    }

    private func checkAccessibility() {
        if !AXIsProcessTrusted() {
            // Prompt the system dialog
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            AXIsProcessTrustedWithOptions(opts)
            // Also rebuild menu after a short delay (dialog may have been shown)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.rebuildMenu() }
            // Check with exponential backoff (3s → 6s → 12s → 30s → 60s cap)
            scheduleAccessibilityCheck(interval: 3)
        }
    }

    private func scheduleAccessibilityCheck(interval: TimeInterval) {
        Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            guard let self else { return }
            DispatchQueue.main.async {
                self.rebuildMenu()
                if AXIsProcessTrusted() { return }
                self.scheduleAccessibilityCheck(interval: min(interval * 2, 60))
            }
        }
    }

    @objc private func setTriggerKey(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let trigger = TriggerKey(rawValue: raw) {
            hotkeyManager?.triggerKey = trigger
        }
        rebuildMenu()
    }

    @objc private func beginLearningTrigger() {
        let didBegin = hotkeyManager?.beginLearningTrigger() == true
        handleTriggerLearningEvent(.beginRequested(tapActive: didBegin))
    }

    /// Starts capturing the next key combination for the Meeting shortcut.
    /// Unlike `beginLearningTrigger()` this does not run through
    /// `TriggerLearningStateMachine` - that machine dims the screen and
    /// shows the recording overlay, both about dictation state the meeting
    /// shortcut has nothing to do with - so feedback here is just the status
    /// line, via `onMeetingToggleLearned`/`onMeetingToggleLearningCancelled`.
    @objc private func beginLearningMeetingToggle() {
        if hotkeyManager?.beginLearningMeetingToggle() == true {
            triggerStatusMessage = "Press a key combination for the Meeting shortcut"
        }
        rebuildMenu()
    }

    private func handleTriggerLearningEvent(_ event: TriggerLearningStateMachine.Event) {
        applyTriggerLearningEffects(triggerLearningState.handle(event))
    }

    private func applyTriggerLearningEffects(_ effects: [TriggerLearningStateMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .clearStatusMessage:
                cancelTriggerLearningFeedback()
                triggerStatusMessage = nil
            case .dim:
                screenDimmer.dim()
            case .undim:
                screenDimmer.undim()
            case .showPrompt:
                overlayController.showMessage("Press any key", isListening: true)
            case .showLearned(let label):
                showLearnedTriggerFeedback(label)
            case .hideOverlay:
                cancelTriggerLearningFeedback()
                overlayController.hide()
            case .startTimeout:
                startTriggerLearningTimeout()
            case .cancelTimeout:
                cancelTriggerLearningTimeout()
            case .rebuildMenu:
                rebuildMenu()
            }
        }
    }

    private func startTriggerLearningTimeout() {
        cancelTriggerLearningTimeout()
        triggerLearningTimer = Timer.scheduledTimer(withTimeInterval: triggerLearningTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hotkeyManager?.cancelLearningTrigger(reason: .timeout)
            }
        }
        if let triggerLearningTimer {
            RunLoop.main.add(triggerLearningTimer, forMode: .common)
        }
    }

    private func cancelTriggerLearningTimeout() {
        triggerLearningTimer?.invalidate()
        triggerLearningTimer = nil
    }

    private func cancelTriggerLearningFeedback() {
        triggerMessageResetWorkItem?.cancel()
        triggerMessageResetWorkItem = nil
        triggerOverlayHideWorkItem?.cancel()
        triggerOverlayHideWorkItem = nil
    }

    private func showLearnedTriggerFeedback(_ label: String) {
        cancelTriggerLearningFeedback()
        triggerStatusMessage = "Trigger set: \(label)"
        let messageID = overlayController.showMessage("Trigger: \(label)", isListening: false)

        let clearMessage = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.triggerStatusMessage = nil
            self.rebuildMenu()
        }
        triggerMessageResetWorkItem = clearMessage
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: clearMessage)

        let hideOverlay = DispatchWorkItem { [weak self] in
            self?.overlayController.hideMessage(messageID)
        }
        triggerOverlayHideWorkItem = hideOverlay
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: hideOverlay)
    }

    @objc private func setTranscriptionModel(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let model = TranscriptionModel(rawValue: raw) {
            whisperEngine?.selectedModel = model
            Task {
                await whisperEngine.initialize()
                await whisperEngine.warmUpFallback()
            }
        }
        rebuildMenu()
    }

    @objc private func setLanguage(_ sender: NSMenuItem) {
        if let code = sender.representedObject as? String {
            whisperEngine?.language = code == "auto" ? nil : code
        }
        rebuildMenu()
    }



    @objc private func setDictationMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = DictationMode(rawValue: raw) else { return }
        textCorrector.glossaryEnabled = mode.glossaryEnabled
        textCorrector.isEnabled = mode.modelEnabled
        if mode.modelEnabled { textCorrector.modelTier = mode.modelTier }
        UserDefaults.standard.synchronize()
        rebuildMenu()
        if mode.modelEnabled {
            Task { [weak self] in
                await self?.textCorrector.warmUp()
                await MainActor.run { self?.rebuildMenu() }
            }
        }
    }

    @objc private func warmUpCorrector() {
        Task { [weak self] in
            await self?.textCorrector.warmUp()
            await MainActor.run { self?.rebuildMenu() }
        }
    }

    /// Opens the hand-written rules file. The learned one sits next to it and is
    /// rewritten on every pass, so this is the copy worth editing.
    /// Binds a model to one tier. The rung the user is on does not change, so
    /// picking a different quick model never silently turns the model stage on.
    @objc private func setTierModel(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        let parts = raw.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, let tier = TextCorrector.ModelTier(rawValue: parts[0]) else { return }
        textCorrector.setModel(parts[1], for: tier)
        UserDefaults.standard.synchronize()
        rebuildMenu()
        if textCorrector.isEnabled, textCorrector.modelTier == tier {
            Task { [weak self] in
                await self?.textCorrector.warmUp()
                await MainActor.run { self?.rebuildMenu() }
            }
        }
    }

    /// Moves the assistant's level to exactly what was picked -
    /// `AssistantSession.setLevel(_:)` never raises or lowers past that
    /// (see `AssistantModes.swift`, "Raising is explicit, taking away is
    /// not a separate mechanism"). `assistantModeState` is read back from
    /// the actor afterward rather than assumed, so the menu's next draw is
    /// never out of sync with what was actually stored.
    @objc private func toggleNotchAssistantPanel(_ sender: NSMenuItem) {
        NotchAssistantPanelSettings.setVisible(!NotchAssistantPanelSettings.isVisible())
        syncNotchAssistantPanel()
        rebuildMenu()
    }

    @objc private func setAssistantLevel(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let level = AssistantLevel(rawValue: raw) else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.assistantSession.setLevel(level)
            let state = await self.assistantSession.modeState
            await MainActor.run {
                self.assistantModeState = state
                self.rebuildMenu()
                self.syncNotchAssistantPanel()
            }
        }
    }

    /// Toggles whether the notch overlay also surfaces the assistant's
    /// observations - a display preference, not part of the permission
    /// model, so unlike `setAssistantLevel(_:)` this never asks C2
    /// anything and can never be refused. See `AssistantModes.swift`'s own
    /// doc comment, "Hints in the notch are a display setting, not a
    /// level".
    
    private func makeDimSliderView(opacity: Double) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 44))

        let label = NSTextField(labelWithString: "Dim \(Int((opacity * 100).rounded()))%")
        label.frame = NSRect(x: 20, y: 24, width: 200, height: 16)
        label.font = .menuFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        container.addSubview(label)
        dimPercentLabel = label

        let slider = NSSlider(value: opacity * 100, minValue: 1, maxValue: 100, target: self,
                              action: #selector(dimSliderChanged(_:)))
        slider.frame = NSRect(x: 20, y: 4, width: 200, height: 20)
        slider.isContinuous = true
        container.addSubview(slider)

        return container
    }

    @objc private func dimSliderChanged(_ sender: NSSlider) {
        let opacity = min(1, max(0.01, sender.doubleValue / 100))
        screenDimmer.dimOpacity = opacity
        dimPercentLabel?.stringValue = "Dim \(Int((opacity * 100).rounded()))%"
        screenDimmer.previewOpacity(opacity)
        dimPreviewEndWorkItem?.cancel()
        // The preview follows the drag and clears shortly after it stops, so the
        // screen never stays dark because a menu was left open.
        let work = DispatchWorkItem { [weak self] in self?.screenDimmer.endPreview() }
        dimPreviewEndWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    @objc private func toggleLoginItem() {
        LoginItem.setEnabled(!LoginItem.isEnabled)
        rebuildMenu()
    }

    /// A full relaunch, not an in-place reset: the stuck-mic state lives across
    /// the recorder, the Core ML engine and the event tap, and recreating them
    /// piecemeal has to be proven for each layer. A fresh process is proven.
    @objc private func restartApp() {
        DebugLogger.shared.log("manual restart requested", source: "App")
        let bundlePath = Bundle.main.bundlePath
        let relauncher = Process()
        relauncher.executableURL = URL(fileURLWithPath: "/bin/sh")
        relauncher.arguments = ["-c", "sleep 0.6; /usr/bin/open \"\(bundlePath)\""]
        try? relauncher.run()
        NSApp.terminate(nil)
    }

    @objc private func toggleLivePreview() {
        livePreview.isEnabled.toggle()
        if !livePreview.isEnabled { livePreview.stop() }
        rebuildMenu()
    }

    @objc private func editStyleRules() {
        let url = StyleRules.manualURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let seed = """
            # One rule per line. These are yours — the app never rewrites this file.
            # What it learns by itself lives in style-rules.txt next to this one.

            """
            try? Data(seed.utf8).write(to: url)
        }
        NSWorkspace.shared.open(url)
    }

    @objc private func editGlossary() {
        let url = TermFixer.glossaryURL
        if !FileManager.default.fileExists(atPath: url.path) {
            TermFixer.writeDefaultGlossary()
        }
        NSWorkspace.shared.open(url)
        textCorrector.reloadGlossary()
    }

    @objc private func setOverlayStyle(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let style = OverlayStyle(rawValue: raw) {
            overlayController.style = style
        }
        rebuildMenu()
    }

    @objc private func setPolishBrain(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let brain = TextCorrector.PolishBrain(rawValue: raw) {
            textCorrector.polishBrain = brain
            DebugLogger.shared.log("polish brain set to \(brain.rawValue)", source: "Correct")
        }
        rebuildMenu()
    }

    @objc private func setOverlayGlow(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let glow = OverlayGlow(rawValue: raw) {
            overlayController.glow = glow
        }
        rebuildMenu()
    }

    @objc private func setOverlayTexture(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let texture = OverlayTexture(rawValue: raw) {
            overlayController.texture = texture
        }
        rebuildMenu()
    }

    @objc private func setSoundTheme(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let theme = SoundTheme(rawValue: raw) {
            soundFeedback.selectTheme(theme, preview: true)
        }
        rebuildMenu()
    }

    @objc private func toggleDim() {
        screenDimmer.dimEnabled.toggle()
        rebuildMenu()
    }

    @objc private func setDimOpacity(_ sender: NSMenuItem) {
        if let opacity = sender.representedObject as? Double {
            screenDimmer.dimOpacity = opacity
        }
        rebuildMenu()
    }

    // One-tap fix: try to reactivate tap, if not trusted — open Settings + prompt
    @objc private func fixAccessibility() {
        if AXIsProcessTrusted() {
            // Already trusted but tap failed — just reactivate
            let ok = hotkeyManager?.setupTap() ?? false
            if !ok {
                // Still failing — must re-add in Settings (binary changed)
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                AXIsProcessTrustedWithOptions(opts)
                NSWorkspace.shared.open(
                    URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
        } else {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            AXIsProcessTrustedWithOptions(opts)
            NSWorkspace.shared.open(
                URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.rebuildMenu() }
    }

    private func showMicAlert() {
        let alert = NSAlert()
        alert.messageText = "Microphone Access Required"
        alert.informativeText = "Open System Settings → Privacy & Security → Microphone and enable tinyVoice."
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(
                URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        }
    }
}
