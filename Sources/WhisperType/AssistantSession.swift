import Foundation

/// C3.5: the seam nothing outside C1/C2/C3's own files could reach them
/// through. `AssistantContext` (C1), `AssistantModePolicy` (C2),
/// `AssistantObservations` and `AssistantAnswer` (C3) all exist, all
/// landed, and none of them was called from anywhere but its own file - the
/// assistant is unreachable from the running app. This actor is what a live
/// meeting window (a later task, not this one) would attach to: feed it
/// partials as they arrive, read back what it can tell you without a model,
/// and ask it a question when the mode allows one.
///
/// ## What this file is not
///
/// It draws no window, plays no sound, opens no store of its own. Everything
/// it needs is handed to it at `init` - the mode policy, the builder that
/// answers a question, and now (this revision) narrow, optional readers for
/// earlier claims and retrieval - and everything it does is either a pure,
/// local computation over speech it already holds, or a call into a
/// function C1, C2 or C3 already wrote and already has tests for. This file
/// adds no new grounding rule, no new topic derivation, no new mode gate: it
/// wires the ones that already exist to a live stream of partials, and
/// holds the small amount of state that wiring needs.
///
/// ## Retention follows the level, live, not a snapshot of it
///
/// `AssistantSession` reads `AssistantModePolicy.state` fresh on every
/// call - it never caches a level and never reacts to a change nobody told
/// it about. Retention is gated on `AssistantModeState
/// .permits(.showLiveTranscript)`, the same action C2 already defines for
/// "speech is shown as it happens": holding recent speech in memory so it
/// can be read back or handed to a model *is* showing it, in every sense
/// this session can act on, so a level that does not permit showing the
/// transcript has no more business holding it in memory than putting it on
/// screen. `off` never meets that bar, so `addPartial(_:)` at
/// `off` is a pure no-op: the segment is not appended, no
/// observations are recomputed, and nothing is retained anywhere this
/// session can reach - see
/// `AssistantSessionTests.testListenOnlyRetainsNothingAndComputesNoObservations`.
///
/// The same gate now also covers the rolling summary and the earlier-claims
/// cache this revision adds: `updateRollingSummary(_:)` drops the snapshot
/// on the floor rather than storing it when the level does not permit
/// retention, and `addPartial(_:)` never kicks a claims refresh unless it
/// already passed that same guard. See
/// `AssistantSessionTests.testNothingIsGatheredAtListenOnly` - a claims
/// reader and a retriever both attached, both proven never called, not
/// merely "produced nothing".
///
/// `setLevel(_:)` is this session's only way to change the level, and it
/// does exactly what `AssistantModePolicy.setLevel(_:)` already does -
/// moves to exactly the level asked for, never higher, never lower than
/// requested. This file adds one consequence on top: the moment the new
/// level no longer permits `.showLiveTranscript`, every retained segment,
/// the rolling summary this session was handed, the earlier-claims cache,
/// and the observations built from all three are thrown away in that same
/// call, not left to expire the next time a partial happens to arrive. A
/// user backing out to `off` needs that to be true the instant they
/// do it, not the next time someone talks - see
/// `AssistantSessionTests.testLoweringTheLevelDiscardsWhatWasHeldAndDoesNotComeBackOnRaise`.
/// Raising the level back up afterward does not restore what was thrown
/// away: there is nothing left anywhere in this actor to restore it from,
/// `addPartial(_:)` only ever appends to what is already retained, and a
/// claims refresh in flight when the drop happened lands into a generation
/// this session no longer recognises (see "Claims" below) and is thrown
/// away too rather than reviving state that was just cleared.
///
/// This session never raises its own level to get something done. `ask(_:)`
/// does not check `.permits(.answerWhenAsked)` itself and never touches
/// `setLevel` - it hands `modes.state`, read fresh, straight to
/// `AssistantAnswerBuilder.build`, which already refuses on exactly that
/// state (see `AssistantAnswer.swift`, "Modes gate this, and a refusal
/// produces nothing"). Re-checking the same condition here would only ever
/// duplicate that gate, never strengthen it, and a second, slightly
/// different copy of a permission check is exactly the kind of drift this
/// file exists to avoid.
///
/// ## Observations, never a model
///
/// Every accepted partial recomputes `AssistantObservations` from the whole
/// retained window through `AssistantObservationsBuilder.build` -
/// synchronous, local, no model call, per C3's own contract for that file.
/// This revision hands that builder the rolling summary a caller pushed in
/// (see "The rolling summary arrives, it is never fetched" below) and
/// whatever earlier claims this session has cached (see "Claims" below), so
/// the topic can now be summary-derived and a contradiction against an
/// earlier confirmed claim can now actually fire through this session -
/// both were dead code through this seam before this revision, for want of
/// anything but `nil` and `[]` to hand the builder. A session nobody wires
/// a summary or a claims reader into still behaves exactly as before: see
/// "Everything stays optional" below.
///
/// ## The rolling summary arrives, it is never fetched
///
/// `AssistantSession` holds no `RollingSummary` and calls none of its
/// methods - the same reason it holds no `KnowledgeStore` directly (see
/// "Claims" below). `updateRollingSummary(_:)` is how the latest snapshot
/// gets in: a caller hands it the exact value `RollingSummary.setOnUpdate`
/// already emits, typically from inside the closure it passes to that
/// method, the same shape `setOnObservationsChange(_:)` already uses for
/// the opposite direction. Attaching (or never attaching) this callback
/// does not rebuild the session or touch anything it has already retained -
/// it is a plain method call on the same actor instance, not a constructor
/// argument. Gated on `.showLiveTranscript` exactly like `addPartial(_:)`;
/// see "Retention follows the level" above.
///
/// Once stored, the snapshot feeds `AssistantObservationsBuilder.build`
/// exactly the way `rollingSummary` in that file's own contract expects,
/// and `AssistantAnswerBuilder.build`'s `rollingSummary` parameter, so an
/// answer can now pick up the language the summary already established
/// (`AssistantAnswerBuilder.establishLanguage`) instead of only ever
/// falling back to per-segment language tags. `updateRollingSummary(_:)`
/// recomputes observations immediately rather than waiting for the next
/// partial to reveal the change, because `AssistantObservationsBuilder
/// .buildTopic` reads the summary before it ever looks at recent speech -
/// the topic can change on a summary update alone, with no new speech
/// involved at all.
///
/// ## Claims: cached, refreshed off the live lane, never read at off
///
/// `AssistantSession` holds no `KnowledgeStore` - only an optional
/// `AssistantClaimsReading`, a narrow protocol this file declares (see
/// below) the same way `AssistantContext.swift` already declares
/// `AssistantKnowledgeReading` for its own narrow read of the same store.
/// `KnowledgeStore` conforms to both by extension; neither protocol names
/// anything but a read.
///
/// The brief this session exists to close is specific: *reading claims must
/// never block the live lane*. `KnowledgeStore.allClaims()` is a
/// synchronous SQLite read, but `AssistantClaimsReading.earlierClaims()`
/// (see below for why it is not simply named `allClaims()`) declares it
/// `async` anyway - `extension KnowledgeStore: AssistantClaimsReading`
/// wraps the synchronous call, so a fake can model a store that never
/// returns, and this session can `await` a real one from inside a task it
/// never itself awaits. `addPartial(_:)` never touches `claimsReader`
/// directly: it calls `refreshClaimsIfNeeded()`, which does nothing but
/// check a couple of `Bool`/`Date` fields and, when they say it is time,
/// spawn a free-floating `Task` that calls `performClaimsRefresh` - the
/// identical shape `RollingSummary.maybeRefresh` already uses to fire its
/// own model call without making `addPartial` (its equivalent of this
/// session's own) wait on it. `AssistantObservationsBuilder.build` always
/// reads whatever is already sitting in `cachedEarlierClaims` - possibly
/// still `[]` on the very first partial of a meeting, before the first
/// refresh has had time to land - never the result of a read this call
/// itself performed. `AssistantSessionTests
/// .testSlowClaimsStoreDoesNotBlockTheLiveLane` proves this the same way
/// `testHungModelDoesNotBlockTheLiveLane` already does for `ask(_:)`: a
/// fake claims reader parked on its own `CheckedContinuation`, dozens of
/// partials fed while it stays blocked, and a wall-clock bound on how long
/// that feeding is allowed to take.
///
/// Three choices, none of them measurements, govern when a refresh actually
/// fires:
///
/// - At most one refresh in flight at a time (`isRefreshingClaims`) - the
///   same rate limit `RollingSummary.isRefreshing` already applies to its
///   own model call, for the same reason: a second read started before the
///   first lands would only ever race it, never usefully overtake it.
/// - `claimsRefreshInterval` (default 15s) throttles how often a *new*
///   refresh is even considered once one has already completed - a choice,
///   not a measurement: confirmed claims change on the rhythm of someone
///   clicking "confirm" in a review window, not on the rhythm of partials
///   arriving roughly once a second, so re-reading the whole table on every
///   single partial would be pure waste for a value that is usually still
///   identical to what was just read. Revisit if a real distribution of
///   how often claims actually get confirmed mid-meeting is ever measured.
/// - The very first refresh is not throttled by that interval
///   (`lastClaimsRefreshStartedAt == nil` skips the check) for the same
///   reason `RollingSummary`'s own catch-up trigger cannot fire before its
///   first refresh: there is nothing yet to compare an elapsed time
///   against, and a brand-new session with a claims reader attached should
///   not wait 15 seconds before its first read.
///
/// A refresh that lands after this session's retained state has since been
/// discarded (a level drop mid-flight) is dropped rather than applied -
/// `generation`, bumped by `discardRetainedSpeech()`, is captured by
/// `refreshClaimsIfNeeded()` before the `Task` is spawned and checked again
/// when the read returns, the identical pattern `RollingSummary.generation`
/// and `LiveTranscript.generation` already use for exactly this reason: a
/// slow read must never resurrect state a user already asked to be thrown
/// away. `performClaimsRefresh` also re-checks `.showLiveTranscript`
/// itself at that point, not just the generation, since a level could in
/// principle drop and rise again to a *different* generation within one
/// stale read's lifetime.
///
/// ## `ask(_:)` now builds a real `AssistantContext`
///
/// Before this revision, `ask(_:)` built the smallest honest bundle this
/// file could construct by hand - recent segments only, everything else
/// explicitly absent, with `retrievalUnavailableReason` saying why C1's
/// other five sections could never be reached through this seam. That
/// bundle is gone: `ask(_:)` now calls the real `AssistantContextBuilder`
/// (C1) itself, through `buildContext()`, so an answer can cite a retrieved
/// claim, a retrieved document chunk or an open task - not just the last
/// few segments - whenever this session was actually given something to
/// retrieve or read tasks from. `AssistantContextBuilder` already
/// time-boxes retrieval and already degrades to "transcript only, reason
/// recorded" when it is slow or unconfigured (see that file's own doc
/// comment, "Retrieval"); `buildContext()` calls that same builder rather
/// than reimplementing any part of its budget, ordering or timeout
/// behaviour.
///
/// `buildContext()` applies the identical `.showLiveTranscript` gate
/// everywhere else in this file applies it: `retriever` and `knowledgeReader`
/// are only ever handed to `AssistantContextBuilder` when the level
/// currently permits retention, `nil` otherwise. `recentSpeech` is already
/// empty at any level that fails that gate (see "Retention follows the
/// level" above), so `AssistantContextBuilder` would build no retrieval
/// query anyway in that case - but its own open-tasks read is
/// unconditional, not gated on there being any recent segments to query
/// from, so `knowledgeReader` still has to be withheld explicitly here
/// rather than relying on that. This is the same rule stated once more, in
/// the specific place it would otherwise have a gap: nothing this session
/// was handed may be read at a level that does not permit retention, and
/// that includes the moment right before `ask(_:)` is about to be refused
/// for an unrelated reason - see `AssistantSessionTests
/// .testAskRefusesCleanlyWhenModeDoesNotPermitAndDoesNotDisturbState`,
/// unchanged by this revision, still passing with nothing attached.
///
/// ## Everything stays optional
///
/// A session built with none of `claimsReader`, `retriever` or
/// `knowledgeReader` supplied - and nobody ever calling
/// `updateRollingSummary(_:)` - produces exactly the observations and the
/// context it produced before this revision: `cachedEarlierClaims` stays
/// `[]` forever (`refreshClaimsIfNeeded()` is a no-op with no reader to
/// read from), `latestRollingSummary` stays `nil` forever, and
/// `buildContext()` hands `AssistantContextBuilder` `nil` for both
/// `retriever` and `knowledge` - never that type's own real, production
/// defaults, since this file always passes those parameters explicitly
/// rather than omitting them (omitting them is what would reach
/// `AssistantContextBuilder`'s real `UnifiedSearch()` / `KnowledgeStore()`
/// defaults; an explicit `nil` never does). No crash, no empty placeholder
/// standing in for a section that was never wired up - the same honest
/// absence C1 and C3 already produce on their own for missing input. Every
/// existing `AssistantSessionTests` case keeps passing unchanged for
/// exactly this reason: none of them supply any of the three new readers or
/// ever call `updateRollingSummary(_:)`, so none of them can observe any
/// difference from before.
///
/// ## The live lane is never blocked
///
/// `AssistantSession` is an actor specifically so this is true structurally
/// rather than by care at each call site - the same reason `RollingSummary`
/// is one. `addPartial(_:)` never awaits anything - not the model, and
/// after this revision, not the claims store either (see "Claims" above);
/// `ask(_:)` does await the model and, now, the context builder's own
/// (also time-boxed) retrieval, and each of those awaits is exactly the
/// point where Swift releases this actor's exclusivity, so a call to
/// `addPartial(_:)` queued behind an in-flight `ask(_:)` runs during the
/// wait rather than after it.
/// `AssistantSessionTests.testHungModelDoesNotBlockTheLiveLane` proves this
/// the same way `RollingSummaryTests
/// .testPartialStreamKeepsFlowingWhileSummaryCallIsInFlight` already does:
/// a fake model parked on its own `CheckedContinuation`, partials fed while
/// it stays blocked, and a wall-clock bound on how long that feeding is
/// allowed to take.
///
/// ## A bounded window, a choice and not a measurement
///
/// `maxRetainedSegments` (default 300) is picked, not measured: production
/// partials arrive roughly once a second (`LiveTranscript.pollInterval`'s
/// own default), so 300 covers about five minutes of the most recent
/// speech - enough to ground a question about what was just said, not an
/// attempt to reconstruct a whole meeting, which is what the stored
/// transcript and `RollingSummary` both already exist for. Revisit this
/// number once there is a real distribution of how far back a question
/// actually needs to reach; nothing here has measured that. The oldest
/// segment is dropped first once the cap is exceeded - see
/// `AssistantSessionTests.testWindowIsBoundedAndKeepsTheNewest`.
///
/// ## Callbacks, not polling
///
/// `setOnObservationsChange(_:)` matches the shape `MeetingCoordinator
/// .onStateChange` / `.onLivePartial` and `RollingSummary.setOnUpdate`
/// already use in this codebase: a plain closure a caller attaches (or
/// replaces, or clears by passing `nil`) without rebuilding this actor or
/// losing anything it has retained. It fires whenever observations are
/// recomputed - on a new partial, on `updateRollingSummary(_:)`, on a
/// claims refresh landing, and on the empty result a level drop produces -
/// so a window watching only this callback, never polling `observations`
/// itself, still sees every moment what this session knows actually
/// changed.
///
/// ## What this session leaves for the window
///
/// This file still supplies no pinned note, no person in view and no
/// project in view to `AssistantContextBuilder` - those are exactly what a
/// live meeting window (this task's own stated successor) would add on
/// top, the same way it would attach a real `RollingSummary` (through
/// `updateRollingSummary(_:)`) and a real `KnowledgeStore` (through
/// `claimsReader` and `knowledgeReader`) and a real `UnifiedSearch`
/// (through `retriever`) rather than this file reaching out and owning any
/// of them itself. Nothing here claims otherwise.
///
/// ## Everything is injected
///
/// `modes` is a plain, already-injectable `AssistantModePolicy` - C2 itself
/// has no protocol for it, and wrapping one here would only be a second
/// abstraction over the same thing. `answerBuilder` is a plain,
/// already-injectable `AssistantAnswerBuilder`, and the model it asks is
/// `AssistantAnswering` - C3's own protocol, not a new one this file
/// declares. `claimsReader` is `AssistantClaimsReading`, declared in this
/// file for the reason its own doc comment below states; `retriever` and
/// `knowledgeReader` are `AssistantRetrieving` and `AssistantKnowledgeReading`,
/// both already declared in `AssistantContext.swift` and reused here rather
/// than duplicated. No test in `AssistantSessionTests` constructs a real
/// model, a real `RollingSummary`, a real `KnowledgeStore`, a real
/// `UnifiedSearch`, a real `MeetingCoordinator`, a real `LiveTranscript`, or
/// reads `UserDefaults.standard` - every test builds its own scratch
/// `UserDefaults` suite and removes it afterward, and every store-shaped
/// dependency is a fake conforming to the narrow protocol this file (or
/// `AssistantContext.swift`) already declares for it.
///
/// ## Structurally unable to send
///
/// This file's only import is `Foundation`. It names none of
/// `NSPasteboard`, `FocusedTextReplacer`, `URLSession`, `CGEvent`,
/// `NSWorkspace`, `Process`, `NSSharingService`, `write(to:` or
/// `Data(contentsOf:`. `AssistantSessionTests.testFileNamesNoSendCapableSymbol`
/// reads this file's own source and checks for them, the same scan
/// `AssistantModesTests` and `AssistantAnswerTests` already run over their
/// own files. That proves this file has no direct reference to a way of
/// sending something - it cannot prove anything about a type this file
/// might one day be handed, since a caller could always pass one in and
/// call it itself, outside this file entirely. Stated here with the same
/// honesty those two files' own doc comments state it.
actor AssistantSession {

    private let modes: AssistantModePolicy
    private let answerBuilder: AssistantAnswerBuilder
    private let maxRetainedSegments: Int
    private let claimsReader: AssistantClaimsReading?
    private let claimsRefreshInterval: TimeInterval
    private let retriever: AssistantRetrieving?
    private let knowledgeReader: AssistantKnowledgeReading?
    private let classifier: AssistantMomentClassifier
    private let proposer: AssistantProposer

    private(set) var recentSpeech: [MeetingSegment] = []
    private var verifiedSpeechIDs = Set<String>()
    private var proposalSequence = 0
    private var classificationSequence = 0
    private(set) var observations: AssistantObservations = .empty

    /// The latest snapshot a caller has pushed through
    /// `updateRollingSummary(_:)` - `nil` until one has been, or after a
    /// level drop discards it. See this file's doc comment, "The rolling
    /// summary arrives, it is never fetched".
    private var latestRollingSummary: RollingSummary.Snapshot?

    /// What `AssistantObservationsBuilder.build`'s `earlierClaims`
    /// parameter reads on every recompute - filled, off the live lane, by
    /// `performClaimsRefresh`. See this file's doc comment, "Claims".
    private var cachedEarlierClaims: [Claim] = []
    private var isRefreshingClaims = false
    private var lastClaimsRefreshStartedAt: Date?

    /// Bumped by `discardRetainedSpeech()`. A claims refresh captures the
    /// generation it started with and checks it again once the store
    /// answers; if retention was dropped in the meantime, the answer is
    /// dropped too instead of reviving state a level change already
    /// cleared - see this file's doc comment, "Claims", and
    /// `RollingSummary.generation` / `LiveTranscript.generation`, which
    /// this mirrors exactly.
    private var generation = 0

    private struct MomentRetrievalKey: Hashable {
        enum Purpose: Hashable {
            case observation
            case pastMeetingMemory
        }

        let anchorSegmentID: String
        let meetingID: String
        let text: String
        let purpose: Purpose
    }

    /// Retrieval is keyed by both identity and text: a revised partial may
    /// keep its segment id while becoming a different moment.
    private var momentRetrievalsInFlight: Set<MomentRetrievalKey> = []
    private var momentRetrievalCache: [MomentRetrievalKey: [String]] = [:]
    private var momentSnippetsCache: [MomentRetrievalKey: [AssistantMomentSnippet]] = [:]
    private var momentCitationCache: [MomentRetrievalKey: [String]] = [:]

    /// Brain callouts from tier 3 classification and tier 4 proposal upgrades.
    private var brainCallouts: [AssistantObservations.BrainCallout] = []
    private var brainCalloutKeys: [String: MomentRetrievalKey] = [:]
    private var classifiedMomentKeys: Set<MomentRetrievalKey> = []
    private var brainGeneration = 0

    private var onObservationsChange: ((AssistantObservations) -> Void)?
    /// Further listeners beside the one `setOnObservationsChange` installs.
    /// The Live meeting window took the single slot first; the panel under
    /// the notch needs the same stream and must not steal it.
    private var observationObservers: [UUID: (AssistantObservations) -> Void] = [:]

    /// - Parameters:
    ///   - modes: the policy gate this session reads on every call, and
    ///     never writes to except through `setLevel(_:)` below. Defaults to
    ///     a real
    ///     `AssistantModePolicy()` (backed by `UserDefaults.standard`), the
    ///     same way `AssistantModePolicy`'s own `init` already defaults -
    ///     tests always pass one built over a scratch suite instead, so
    ///     this default is only ever reached from production code.
    ///   - answerBuilder: what `ask(_:)` calls. Defaults to a real
    ///     `AssistantAnswerBuilder()`, which itself defaults to a real
    ///     `TextCorrector()` - tests always inject one built from a fake
    ///     `AssistantAnswering` instead, so neither default is ever reached
    ///     from a test.
    ///   - maxRetainedSegments: see this file's own doc comment, "A bounded
    ///     window, a choice and not a measurement".
    ///   - claimsReader: where `cachedEarlierClaims` gets refreshed from -
    ///     `nil` by default, which keeps `cachedEarlierClaims` at `[]`
    ///     forever and makes every contradiction check trivially empty, the
    ///     same honest absence this session already gave every other
    ///     unwired input before this revision. See this file's doc
    ///     comment, "Claims" and "Everything stays optional".
    ///   - claimsRefreshInterval: see this file's doc comment, "Claims",
    ///     for why this is a choice and not a measurement. Default 15s.
    ///   - retriever: handed straight through to the `AssistantContextBuilder`
    ///     `buildContext()` constructs for `ask(_:)` - `nil` by default, for
    ///     the same reason `claimsReader` is. See "`ask(_:)` now builds a
    ///     real `AssistantContext`" above.
    ///   - knowledgeReader: same reasoning as `retriever`, for
    ///     `AssistantContextBuilder`'s open-tasks section. Reuses
    ///     `AssistantKnowledgeReading`, already declared in
    ///     `AssistantContext.swift`, rather than a second protocol naming
    ///     the same read.
    ///   - classifier: tier 3 moment classifier (`AssistantMomentClassifier`).
    ///   - proposer: tier 4 proposal generator (`AssistantProposer`).
    init(
        modes: AssistantModePolicy = AssistantModePolicy(),
        answerBuilder: AssistantAnswerBuilder = AssistantAnswerBuilder(),
        maxRetainedSegments: Int = 300,
        claimsReader: AssistantClaimsReading? = nil,
        claimsRefreshInterval: TimeInterval = 15,
        retriever: AssistantRetrieving? = nil,
        knowledgeReader: AssistantKnowledgeReading? = nil,
        classifier: AssistantMomentClassifier = AssistantMomentClassifier(transport: OllamaChatTransport()),
        proposer: AssistantProposer = AssistantProposer(transport: OllamaChatTransport())
    ) {
        self.modes = modes
        self.answerBuilder = answerBuilder
        self.maxRetainedSegments = maxRetainedSegments
        self.claimsReader = claimsReader
        self.claimsRefreshInterval = claimsRefreshInterval
        self.retriever = retriever
        self.knowledgeReader = knowledgeReader
        self.classifier = classifier
        self.proposer = proposer
    }

    // MARK: - Mode policy - the only place this session reads or changes it

    /// The policy state right now, read fresh from `modes` - never cached
    /// by this session between calls.
    var modeState: AssistantModeState { modes.state }

    /// Moves the level to exactly `level`, exactly as `AssistantModePolicy
    /// .setLevel(_:)` already does - never higher, never lower than asked.
    /// When the new level no longer permits `.showLiveTranscript`, every
    /// retained segment, the rolling summary, the earlier-claims cache, and
    /// the observations built from all three are discarded in this same
    /// call - see this file's own doc comment, "Retention follows the
    /// level, live, not a snapshot of it". There is nothing else to keep in
    /// sync any more: `AssistantExtra` is gone (see `AssistantModes.swift`'s
    /// own doc comment, "Why three levels, not four plus extras"), so a
    /// level change has no cascade to report back beyond this one retention
    /// check.
    func setLevel(_ level: AssistantLevel) {
        modes.setLevel(level)
        if !modes.state.permits(.showLiveTranscript) {
            discardRetainedSpeech()
        } else if modes.state.level < .answering {
            brainGeneration += 1
            let cancelledThrough = proposalSequence
            Task { [proposer] in
                await proposer.cancelAll(through: cancelledThrough)
            }
        } else if modes.state.level == .answering {
            scheduleMomentClassifications()
        }
    }

    // MARK: - Live lane

    /// A partial segment just arrived - the same shape `MeetingCoordinator
    /// .onLivePartial` and `RollingSummary.addPartial` both already hand a
    /// caller. Non-partial segments are rejected outright, the same
    /// defence `RollingSummary.addPartial` applies to itself, since a final
    /// segment reaching here would mean this session is being fed
    /// something the live lane never produces for it.
    ///
    /// Never awaits anything - see this file's own doc comment, "The live
    /// lane is never blocked". `refreshClaimsIfNeeded()` only ever spawns a
    /// `Task` it does not wait on; it never reads the store itself on this
    /// call's own stack.
    func addPartial(_ segment: MeetingSegment, completionVerified: Bool = false) {
        guard segment.isPartial else { return }
        guard modes.state.permits(.showLiveTranscript) else { return }
        if let previous = recentSpeech.last, previous.meetingID != segment.meetingID {
            discardRetainedSpeech()
        }
        if completionVerified {
            verifiedSpeechIDs.insert(segment.segmentID)
            brainGeneration += 1
            classifiedMomentKeys.removeAll()
        }
        recentSpeech.append(segment)
        if recentSpeech.count > maxRetainedSegments {
            recentSpeech.removeFirst(recentSpeech.count - maxRetainedSegments)
        }
        refreshClaimsIfNeeded()
        recomputeObservations()
    }

    /// A caller hands in `RollingSummary`'s latest snapshot - typically from
    /// inside the closure it passes to `RollingSummary.setOnUpdate`. See
    /// this file's doc comment, "The rolling summary arrives, it is never
    /// fetched", for why this session takes the value rather than holding
    /// the type that produces it, and for why this recomputes observations
    /// immediately instead of waiting for the next partial.
    func updateRollingSummary(_ snapshot: RollingSummary.Snapshot) {
        guard modes.state.permits(.showLiveTranscript) else { return }
        latestRollingSummary = snapshot
        recomputeObservations()
    }

    /// Registers where a recomputed `AssistantObservations` goes - not a
    /// constructor argument, for the same reason `RollingSummary
    /// .setOnUpdate` is not one: a caller can attach or detach a live view
    /// without rebuilding this session and losing anything it has
    /// retained. See this file's own doc comment, "Callbacks, not
    /// polling".
    func setOnObservationsChange(_ handler: ((AssistantObservations) -> Void)?) {
        onObservationsChange = handler
    }

    /// Adds a listener without displacing the one above. Returns a token
    /// for `removeObservationsObserver`.
    @discardableResult
    func addObservationsObserver(_ handler: @escaping (AssistantObservations) -> Void) -> UUID {
        let id = UUID()
        observationObservers[id] = handler
        handler(observations)
        return id
    }

    func removeObservationsObserver(_ id: UUID) {
        observationObservers[id] = nil
    }

    private func notifyObservers(_ built: AssistantObservations) {
        onObservationsChange?(built)
        for handler in observationObservers.values { handler(built) }
    }

    private func recomputeObservations() {
        var built = AssistantObservationsBuilder.build(
            recentSpeech: recentSpeech,
            rollingSummary: latestRollingSummary,
            earlierClaims: cachedEarlierClaims
        )
        let activeKeys = Set(activeMomentKeys(in: built))
        momentRetrievalCache = momentRetrievalCache.filter { activeKeys.contains($0.key) }
        momentSnippetsCache = momentSnippetsCache.filter { activeKeys.contains($0.key) }
        momentCitationCache = momentCitationCache.filter { activeKeys.contains($0.key) }
        classifiedMomentKeys = classifiedMomentKeys.filter { activeKeys.contains($0) }
        Self.attachCachedSources(momentRetrievalCache, to: &built)

        let retainedIDs = Set(recentSpeech.map(\.segmentID))
        verifiedSpeechIDs.formIntersection(retainedIDs)
        brainCallouts = brainCallouts.filter { callout in
            guard let anchor = callout.anchorSegmentID else { return true }
            return retainedIDs.contains(anchor)
                && brainCalloutKeys[anchor].map(activeKeys.contains) == true
        }
        let retainedCalloutAnchors = Set(brainCallouts.compactMap(\.anchorSegmentID))
        brainCalloutKeys = brainCalloutKeys.filter { retainedCalloutAnchors.contains($0.key) }
        built.brainCallouts = brainCallouts

        observations = built
        notifyObservers(built)
        scheduleMomentRetrievals()
        scheduleMomentClassifications()
    }

    private func discardRetainedSpeech() {
        generation += 1
        brainGeneration += 1
        let cancelledThrough = proposalSequence
        Task { [proposer] in
            await proposer.cancelAll(through: cancelledThrough)
        }
        let hadRetainedState = !recentSpeech.isEmpty || latestRollingSummary != nil || !cachedEarlierClaims.isEmpty || !brainCallouts.isEmpty
        recentSpeech = []
        verifiedSpeechIDs.removeAll()
        latestRollingSummary = nil
        cachedEarlierClaims = []
        isRefreshingClaims = false
        lastClaimsRefreshStartedAt = nil
        momentRetrievalsInFlight = []
        momentRetrievalCache = [:]
        momentCitationCache = [:]
        classifiedMomentKeys = []
        momentSnippetsCache = [:]
        brainCallouts = []
        brainCalloutKeys = [:]
        guard hadRetainedState else { return }
        observations = .empty
        notifyObservers(.empty)
    }

    // MARK: - Tier 2: memory retrieval, off the live lane
    //
    // D-20 tier 2 (see `docs/ASSISTANT-DESIGN.md` §4): for each candidate
    // moment tier 1 already found - an unanswered question, a
    // contradiction - look up what memory already knows about it, no
    // model involved, and attach the result to that observation as
    // `retrievedSource`. This reuses the same `retriever:
    // AssistantRetrieving?` this session already holds for `ask(_:)`
    // (`AssistantContext.swift`'s protocol, `UnifiedSearch` in
    // production) rather than adding a second retrieval seam next to it -
    // one way into memory, not two.
    //
    // **Debounce.** One key is the anchor id plus its current text. Rebuilding
    // the same moment reuses the cached answer; revising the text earns one
    // new query because it is no longer the same search.
    //
    // **Never on the live audio thread.** Observation recomputation schedules
    // free-floating tasks and never awaits them, so `addPartial(_:)` returns
    // before a store read. The same scheduling point also catches a
    // contradiction created later by the asynchronous claims refresh.
    //
    // **Bounded.** `retriever.retrieve(_:limit:)` wraps
    // `UnifiedSearch.search`, an in-process SQLite FTS5 query. Measured on
    // 562 dictations, 23 meetings and 591 segments: 114.93 ms median and
    // 116.37 ms p95 warm for a five-hit query, not the guessed 50 ms.

    /// Starts lookups only for moments that actually exist after a rebuild.
    /// Claims refresh can create a contradiction without a new partial, and
    /// a later rebuild must preserve any source already retrieved.
    private func scheduleMomentRetrievals() {
        guard let retriever else { return }
        for key in activeMomentKeys(in: observations) {
            guard momentRetrievalCache[key] == nil else { continue }
            guard momentRetrievalsInFlight.isEmpty else { return }
            guard momentRetrievalsInFlight.insert(key).inserted else { continue }
            let myGeneration = generation
            Task { [weak self] in
                await self?.performMomentRetrieval(retriever, key: key, generation: myGeneration)
            }
        }
    }

    /// Looks up the unanswered question and/or contradiction anchored to
    /// `anchorSegmentID` in `observations` (there is at most one of each,
    /// since `AssistantObservationsBuilder` produces one observation per
    /// causing segment) and attaches whatever `retriever` found to a copy
    /// of that observation - never mutating `recentSpeech` or rebuilding
    /// `observations` from scratch, so tier 1's own result is untouched
    /// beyond the one field tier 2 owns.
    private func performMomentRetrieval(
        _ retriever: AssistantRetrieving,
        key: MomentRetrievalKey,
        generation myGeneration: Int
    ) async {
        let terms = Self.retrievalQuery(for: key.text)
        let retrievalLimit = key.purpose == .pastMeetingMemory ? 12 : 3
        let retrieved = terms.isEmpty ? [] : await retriever.retrieve(terms, limit: retrievalLimit)
        let hits = key.purpose == .pastMeetingMemory
            ? Self.pastMeetingHits(retrieved, excluding: key.meetingID)
            : retrieved
        momentRetrievalsInFlight.remove(key)

        // Same generation check `performClaimsRefresh` already makes,
        // for the identical reason: a level dropped (or dropped and rose
        // again) while this read was in flight must not revive retained
        // state a level change already cleared.
        guard myGeneration == generation, modes.state.permits(.showLiveTranscript) else { return }
        guard activeMomentKeys(in: observations).contains(key) else {
            scheduleMomentRetrievals()
            return
        }

        var updated = observations
        let snippets = hits.map(Self.formatRetrievedSnippet)
        if key.purpose == .observation {
            var changed = false
            if let index = updated.unansweredQuestions.firstIndex(where: {
                $0.anchorSegmentID == key.anchorSegmentID && $0.segment.text == key.text
            }) {
                updated.unansweredQuestions[index].retrievedSource = snippets
                changed = true
            }
            if let index = updated.contradictions.firstIndex(where: {
                $0.anchorSegmentID == key.anchorSegmentID && $0.recentSegment.text == key.text
            }) {
                updated.contradictions[index].retrievedSource = snippets
                changed = true
            }
            guard changed else { return }
        }
        momentRetrievalCache[key] = snippets
        momentSnippetsCache[key] = hits.map { hit in
            AssistantMomentSnippet(
                source: Self.formatRetrievedSnippet(hit),
                text: hit.text,
                segmentID: hit.citation.segmentIDs.first
            )
        }
        var seenCitations = Set<String>()
        momentCitationCache[key] = hits.flatMap(\.citation.segmentIDs).filter {
            seenCitations.insert($0).inserted
        }
        guard key.purpose == .observation || !hits.isEmpty else {
            scheduleMomentRetrievals()
            return
        }
        observations = updated
        if key.purpose == .observation {
            notifyObservers(updated)
        }
        scheduleClassificationIfNeeded(for: key)
        scheduleMomentRetrievals()
    }

    private static func momentKeys(in observations: AssistantObservations) -> [MomentRetrievalKey] {
        observations.unansweredQuestions.compactMap { observation in
            observation.anchorSegmentID.map { anchor in
                MomentRetrievalKey(
                    anchorSegmentID: anchor,
                    meetingID: observation.segment.meetingID,
                    text: observation.segment.text,
                    purpose: .observation
                )
            }
        } + observations.contradictions.compactMap { observation in
            observation.anchorSegmentID.map { anchor in
                MomentRetrievalKey(
                    anchorSegmentID: anchor,
                    meetingID: observation.recentSegment.meetingID,
                    text: observation.recentSegment.text,
                    purpose: .observation
                )
            }
        }
    }

    private func activeMomentKeys(in observations: AssistantObservations) -> [MomentRetrievalKey] {
        var seenSegmentIDs = Set<String>()
        var latestSegments: [MeetingSegment] = []
        for segment in recentSpeech.reversed() where seenSegmentIDs.insert(segment.segmentID).inserted {
            latestSegments.append(segment)
        }
        let latestTextByAnchor = Dictionary(
            uniqueKeysWithValues: latestSegments.map { ($0.segmentID, $0.displayText) }
        )
        let observed = Self.momentKeys(in: observations).filter {
            latestTextByAnchor[$0.anchorSegmentID] == $0.text
        }
        let proactive = latestSegments.reversed().compactMap { segment -> MomentRetrievalKey? in
            guard !observed.contains(where: {
                $0.anchorSegmentID == segment.segmentID && $0.text == segment.displayText
            }) else { return nil }
            guard ClaimExtraction.subjectKey(for: segment.displayText).count >= 2 else { return nil }
            return MomentRetrievalKey(
                anchorSegmentID: segment.segmentID,
                meetingID: segment.meetingID,
                text: segment.displayText,
                purpose: .pastMeetingMemory
            )
        }
        return observed + proactive
    }

    private static func pastMeetingHits(
        _ hits: [UnifiedSearch.UnifiedHit],
        excluding meetingID: String
    ) -> [UnifiedSearch.UnifiedHit] {
        Array(hits.filter { hit in
            switch hit.source {
            case .meetingSegment, .claim:
                return hit.citation.meetingID != nil
                    && hit.citation.meetingID != meetingID
                    && !hit.citation.segmentIDs.isEmpty
            case .dictation, .documentChunk:
                return false
            }
        }.prefix(3))
    }

    private static func attachCachedSources(
        _ cache: [MomentRetrievalKey: [String]],
        to observations: inout AssistantObservations
    ) {
        for index in observations.unansweredQuestions.indices {
            let observation = observations.unansweredQuestions[index]
            guard let anchor = observation.anchorSegmentID,
                  let snippets = cache[MomentRetrievalKey(
                    anchorSegmentID: anchor,
                    meetingID: observation.segment.meetingID,
                    text: observation.segment.text,
                    purpose: .observation
                  )]
            else { continue }
            observations.unansweredQuestions[index].retrievedSource = snippets
        }
        for index in observations.contradictions.indices {
            let observation = observations.contradictions[index]
            guard let anchor = observation.anchorSegmentID,
                  let snippets = cache[MomentRetrievalKey(
                    anchorSegmentID: anchor,
                    meetingID: observation.recentSegment.meetingID,
                    text: observation.recentSegment.text,
                    purpose: .observation
                  )]
            else { continue }
            observations.contradictions[index].retrievedSource = snippets
        }
    }

    /// The key terms tier 2 searches for - `ClaimExtraction.subjectKey`,
    /// the identical significant-word extraction tier 1 already uses for
    /// the topic fallback and the contradiction check
    /// (`AssistantObservations.swift`'s own doc comment, decision 1 and
    /// decision 3), joined into one query string. Reusing it here rather
    /// than a separate keyword rule means "what this moment is about" is
    /// answered the same way whether the question is "does this recur
    /// across recent speech" or "what does memory already know about
    /// this".
    private static func retrievalQuery(for text: String) -> String {
        ClaimExtraction.subjectKey(for: text).sorted().joined(separator: " ")
    }

    /// Turns one `UnifiedSearch.UnifiedHit` into the sentence
    /// `AssistantObservations.QuestionObservation/ContradictionObservation
    /// .retrievedSource` carries - "who said it, when", per this task's own
    /// brief, so a panel can show "you said X on 27 August" without a
    /// model ever running. `hit.citation.speaker` is `nil` for a
    /// `.dictation` hit (nothing to attribute it to but the person
    /// dictating) and for a `.documentChunk` hit (a document has no
    /// speaker) - both read honestly as "said" dropped, never a fabricated
    /// name.
    private static func formatRetrievedSnippet(_ hit: UnifiedSearch.UnifiedHit) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        let when = formatter.string(from: hit.when)
        if let speaker = hit.citation.speaker, !speaker.isEmpty {
            return "\(speaker), \(when): \(hit.text)"
        }
        return "\(when): \(hit.text)"
    }

    // MARK: - Claims (see this file's doc comment, "Claims")

    private func refreshClaimsIfNeeded() {
        guard let claimsReader, !isRefreshingClaims else { return }
        if let lastStarted = lastClaimsRefreshStartedAt,
           Date().timeIntervalSince(lastStarted) < claimsRefreshInterval {
            return
        }
        isRefreshingClaims = true
        lastClaimsRefreshStartedAt = Date()
        let myGeneration = generation

        // Spawned, not awaited - `addPartial` (and therefore this method)
        // must return before this store read finishes, not after. See
        // "The live lane is never blocked" above.
        Task { [weak self] in
            await self?.performClaimsRefresh(claimsReader, generation: myGeneration)
        }
    }

    private func performClaimsRefresh(_ reader: AssistantClaimsReading, generation myGeneration: Int) async {
        let fetched = (try? await reader.earlierClaims()) ?? []
        // A level dropped (or dropped and rose again) while this read was
        // in flight - drop the answer rather than deliver it late. Same
        // rule, same reason, as `RollingSummary.performRefresh`'s own
        // generation check.
        guard myGeneration == generation, modes.state.permits(.showLiveTranscript) else { return }
        isRefreshingClaims = false
        cachedEarlierClaims = fetched
        recomputeObservations()
    }

    // MARK: - Ask

    /// Answers `question` from whatever this session has retained (and now,
    /// whatever `buildContext()` could read), or refuses - see this file's
    /// own doc comment, "This session never raises its own level to get
    /// something done". Never mutates `recentSpeech` or `observations`,
    /// whether it answers or refuses.
    func ask(_ question: String) async -> AssistantAnswerOutcome {
        let context = await buildContext()
        return await answerBuilder.build(
            question: question,
            context: context,
            recentSegments: recentSpeech,
            rollingSummary: latestRollingSummary,
            modes: modes.state
        )
    }

    /// Builds the `AssistantContext` `ask(_:)` hands `AssistantAnswerBuilder`,
    /// through the real `AssistantContextBuilder` (C1) rather than a
    /// hand-rolled substitute - see this file's own doc comment, "`ask(_:)`
    /// now builds a real `AssistantContext`", for the retention gate this
    /// applies and why it is needed even though `recentSpeech` alone would
    /// already block retrieval in the gated case.
    private func buildContext() async -> AssistantContext {
        let permitted = modes.state.permits(.showLiveTranscript)
        let builder = AssistantContextBuilder(
            retriever: permitted ? retriever : nil,
            knowledge: permitted ? knowledgeReader : nil
        )
        return await builder.build(
            recentSegments: recentSpeech,
            rollingSummary: latestRollingSummary,
            pinnedNote: nil,
            personInView: nil,
            projectInView: nil
        )
    }

    // MARK: - Tiers 3 and 4: brain classification and proposal

    private func scheduleMomentClassifications() {
        guard modes.state.permits(.showObservations), modes.state.level >= .answering else { return }
        for key in activeMomentKeys(in: observations) {
            if key.purpose == .pastMeetingMemory {
                guard momentSnippetsCache[key]?.isEmpty == false else { continue }
            }
            if retriever == nil || momentRetrievalCache[key] != nil || !momentRetrievalsInFlight.contains(key) {
                scheduleClassificationIfNeeded(for: key)
            }
        }
    }

    private func scheduleClassificationIfNeeded(for key: MomentRetrievalKey) {
        guard modes.state.permits(.showObservations), modes.state.level >= .answering else { return }
        guard !classifiedMomentKeys.contains(key) else { return }
        classifiedMomentKeys.insert(key)

        guard let candidate = buildCandidate(for: key) else { return }
        let myGeneration = brainGeneration
        let verified = verifiedSpeechIDs.contains(key.anchorSegmentID)
        classificationSequence += 1
        let sequence = classificationSequence
        Task { [weak self, classifier] in
            let verdict = await classifier.classify(candidate, completionVerified: verified, scopeSequence: sequence, shouldRun: { [weak self] in
                await self?.canRunBrainRequest(generation: myGeneration, key: key) ?? false
            })
            await self?.handleClassifierVerdict(
                verdict,
                generation: myGeneration,
                key: key,
                candidate: candidate
            )
        }
    }

    private func canRunBrainRequest(generation expected: Int, key: MomentRetrievalKey) -> Bool {
        expected == brainGeneration && modes.state.permits(.showObservations)
            && modes.state.level >= .answering && activeMomentKeys(in: observations).contains(key)
    }

    private func handleClassifierVerdict(
        _ verdict: AssistantMomentVerdict?,
        generation myGeneration: Int,
        key: MomentRetrievalKey,
        candidate: AssistantMomentCandidate
    ) async {
        guard myGeneration == brainGeneration else { return }
        guard modes.state.permits(.showObservations), modes.state.level >= .answering else { return }
        guard activeMomentKeys(in: observations).contains(key) else { return }
        guard let verdict else { return }

        let citations = candidate.segmentIDs.filter { $0 != candidate.id }
        let callout = AssistantObservations.BrainCallout(
            anchorSegmentID: verdict.candidateID,
            kind: verdict.kind.rawValue,
            text: verdict.proposal?.text ?? verdict.callout,
            citations: Array(Set(citations + (verdict.proposal?.citations ?? []))).sorted(),
            isProposal: verdict.proposal != nil
        )

        if let index = brainCallouts.firstIndex(where: { $0.anchorSegmentID == verdict.candidateID }) {
            brainCallouts[index] = callout
        } else {
            brainCallouts.append(callout)
        }
        brainCalloutKeys[verdict.candidateID] = key

        let retainedIDs = Set(recentSpeech.map(\.segmentID))
        brainCallouts = brainCallouts.filter { item in
            guard let anchor = item.anchorSegmentID else { return true }
            return retainedIDs.contains(anchor)
        }

        observations.brainCallouts = brainCallouts
        notifyObservers(observations)

        if verdict.propose, verdict.proposal == nil {
            scheduleProposal(for: verdict, key: key, candidate: candidate, generation: myGeneration)
        }
    }

    private func scheduleProposal(
        for verdict: AssistantMomentVerdict,
        key: MomentRetrievalKey,
        candidate: AssistantMomentCandidate,
        generation myGeneration: Int
    ) {
        guard modes.state.permits(.showObservations), modes.state.level >= .answering else { return }

        proposalSequence += 1
        let sequence = proposalSequence
        let proposalSnippets = candidate.snippets.map {
            AssistantProposalSnippet(source: $0.source, text: $0.text, segmentID: $0.segmentID)
        }
        let citableIDs = Array(Set(candidate.segmentIDs))

        let request = AssistantProposalRequest(
            momentID: verdict.candidateID,
            transcriptWindow: candidate.transcriptWindow,
            callout: verdict.callout,
            kind: verdict.kind.rawValue,
            snippets: proposalSnippets,
            citableSegmentIDs: citableIDs
        )

        Task { [weak self, proposer] in
            let proposal = await proposer.propose(request, scopeSequence: sequence, shouldRun: { [weak self] in
                await self?.canRunBrainRequest(generation: myGeneration, key: key) ?? false
            })
            await self?.handleProposal(
                proposal,
                generation: myGeneration,
                key: key,
                anchorSegmentID: verdict.candidateID,
                citableIDs: Set(citableIDs)
            )
        }
    }

    private func handleProposal(
        _ proposal: AssistantProposal?,
        generation myGeneration: Int,
        key: MomentRetrievalKey,
        anchorSegmentID: String,
        citableIDs: Set<String>
    ) async {
        guard myGeneration == brainGeneration else { return }
        guard modes.state.permits(.showObservations), modes.state.level >= .answering else { return }
        guard activeMomentKeys(in: observations).contains(key) else { return }
        guard brainCalloutKeys[anchorSegmentID] == key else { return }
        guard let proposal else { return }

        guard let index = brainCallouts.firstIndex(where: { $0.anchorSegmentID == anchorSegmentID }) else {
            return
        }

        let filteredCitations = proposal.citations.filter { citableIDs.contains($0) }
        var seenCitations = Set<String>()
        let mergedCitations = (brainCallouts[index].citations + filteredCitations).filter {
            seenCitations.insert($0).inserted
        }
        brainCallouts[index].text = proposal.text
        brainCallouts[index].citations = mergedCitations
        brainCallouts[index].isProposal = true

        observations.brainCallouts = brainCallouts
        notifyObservers(observations)
    }

    private func buildCandidate(for key: MomentRetrievalKey) -> AssistantMomentCandidate? {
        let transcript = formatTranscriptWindow()
        let hints = Self.extractKindHints(for: key, in: observations)
        let snippets = momentSnippetsCache[key] ?? (momentRetrievalCache[key] ?? []).map {
            AssistantMomentSnippet(source: "memory", text: $0, segmentID: nil)
        }
        return AssistantMomentCandidate(
            id: key.anchorSegmentID,
            transcriptWindow: transcript,
            kindHints: hints,
            snippets: snippets,
            segmentIDs: [key.anchorSegmentID] + (momentCitationCache[key] ?? [])
        )
    }

    private func formatTranscriptWindow(limit: Int = 400) -> String {
        let lines = recentSpeech.map { "\($0.speakerID): \($0.displayText)" }
        let full = lines.joined(separator: "\n")
        if full.count <= limit {
            return full
        }
        let startIndex = full.index(full.endIndex, offsetBy: -limit)
        return String(full[startIndex...])
    }

    private static func extractKindHints(
        for key: MomentRetrievalKey,
        in observations: AssistantObservations
    ) -> [String] {
        var hints: [String] = []
        if key.text.contains("?") || observations.unansweredQuestions.contains(where: { $0.anchorSegmentID == key.anchorSegmentID }) {
            hints.append("question")
        }
        if observations.contradictions.contains(where: { $0.anchorSegmentID == key.anchorSegmentID }) {
            hints.append("contradiction")
        }
        if key.text.rangeOfCharacter(from: .decimalDigits) != nil {
            hints.append("number")
        }
        let dateKeywords = [
            "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
            "понеділок", "вівторок", "середа", "четвер", "п'ятниця", "пʼятниця", "субота", "неділя",
            "понедельник", "вторник", "среда", "четверг", "пятница", "суббота", "воскресенье",
            "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december",
            "січень", "лютий", "березень", "квітень", "травень", "червень", "липень", "серпень", "вересень", "жовтень", "листопад", "грудень",
            "today", "tomorrow", "yesterday", "сьогодні", "завтра", "вчора", "сегодня", "вчера"
        ]
        let lower = key.text.lowercased()
        if dateKeywords.contains(where: { lower.contains($0) }) {
            hints.append("date")
        }
        return hints
    }
}

// MARK: - Claims reading

/// The narrow, lazily-read surface this session needs from a claims store -
/// nothing else `KnowledgeStore` can do is reachable through this type,
/// matching the shape `AssistantKnowledgeReading` in `AssistantContext.swift`
/// already uses for its own narrow read of the same store. Declared here
/// (rather than in `AssistantContext.swift`, which this task may call but
/// not edit) because nothing already declared there covers "every claim,
/// unfiltered" - `AssistantKnowledgeReading` only names the two open-tasks
/// reads C1 itself needs.
///
/// `async`, unlike `KnowledgeStore.allClaims()` itself (a synchronous
/// SQLite read) - see this file's own doc comment, "Claims", for why: this
/// lets a fake model a store that never returns, which is the only way
/// `AssistantSessionTests.testSlowClaimsStoreDoesNotBlockTheLiveLane` can
/// prove, rather than merely argue, that a hung read cannot block
/// `addPartial(_:)`.
///
/// Named `earlierClaims()`, not `allClaims()`, deliberately: `KnowledgeStore`
/// already has a synchronous `allClaims()`, and `extension UnifiedSearch:
/// AssistantRetrieving` in `AssistantContext.swift` gets away with reusing a
/// store's own read under a differently-named protocol method
/// (`retrieve` wrapping `search`) only because the two names never
/// collide. A same-named `async` overload here does collide - Swift
/// resolves an unqualified, unawaited call inside this session's own async
/// code to the newer `async` overload, not the older synchronous one - and
/// that silently turned every other already-working, unrelated call to
/// `KnowledgeStore.allClaims()` elsewhere in this module (for instance
/// `KnowledgeIngestion.swift`'s own dedup check, a file this task may call
/// but not edit) into a compile error the moment this protocol existed,
/// since they too call it unqualified from inside `async` functions. A
/// distinct method name on the protocol side avoids that collision
/// entirely without touching `KnowledgeStore.swift` or anything that
/// already calls it.
protocol AssistantClaimsReading {
    func earlierClaims() async throws -> [Claim]
}

extension KnowledgeStore: AssistantClaimsReading {
    func earlierClaims() async throws -> [Claim] {
        try allClaims()
    }
}
