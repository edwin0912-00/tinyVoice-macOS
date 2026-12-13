import AppKit
import AVFoundation

// MARK: - Consent state

/// What is actually being captured while a meeting records - the answer
/// this window's header states in plain words, because "microphone" and
/// "microphone and system audio" are very different things to consent to.
///
/// Used to be computed once per meeting and never again - a person watching
/// a call that outlived a permission change, or a system-audio lane that
/// stopped working partway through, went on reading the header's first
/// answer for the rest of the call. `LiveMeetingWindowController` now asks
/// again every `MeetingRecorder.chunkDuration` while a meeting runs (see
/// `updateClock()`'s own doc comment) - the same cadence
/// `MeetingRecorder.probeSystemAudioLane()`'s own doc comment already treats
/// as cheap enough to repeat for the identical underlying check
/// (`SystemAudioTap.probe()` briefly creates and destroys a real Core Audio
/// tap), just not once a second. `MeetingRecorder` itself is read-only for
/// this change and exposes no state of its own system lane, so this keeps
/// asking the same underlying, side-effect-free question independently
/// rather than reaching into it.
struct MeetingConsentState: Equatable {
    let microphoneActive: Bool
    let systemAudioActive: Bool
    /// Why the system-audio lane is not active right now, in words a person
    /// would say rather than `SystemAudioTap.TapAvailability`'s own case
    /// names - `nil` exactly when `systemAudioActive` is `true`, since there
    /// is nothing to explain then.
    let systemAudioUnavailableReason: String?

    /// `systemAudioUnavailableReason` defaults to `nil` (a plain `let` with
    /// a default value is not, on its own, enough to make Swift's
    /// synthesized memberwise initializer accept an override for it - hence
    /// this explicit one) so every existing two-argument call site,
    /// including every one already in `LiveMeetingWindowControllerTests`,
    /// keeps reading as a plain "nothing to say" state.
    init(microphoneActive: Bool, systemAudioActive: Bool, systemAudioUnavailableReason: String? = nil) {
        self.microphoneActive = microphoneActive
        self.systemAudioActive = systemAudioActive
        self.systemAudioUnavailableReason = systemAudioUnavailableReason
    }

    /// The sentence the header shows. Never collapses the two lanes into a
    /// generic "recording" - that is exactly the ambiguity a consent
    /// indicator must not have. The inactive-system-audio case is the one
    /// this file's own gap used to leave silent: before 4 September it read
    /// as a flat "Recording microphone", the same sentence a person would
    /// see whether the other side of the call was never going to be heard
    /// (no permission) or the lane had simply given up mid-call - either
    /// way, nothing said why.
    var recordingDescription: String {
        switch (microphoneActive, systemAudioActive) {
        case (true, true): return "Recording microphone and system audio"
        case (true, false):
            guard let systemAudioUnavailableReason else { return "Recording microphone" }
            return "Recording microphone only - \(systemAudioUnavailableReason)"
        case (false, true): return "Recording system audio"
        case (false, false): return "Not recording"
        }
    }

    /// The mic is always on the instant a meeting is recording at all - see
    /// CLAUDE.md, "the microphone is the user, by definition" - so this is
    /// the one state a caller reaches for the common case, probing only
    /// for whether the system lane is also live right now.
    static func current(recording: Bool) -> MeetingConsentState {
        guard recording else {
            return MeetingConsentState(microphoneActive: false, systemAudioActive: false)
        }
        let availability = SystemAudioTap.probe()
        return MeetingConsentState(
            microphoneActive: true,
            systemAudioActive: availability == .available,
            systemAudioUnavailableReason: Self.plainWordReason(for: availability)
        )
    }

    /// `SystemAudioTap.TapAvailability` in its own vocabulary
    /// (`permissionDenied`, `unsupported(String)` carrying a raw `OSStatus`)
    /// is exactly what this window must never show a person - see this
    /// file's own "plain words, not engineering vocabulary" rule. `nil` for
    /// `.available`: a working lane needs no explanation.
    private static func plainWordReason(for availability: SystemAudioTap.TapAvailability) -> String? {
        switch availability {
        case .available:
            return nil
        case .permissionDenied:
            return "turn on Screen Recording access to also capture the other side of the call"
        case .unsupported:
            return "this Mac cannot capture the other side of the call right now"
        }
    }
}

// MARK: - Transcript model

/// The live window's own transcript: what streamed partials build up into
/// while a meeting runs, and what gets swapped, in one step, for the real
/// thing once the final pass has written it.
///
/// Model only, no AppKit - `LiveMeetingWindowController` is the only thing
/// that draws it, mirroring `MeetingBrowser`'s own "model only" split from
/// `MeetingWindowController`. `@MainActor` because everything that drives
/// it (a partial callback, meeting start/stop) already runs on the main
/// actor, same as `MeetingCoordinator` itself.
@MainActor
/// Whether the live meeting window opens by itself when a meeting starts.
/// Closed by default since 30 October, the owner: "оцей вікно не дуже
/// гарно виглядає ... по стандарту його не активовуємо поки що ... зараз
/// воно не вирішує жодного питання і не допомагає". The window can still
/// be opened from the Meeting settings while a meeting records; what it
/// should look like and do is the next design pass, not a default.
enum LiveMeetingWindowSettings {
    static let key = "meeting.liveWindow.opensWithMeeting.v1"

    static func opensWithMeeting(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? false
    }

    static func setOpensWithMeeting(_ opens: Bool, defaults: UserDefaults = .standard) {
        defaults.set(opens, forKey: key)
    }
}

final class LiveMeetingTranscriptModel {
    private(set) var lines: [MeetingSegment] = []
    /// Set by `showFinal`. Once true, `appendPartial` is a no-op: a
    /// straggling partial that resolves after the meeting's real
    /// transcript is already showing must never reappear underneath it -
    /// the same "never delivered late" rule `LiveTranscript.stop()` itself
    /// already guarantees for the callback this model is fed through, kept
    /// here too since a caller could in principle feed this model directly.
    private(set) var isFinal = false

    /// A streamed partial landing mid-meeting. Kept in `startMs` order
    /// (ties broken by `segmentID`, matching `MeetingCoordinator.dialogue`'s
    /// own sort key) rather than plain arrival order: the mic and system
    /// lanes stream independently, so one lane's window can resolve
    /// slightly after the other lane's later window already has, and the
    /// transcript must still read top-to-bottom by when it was said, not by
    /// when the recogniser happened to finish.
    func appendPartial(_ segment: MeetingSegment) {
        guard segment.isPartial, !isFinal else { return }
        if let index = lines.firstIndex(where: { $0.segmentID == segment.segmentID }) {
            lines[index] = segment
        } else { lines.append(segment) }
        lines.sort { ($0.startMs, $0.segmentID) < ($1.startMs, $1.segmentID) }
    }

    /// The meeting is over and its real segments are on disk: every
    /// streamed partial is replaced by the final transcript in one step.
    /// `segments` need not already be sorted - this sorts them the same
    /// way `appendPartial` keeps its own lines sorted, so the two never
    /// read in a different order depending on which path produced them.
    func showFinal(_ segments: [MeetingSegment]) {
        lines = segments.sorted { ($0.startMs, $0.segmentID) < ($1.startMs, $1.segmentID) }
        isFinal = true
    }

    /// Back to empty, ready for the next meeting - called when a new one
    /// starts, so a window kept open (or reopened) across meetings never
    /// shows the previous meeting's lines first.
    func reset() {
        lines = []
        isFinal = false
    }
}

// MARK: - Window

/// Opens the moment a meeting starts and shows the call as it happens: the
/// transcript growing live, newest at the bottom, in the same conversation
/// shape the Meetings window uses. `You` is always the meeting violet; the
/// live system-lane speaker is the bare `Speaker`, no number - live audio
/// has no diarizer, and the final pass may find a different count of voices
/// entirely (see `LiveTranscript.systemLaneLabel`'s own doc comment).
/// Partial lines render dimmer and in italic, so they read as provisional
/// without needing extra chrome; once the meeting ends they are replaced by
/// the real, diarized transcript in one step (`meetingFinalized`).
///
/// A second, independent visible signal that a meeting is recording,
/// alongside the menu bar icon that already turns violet
/// (`AppDelegate.updateStatusAppearance`) - see this window's header for
/// what it adds and why. Model-level logic lives in
/// `MeetingConsentState`/`LiveMeetingTranscriptModel` above, exercised
/// directly by `LiveMeetingWindowControllerTests` with no window involved,
/// same split as `MeetingBrowser`/`MeetingWindowController`.
///
/// Keep it plain. This is a beta.
@MainActor
final class LiveMeetingWindowController: NSObject {

    /// Rewritten 4 September: "the mic lane" is engineering vocabulary - a
    /// person watching this window is not a developer, and reads it as
    /// their own microphone. Named constants rather than inline literals in
    /// `buildPanel()` so `LiveMeetingLaneVisibilityTests` can assert on the
    /// exact wording without building a real `NSPanel` - this file's own
    /// tests never do, on purpose (see the type's own doc comment, "no
    /// window involved").
    static let headphonesHintText = "Wear headphones so your microphone only hears you."
    /// Rewritten 4 September alongside `headphonesHintText`: "provisional"
    /// is a word a transcript uses about itself, not a word a person uses
    /// about what they are reading.
    static let partialLinesHintText = "These lines can still change until the meeting ends."

    private(set) var panel: NSPanel?
    private var dotView: NSView!
    private var clockLabel: NSTextField!
    private var consentLabel: NSTextField!
    private var transcriptView: NSTextView!
    private var transcriptScroll: NSScrollView!
    private var emptyLabel: NSTextField!
    private var summarySection: NSStackView!
    private var summaryTextLabel: NSTextField!
    private var summaryMetaLabel: NSTextField!
    private var stopButton: NSButton!
    /// C3.6: the assistant's own section, below the transcript - see
    /// `AssistantPanelView.swift`'s own doc comment for what it shows and
    /// why it lives here rather than in a separate window.
    private var assistantPanel: AssistantPanelView!

    private let model = LiveMeetingTranscriptModel()
    private var colorAssigner = SpeakerColorAssigner()
    private var consentState: MeetingConsentState?
    private var startedAt: Date?
    private var isActive = false
    private var clockTimer: Timer?
    private let browser: MeetingBrowser
    /// C3.6: wired by `AppDelegate`, the only thing that ever constructs an
    /// `AssistantSession` - see that file's own doc comment, "Everything is
    /// injected". `nil` by default so the window and its render preview stay
    /// constructible without a session; every place below that reads it does
    /// so through `if let`, keeping the assistant optional.
    private let assistantSession: AssistantSession?

    /// Root wires this to the existing MeetingCoordinator stop path.
    var onStopMeeting: (() -> Void)? {
        didSet {
            stopButton?.isEnabled = onStopMeeting != nil && isActive
        }
    }

    /// The live, running "what this is about" - built from the same
    /// partials this window already renders, never from anything that
    /// touches `MeetingStore`. See `RollingSummary`'s own doc comment for
    /// why that, and "never mistaken for the final summary", are both
    /// structural here rather than a matter of care in this file.
    private let rollingSummary: RollingSummary
    /// Mirrors `RollingSummary.latest` on the main actor so `updateClock`'s
    /// once-a-second tick can keep "updated N ago" moving without hopping
    /// back to the actor on every tick just to ask.
    private var lastRollingSnapshot: RollingSummary.Snapshot?
    /// Ticks since `consentState` was last refreshed - see `updateClock()`'s
    /// own doc comment for why this rides the existing once-a-second clock
    /// tick instead of a second `Timer`, and why it only acts once every
    /// `MeetingRecorder.chunkDuration` ticks rather than every one.
    private var ticksSinceConsentRefresh = 0

    init(
        browser: MeetingBrowser = MeetingBrowser(),
        rollingSummaryModel: RollingSummaryProposing = TextCorrector(),
        assistantSession: AssistantSession? = nil
    ) {
        self.browser = browser
        rollingSummary = RollingSummary(model: rollingSummaryModel)
        self.assistantSession = assistantSession
    }

    deinit {
        clockTimer?.invalidate()
    }

    // MARK: - Lifecycle

    /// A meeting just started: opens the window without stealing focus
    /// (`orderFront`, not `makeKeyAndOrderFront` + activate) - a meeting is
    /// as often started while the user is in some other app entirely, and
    /// this window appearing on screen is itself part of the consent
    /// signal; yanking keyboard focus away from a call the user is about to
    /// join would be a worse trade than that. Idempotent: a second call
    /// while already active (this coordinator's `onStateChange` can fire
    /// more than once while recording continues) does nothing but keep the
    /// window in front.
    func meetingStarted(at startedAt: Date) {
        guard !isActive else {
            panel?.orderFront(nil)
            return
        }
        isActive = true
        model.reset()
        colorAssigner = SpeakerColorAssigner()
        self.startedAt = startedAt
        consentState = .current(recording: true)
        ticksSinceConsentRefresh = 0
        lastRollingSnapshot = nil
        if panel == nil { buildPanel() }
        assistantPanel.resetForSession()
        stopButton?.isEnabled = onStopMeeting != nil
        updateConsentLabel()
        updateSummaryDisplay(nil)
        summarySection?.isHidden = false
        updateClock()
        startClock()
        render()
        panel?.orderFront(nil)

        // Both `await`s run inside one `Task`, in order, so the update
        // handler is always registered before `reset()`'s own state is in
        // place - the same "two separate Tasks racing would not give that
        // guarantee" reasoning `MeetingCoordinator.beginLiveStreaming`
        // already documents for its own pair of actor calls.
        Task { [weak self] in
            guard let self else { return }
            await self.rollingSummary.setOnUpdate { [weak self] snapshot in
                Task { @MainActor in
                    self?.lastRollingSnapshot = snapshot
                    self?.updateSummaryDisplay(snapshot)
                    // C3.6: the assistant's own rolling-summary input gets
                    // exactly the snapshot this window itself just showed -
                    // see `AssistantSession.swift`, "The rolling summary
                    // arrives, it is never fetched".
                    if let assistantSession = self?.assistantSession {
                        await assistantSession.updateRollingSummary(snapshot)
                    }
                }
            }
            await self.rollingSummary.reset()
        }

        // C3.6: an honest initial state for the assistant panel (mirrors
        // `updateSummaryDisplay(nil)` above), then the callback that drives
        // every later change - `AssistantSession.setOnObservationsChange`,
        // never polled. `modeState` is re-read fresh from the actor each
        // time rather than cached, matching `AssistantSession`'s own "reads
        // fresh on every call" rule, since `AssistantPanelBuilder.build`
        // has to see the level as it is right now, not as it was when this
        // callback was registered.
        if let assistantSession {
            Task { [weak self] in
                guard let self else { return }
                let initialModeState = await assistantSession.modeState
                self.assistantPanel.update(modeState: initialModeState, observations: .empty)
                await assistantSession.setOnObservationsChange { [weak self] observations in
                    Task { @MainActor in
                        guard let self else { return }
                        let modeState = await assistantSession.modeState
                        self.assistantPanel.update(modeState: modeState, observations: observations)
                    }
                }
            }
        }
    }

    /// Recording itself has stopped - the chunk-based final pass is still
    /// running (diarizing, transcribing, summarizing). The clock freezes at
    /// its last value and the header says so; the transcript keeps showing
    /// whatever partials already arrived until `meetingFinalized` replaces
    /// them with the real thing.
    func recordingStopped() {
        guard isActive else { return }
        isActive = false
        stopButton?.isEnabled = false
        stopClock()
        consentState = .current(recording: false)
        updateConsentLabel(finishing: true)
    }

    /// The meeting's real, diarized transcript is on disk - swaps every
    /// partial line for it in one step and says so in the header.
    func meetingFinalized(meetingID: String) {
        let segments = browser.transcript(for: meetingID)
        model.showFinal(segments)
        colorAssigner = SpeakerColorAssigner()
        for segment in segments { _ = colorAssigner.color(for: segment.speakerID) }
        consentLabel?.stringValue = "Meeting ended"
        render()

        // The real summary is about to exist (or already does) - this
        // guess is thrown away rather than lingering where it could be
        // mistaken for it. `reset()` also invalidates any refresh still in
        // flight, so a late answer can never land after this point.
        lastRollingSnapshot = nil
        summarySection?.isHidden = true
        Task { [weak self] in await self?.rollingSummary.reset() }
    }

    /// A streamed partial arriving from `MeetingCoordinator.onLivePartial`.
    func appendPartial(_ segment: MeetingSegment) {
        model.appendPartial(segment)
        _ = colorAssigner.color(for: segment.speakerID)
        render()
    }

    /// Summary/model work consumes completed phrases, never preview windows.
    func appendCompletedPhrase(_ segment: MeetingSegment) {
        Task { [weak self] in await self?.rollingSummary.addPartial(segment) }
    }

    /// Explicit "Live meeting…" from the menu - reopens a closed window,
    /// this time taking focus, since asking for it is a deliberate action.
    func show() {
        if panel == nil { buildPanel() }
        render()
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Layout

    internal func buildPanel() {
        guard panel == nil else { return }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 560),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Live Meeting"
        panel.isReleasedWhenClosed = false
        panel.center()

        let content = NSView()
        WindowChrome.install(content: content, in: panel)

        dotView = NSView()
        dotView.wantsLayer = true
        // DesignTokens.Radius.dot, not the 3pt sibling dot in
        // MeetingWindowController.swift:861 - the audit's own defect: the
        // same shape and purpose, two different radii, no shared constant.
        // `accentIdentity`, not `SpeakerColorAssigner.you`: the mic is
        // always "You" here (see this file's own header, "the microphone
        // is the user, by definition"), so this dot is the one place that
        // identity colour can point straight at the app's single token
        // instead of at a third, independently-tuned violet.
        dotView.layer?.cornerRadius = DesignTokens.Radius.dot
        dotView.layer?.backgroundColor = DesignTokens.Color.accentIdentity.cgColor
        dotView.translatesAutoresizingMaskIntoConstraints = false

        clockLabel = NSTextField(labelWithString: "00:00")
        clockLabel.font = .monospacedDigitSystemFont(ofSize: DesignTokens.Font.titleSize, weight: .semibold)

        let clockRow = NSStackView(views: [dotView, clockLabel])
        clockRow.orientation = .horizontal
        clockRow.spacing = DesignTokens.Spacing.s
        clockRow.alignment = .centerY

        stopButton = NSButton()
        stopButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "Stop meeting")
        stopButton.imagePosition = .imageOnly
        stopButton.imageScaling = .scaleProportionallyDown
        stopButton.bezelStyle = .texturedRounded
        stopButton.isBordered = true
        stopButton.toolTip = "Stop meeting"
        stopButton.setAccessibilityLabel("Stop meeting")
        stopButton.setAccessibilityHelp("Stop recording this meeting")
        stopButton.target = self
        stopButton.action = #selector(stopMeeting)
        stopButton.isEnabled = onStopMeeting != nil
        stopButton.translatesAutoresizingMaskIntoConstraints = false
        stopButton.widthAnchor.constraint(equalToConstant: 30).isActive = true
        stopButton.heightAnchor.constraint(equalToConstant: 26).isActive = true

        let headerControls = NSStackView(views: [clockRow, NSView(), stopButton])
        headerControls.orientation = .horizontal
        headerControls.alignment = .centerY
        headerControls.spacing = DesignTokens.Spacing.s
        headerControls.translatesAutoresizingMaskIntoConstraints = false
        headerControls.arrangedSubviews[1].setContentHuggingPriority(.defaultLow, for: .horizontal)

        consentLabel = NSTextField(labelWithString: "Not recording")
        consentLabel.font = DesignTokens.Font.caption
        consentLabel.textColor = DesignTokens.Color.textSecondary

        let header = NSStackView(views: [headerControls, consentLabel])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = DesignTokens.Spacing.xs
        header.translatesAutoresizingMaskIntoConstraints = false

        // The rolling summary - "what this is about" so far. Same
        // provisional vocabulary the transcript's own partial lines
        // already use (italic, dimmer than final text) rather than a new
        // visual language for "this is a guess" - see `hint` below, which
        // already says as much for the transcript, and `updateSummaryDisplay`.
        // 10pt semibold folds to `DesignTokens.Font.caption` (11pt
        // regular): this file's own type collapses to exactly three
        // tokens - title/body/caption, per the audit - and a small section
        // label like this one is not the window's primary heading the way
        // `AssistantPanelView`'s "Assistant" is, so it does not get
        // promoted to `type.heading` either.
        let summaryHeading = NSTextField(labelWithString: "Rolling summary")
        summaryHeading.font = DesignTokens.Font.caption
        summaryHeading.textColor = DesignTokens.Color.textSecondary

        summaryTextLabel = NSTextField(wrappingLabelWithString: "The call has just started.")
        summaryTextLabel.font = NSFontManager.shared.convert(DesignTokens.Font.body, toHaveTrait: .italicFontMask)
        summaryTextLabel.textColor = DesignTokens.Color.textTertiary

        summaryMetaLabel = NSTextField(labelWithString: "")
        summaryMetaLabel.font = DesignTokens.Font.caption
        summaryMetaLabel.textColor = DesignTokens.Color.textTertiary

        summarySection = NSStackView(views: [summaryHeading, summaryTextLabel, summaryMetaLabel])
        summarySection.orientation = .vertical
        summarySection.alignment = .leading
        summarySection.spacing = DesignTokens.Spacing.xs
        summarySection.translatesAutoresizingMaskIntoConstraints = false

        transcriptView = NSTextView()
        transcriptView.isEditable = false
        transcriptView.isSelectable = true
        transcriptView.drawsBackground = false
        // Read by the empty-state label below too, so the label sits
        // exactly where the first real transcript line would start -
        // previously this (4, 6) pair was written out twice, independently,
        // with nothing keeping the two in agreement.
        let transcriptInset = NSSize(width: DesignTokens.Spacing.xs, height: 6)
        transcriptView.textContainerInset = transcriptInset

        transcriptScroll = NSScrollView()
        transcriptScroll.documentView = transcriptView
        transcriptScroll.hasVerticalScroller = true
        transcriptScroll.borderType = .noBorder
        transcriptScroll.drawsBackground = false
        transcriptScroll.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel = NSTextField(labelWithString: "Listening for speech…")
        emptyLabel.font = NSFontManager.shared.convert(DesignTokens.Font.body, toHaveTrait: .italicFontMask)
        emptyLabel.textColor = DesignTokens.Color.textTertiary
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        let transcriptContainer = NSView()
        transcriptContainer.translatesAutoresizingMaskIntoConstraints = false
        transcriptContainer.addSubview(transcriptScroll)
        transcriptContainer.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            transcriptScroll.leadingAnchor.constraint(equalTo: transcriptContainer.leadingAnchor),
            transcriptScroll.trailingAnchor.constraint(equalTo: transcriptContainer.trailingAnchor),
            transcriptScroll.topAnchor.constraint(equalTo: transcriptContainer.topAnchor),
            transcriptScroll.bottomAnchor.constraint(equalTo: transcriptContainer.bottomAnchor),
            emptyLabel.leadingAnchor.constraint(equalTo: transcriptContainer.leadingAnchor, constant: transcriptInset.width),
            emptyLabel.topAnchor.constraint(equalTo: transcriptContainer.topAnchor, constant: transcriptInset.height)
        ])

        let hint = NSTextField(labelWithString: Self.partialLinesHintText)
        hint.font = DesignTokens.Font.caption
        hint.textColor = DesignTokens.Color.textTertiary

        // D-3/D-13: the echo gate catches most of a speakerphone leak, not
        // all of it - headphones are what actually keeps the microphone
        // hearing only "You" and nobody else, and the owner chose stating
        // this alongside wiring the gate itself (HANDOFF.md D-3: "a + c").
        let headphonesHint = NSTextField(labelWithString: Self.headphonesHintText)
        headphonesHint.font = DesignTokens.Font.caption
        headphonesHint.textColor = DesignTokens.Color.textTertiary

        // C3.6: the assistant's own section, below the transcript - see
        // `AssistantPanelView.swift`'s own doc comment. C3.7 wires the
        // typed-question field to the live session, when there is one -
        // `configureAsk` is itself a no-op-safe call to skip when
        // `assistantSession` is `nil` (see that property's own doc
        // comment, "everything stays optional").
        assistantPanel = AssistantPanelView()
        if let assistantSession {
            assistantPanel.configureAsk(session: assistantSession)
        }

        let root = NSStackView(views: [header, summarySection, transcriptContainer, assistantPanel, hint, headphonesHint])
        root.orientation = .vertical
        root.alignment = .leading
        // DesignTokens.Spacing.m for every gap: three of these five gaps
        // were already exactly this value via three `setCustomSpacing(12,
        // after:)` calls that used to sit here; the base spacing used to
        // read 10, a value nowhere in the app's own scale, for the other
        // two. One number now, so those three overrides had nothing left
        // to override and are removed rather than kept as a no-op.
        root.spacing = DesignTokens.Spacing.m
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        NSLayoutConstraint.activate([
            // The dot is a circle: diameter is twice its own corner radius,
            // made explicit here instead of a second, silently-matching
            // literal.
            dotView.widthAnchor.constraint(equalToConstant: DesignTokens.Radius.dot * 2),
            dotView.heightAnchor.constraint(equalToConstant: DesignTokens.Radius.dot * 2),

            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: DesignTokens.Spacing.l),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -DesignTokens.Spacing.l),
            // Top/bottom insets are `Spacing.m` plus a fixed 6pt (18pt
            // total) - the exact 20/18 pattern `KnowledgeWindowController`,
            // `MeetingWindowController`, `MemoryWindowController` and
            // `SpeakerNamingWindowController` all independently chose too;
            // kept as this sum rather than promoted to a fifth spacing step.
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: DesignTokens.Spacing.m + 6),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -(DesignTokens.Spacing.m + 6)),
            header.widthAnchor.constraint(equalTo: root.widthAnchor),
            headerControls.widthAnchor.constraint(equalTo: header.widthAnchor),
            summarySection.widthAnchor.constraint(equalTo: root.widthAnchor),
            summaryTextLabel.widthAnchor.constraint(equalTo: summarySection.widthAnchor),
            transcriptContainer.widthAnchor.constraint(equalTo: root.widthAnchor),
            transcriptContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 260),
            assistantPanel.widthAnchor.constraint(equalTo: root.widthAnchor)
        ])

        self.panel = panel
        content.layoutSubtreeIfNeeded()
        panel.minSize = Self.measuredMinimumSize(for: content)
        panel.setContentSize(panel.minSize)
    }

    /// Returns the measured floor for the current root content. The floor
    /// keeps the opening design readable while the assistant body scrolls.
    internal static func measuredMinimumSize(for contentView: NSView) -> NSSize {
        contentView.layoutSubtreeIfNeeded()
        let measured = contentView.fittingSize
        return NSSize(
            width: max(460, ceil(measured.width)),
            height: max(560, ceil(measured.height))
        )
    }

    /// Preview hook for root render probes. It builds the window only; it does
    /// not start a meeting, timer, permission check, or capture lane.
    internal func updateAssistantPreview(
        modeState: AssistantModeState,
        observations: AssistantObservations,
        answer: AssistantAnswer? = nil
    ) {
        if panel == nil { buildPanel() }
        assistantPanel.update(modeState: modeState, observations: observations, answer: answer)
    }

    internal var previewAssistantPanel: AssistantPanelView? { assistantPanel }
    internal var previewStopButton: NSButton? { stopButton }

    func finalizationFailed(_ message: String) {
        recordingStopped()
        consentLabel?.stringValue = "Meeting could not finish: \(message)"
        consentLabel?.toolTip = message
    }

    @objc private func stopMeeting() {
        onStopMeeting?()
    }

    // MARK: - Clock

    private func startClock() {
        clockTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateClock() }
        }
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer
    }

    private func stopClock() {
        clockTimer?.invalidate()
        clockTimer = nil
    }

    private func updateClock() {
        guard let startedAt else { return }
        clockLabel?.stringValue = AppDelegate.elapsedText(since: startedAt)
        // The "updated N ago" meta line has to keep moving on its own
        // clock tick too, not just the moment a new snapshot lands -
        // otherwise it reads "updated 0:03 ago" for the rest of the call.
        if let lastRollingSnapshot { updateSummaryMeta(for: lastRollingSnapshot) }

        // The header used to answer once, at `meetingStarted`, and never
        // again - a call that outlived a permission change or a system-audio
        // give-up went on reading that first answer for the rest of its
        // length. Refreshed here instead of on every tick: re-probing
        // (`MeetingConsentState.current`) briefly creates and destroys a
        // real Core Audio tap, and `MeetingRecorder.chunkDuration` is the
        // cadence this app's own code already treats as cheap enough to
        // repeat for that exact check - see `MeetingConsentState`'s own doc
        // comment. Rides this already-running once-a-second timer rather
        // than a second `Timer`, so a meeting that runs for hours creates
        // exactly one new repeating timer for this window, not two.
        ticksSinceConsentRefresh += 1
        if ticksSinceConsentRefresh >= Int(MeetingRecorder.chunkDuration) {
            ticksSinceConsentRefresh = 0
            consentState = .current(recording: true)
            updateConsentLabel()
        }
    }

    /// Shows the rolling summary, or - before it has ever run - says the
    /// call has just started rather than an empty box. `snapshot == nil`
    /// covers both "never run yet" (a fresh meeting) and "thrown away"
    /// (`meetingFinalized`/a new `meetingStarted` already cleared
    /// `lastRollingSnapshot` before calling this).
    ///
    /// Provisional in the same vocabulary the transcript's own partial
    /// lines already use - italic, dimmer than settled text - rather than
    /// inventing a second visual language for "this is a guess".
    private func updateSummaryDisplay(_ snapshot: RollingSummary.Snapshot?) {
        guard let summaryTextLabel, let summaryMetaLabel else { return }
        guard let snapshot else {
            summaryTextLabel.stringValue = "The call has just started."
            summaryTextLabel.textColor = DesignTokens.Color.textTertiary
            summaryMetaLabel.stringValue = ""
            return
        }
        summaryTextLabel.stringValue = snapshot.text
        summaryTextLabel.textColor = DesignTokens.Color.textSecondary
        updateSummaryMeta(for: snapshot)
    }

    private func updateSummaryMeta(for snapshot: RollingSummary.Snapshot) {
        summaryMetaLabel?.stringValue = "Updated \(AppDelegate.elapsedText(since: snapshot.generatedAt)) ago - a running guess, not the final summary"
    }

    private func updateConsentLabel(finishing: Bool = false) {
        guard let consentLabel else { return }
        if finishing {
            consentLabel.stringValue = "Meeting ended - writing the transcript…"
            return
        }
        consentLabel.stringValue = consentState?.recordingDescription ?? "Not recording"
    }

    // MARK: - Rendering

    /// Rebuilds the whole transcript from `model.lines` on every change.
    /// Simpler, and safer against the mic/system lanes' independent
    /// streams occasionally resolving out of order, than trying to append
    /// incrementally and sometimes being wrong about where the new line
    /// belongs - "keep it plain" per this file's own house style, matching
    /// `MeetingWindowController`'s.
    private func render() {
        guard let transcriptView else { return }
        let lines = model.lines
        emptyLabel?.isHidden = !lines.isEmpty

        let wasAtBottom = isScrolledToBottom()
        let result = NSMutableAttributedString()
        for segment in lines {
            result.append(attributedLine(for: segment))
        }
        transcriptView.textStorage?.setAttributedString(result)
        if wasAtBottom {
            transcriptView.scrollToEndOfDocument(nil)
        }
    }

    private func isScrolledToBottom() -> Bool {
        guard let scrollView = transcriptScroll, let documentView = scrollView.documentView else { return true }
        let visibleMaxY = scrollView.contentView.bounds.maxY
        // Comfortably generous: a user who has scrolled up even a little
        // should keep their place; a user still at (or very near) the
        // bottom should keep following the live transcript.
        return documentView.bounds.height - visibleMaxY < 32
    }

    /// One transcript line: a monospaced time, a coloured dot and speaker
    /// name, then the text wrapped below - the same conversational shape
    /// `MeetingWindowController`'s `TranscriptCellView` draws, built here
    /// as one attributed string per line since this window has no table of
    /// rows to give per-row height to (see this file's own "keep it plain"
    /// note). A provisional line (`segment.isPartial`) renders in italic at
    /// `DesignTokens.Color.textSecondary` rather than `.textPrimary` -
    /// dimmer and visibly unfinished, exactly what "provisional" means
    /// here; a final line is full-weight `.textPrimary`, regular.
    private func attributedLine(for segment: MeetingSegment) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.headIndent = 50
        paragraph.paragraphSpacingBefore = 6
        paragraph.lineSpacing = 2

        let color = colorAssigner.color(for: segment.speakerID)
        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: Self.formatClock(startMs: segment.startMs) + "  ", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: DesignTokens.Font.captionSize, weight: .regular),
            .foregroundColor: DesignTokens.Color.textTertiary,
            .paragraphStyle: paragraph
        ]))
        result.append(NSAttributedString(string: "\u{25CF} ", attributes: [
            .font: NSFont.systemFont(ofSize: DesignTokens.Font.captionSize),
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ]))
        // Semibold survives the fold to the shared scale on purpose: a
        // speaker name needs to stay scannable at a glance in a scrolling
        // transcript, so only its point size (11, was its own literal)
        // needed to join the app's vocabulary, not its weight.
        result.append(NSAttributedString(string: speakerLabel(for: segment) + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: DesignTokens.Font.captionSize, weight: .semibold),
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ]))

        let isProvisional = segment.isPartial
        let bodyFont = isProvisional
            ? NSFontManager.shared.convert(DesignTokens.Font.body, toHaveTrait: .italicFontMask)
            : DesignTokens.Font.body
        result.append(NSAttributedString(string: segment.displayText + "\n\n", attributes: [
            .font: bodyFont,
            .foregroundColor: isProvisional ? DesignTokens.Color.textSecondary : DesignTokens.Color.textPrimary,
            .paragraphStyle: paragraph
        ]))
        return result
    }

    private func speakerLabel(for segment: MeetingSegment) -> String {
        segment.speakerID
    }

    private static func formatClock(startMs: Int) -> String {
        let totalSeconds = max(0, startMs / 1000)
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}
