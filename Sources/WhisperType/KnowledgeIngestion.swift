import Foundation
import SQLite3

/// The seam between a finished meeting and the knowledge layer.
///
/// Seven tasks built that layer and nothing fed it: the only thing that opened
/// a `KnowledgeStore` was the browser that reads one, so the Knowledge window
/// would have opened, said "you're up to date", and meant it forever. Every
/// worker was correctly fenced away from `MeetingCoordinator`, and the wiring
/// nobody owned is the wiring that did not happen.
///
/// This is that wiring, and it holds to the layer's own rules: it imports what
/// was said, it *proposes* claims and tasks, and it never confirms anything.
@MainActor
final class KnowledgeIngestion {

    /// The same database the Knowledge window reads. If these two ever name
    /// different files the window is empty and nothing says why.
    nonisolated static func defaultDatabaseURL(fileManager: FileManager = .default) -> URL {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("AED Whisper/knowledge.sqlite", isDirectory: false)
    }

    private let meetings: MeetingStore
    private let databaseURL: URL

    init(meetings: MeetingStore = MeetingStore(), databaseURL: URL? = nil) {
        self.meetings = meetings
        self.databaseURL = databaseURL ?? Self.defaultDatabaseURL()
    }

    /// What one pass did, so a caller can say it out loud rather than guess.
    struct Report: Equatable {
        var meetingsImported = 0
        var segmentsImported = 0
        var claimsProposed = 0
        var tasksProposed = 0
        var failure: String?

        /// Why claim extraction ended with `claimsProposed == 0` - or that it
        /// did not end with zero at all (`nil`). Before this existed, both
        /// "the model errored" and "the model answered and proposed nothing"
        /// reached this struct through the same `try?` and left an identical
        /// `claimsProposed == 0` behind; a caller (and `Knowledge`'s Inbox)
        /// could not tell a broken model from a quiet meeting.
        var claimExtractionOutcome: ExtractionOutcome?
        /// The same distinction for task extraction. See `claimExtractionOutcome`.
        var taskExtractionOutcome: ExtractionOutcome?

        var summary: String {
            if let failure { return "knowledge ingestion failed: \(failure)" }
            return "knowledge: \(meetingsImported) meetings, \(segmentsImported) segments, "
                + "\(claimsProposed) claims proposed, \(tasksProposed) tasks proposed"
        }
    }

    /// The three outcomes a single `try?` used to collapse into one.
    /// `.foundNothing` is the model answering with something this file
    /// could read, and that reading came back empty - it looked and there
    /// was nothing to propose. `.failed` is the model (or the network path
    /// to it) throwing before it could answer at all. `.couldNotBeUsed`
    /// sits between them: the model answered - `ask` did not throw - but
    /// what came back could not be turned into proposals, a parse failure
    /// rather than an empty meeting. Before `.couldNotBeUsed` existed, it
    /// and `.foundNothing` were the same value, because
    /// `ClaimExtraction`/`TaskExtraction` already treat "empty" and
    /// "unparsable" as the same `[]` internally - see `RawAnswerCapture`
    /// and `answerIsParsableJSON` for how this file tells them apart from
    /// the outside instead. Only meaningful when the caller actually asked
    /// for extraction (a meeting id and a model were both supplied) - see
    /// `ingest(meetingID:model:)`.
    enum ExtractionOutcome: Equatable {
        case foundNothing
        case failed(model: String, error: String)
        case couldNotBeUsed(model: String)
    }

    /// Wraps the model handed to `ingest` so this file can see the exact
    /// text it answered with. `ClaimExtraction`/`TaskExtraction` parse that
    /// text into `[Claim]`/`[KnowledgeTask]` internally and keep the raw
    /// answer to themselves - an unparsable answer and a genuine empty
    /// array both come back as `[]` to a caller. Capturing the text at the
    /// one seam both extractors already call through
    /// (`ClaimProposing`/`TaskProposing`) lets `ingest` tell the two apart
    /// on its own, without reaching into either extractor's private
    /// parsing.
    private final class RawAnswerCapture: ClaimProposing, TaskProposing {
        private let inner: ClaimProposing & TaskProposing
        private(set) var lastRawAnswer: String?

        init(_ inner: ClaimProposing & TaskProposing) {
            self.inner = inner
        }

        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            let raw = try await inner.ask(prompt, timeout: timeout)
            lastRawAnswer = raw
            return raw
        }
    }

    /// True when `raw` holds a syntactically valid JSON value between its
    /// first `[` and last `]` - the same substring
    /// `ClaimExtraction.parseProposals`/`TaskExtraction.parseProposals`
    /// pull out before decoding it into their own concrete shape. This only
    /// answers "was this JSON at all", not "did it decode into a citable
    /// claim" - the narrower question is already enough to tell a model
    /// that could not be understood apart from a model that understood the
    /// transcript and correctly proposed nothing.
    private static func answerIsParsableJSON(_ raw: String) -> Bool {
        guard let start = raw.firstIndex(of: "["), let end = raw.lastIndex(of: "]"), start < end else { return false }
        guard let data = String(raw[start...end]).data(using: .utf8) else { return false }
        return (try? JSONSerialization.jsonObject(with: data)) != nil
    }

    /// The durable read side of `Report.claimExtractionOutcome`/
    /// `taskExtractionOutcome` - what `MeetingOutcomeStore` writes and the
    /// Library's Knowledge section reads back, once per meeting rather than
    /// once per claim/task type: a person reads one line about a meeting,
    /// not two. `combinedState(claim:task:)` is what folds a pass's two
    /// `ExtractionOutcome`s into the one that matters most here - a failure
    /// or an unusable answer on either side explains an empty inbox; a real
    /// empty inbox does not need explaining twice.
    struct MeetingOutcomeRecord: Equatable {
        enum State: String, Equatable {
            case failed
            case couldNotBeUsed
            case ok
        }

        var state: State
        var model: String?
        var detail: String?
        var claimsProposed: Int
        var tasksProposed: Int

        /// What a person reads in the Library's Knowledge section - the
        /// whole reason this type exists. "The model never answered" and
        /// "this meeting had no decisions in it" must never read the same.
        /// Never prints `detail`, the raw error text - that stays in
        /// `DebugLogger` for whoever actually has to debug it.
        var plainLanguageLine: String {
            switch state {
            case .failed:
                let named = model.map { " (\($0))" } ?? ""
                return "The model\(named) did not answer - this meeting is kept and will be retried."
            case .couldNotBeUsed:
                return "The model answered, but its answer could not be used - this meeting is kept and will be retried."
            case .ok:
                var parts: [String] = []
                if claimsProposed > 0 { parts.append("\(claimsProposed) \(claimsProposed == 1 ? "claim" : "claims")") }
                if tasksProposed > 0 { parts.append("\(tasksProposed) \(tasksProposed == 1 ? "task" : "tasks")") }
                guard !parts.isEmpty else { return "No claims or tasks found." }
                return "Found " + parts.joined(separator: " and ") + "."
            }
        }

        /// A meeting this file has never written a row for - an existing
        /// database whose meetings predate this table, or a meeting that
        /// has not been through extraction yet. Absent means unknown, not
        /// "found nothing" - the two must never look the same, which is the
        /// whole point of recording this at all.
        static let unknownLine = "Not yet processed - no extraction has run for this meeting yet."
    }

    /// One meeting reads as one outcome, not two: a failure on either the
    /// claim or the task side is worth surfacing over a success on the
    /// other, and an answer that could not be used outranks a real empty
    /// one for the same reason `.couldNotBeUsed` exists at all. Both
    /// extraction calls in `ingest` share one `modelName`, so which side's
    /// `model`/`error` survives when both failed does not matter - they
    /// name the same model.
    private static func combinedState(
        claim: ExtractionOutcome?,
        task: ExtractionOutcome?
    ) -> (state: MeetingOutcomeRecord.State, model: String?, detail: String?) {
        for outcome in [claim, task] {
            if case .failed(let model, let error) = outcome {
                return (.failed, model, error)
            }
        }
        for outcome in [claim, task] {
            if case .couldNotBeUsed(let model) = outcome {
                return (.couldNotBeUsed, model, nil)
            }
        }
        return (.ok, nil, nil)
    }

    /// Brings the knowledge base level with what is on disk, then asks the
    /// model to propose claims and tasks for one meeting.
    ///
    /// Everything it writes is `proposed` or `open`. There is no path from here
    /// to confirmed or done - those need a person, and that is the whole point.
    @discardableResult
    func ingest(meetingID: String?, model: (ClaimProposing & TaskProposing)?) async -> Report {
        var report = Report()
        let store: KnowledgeStore
        do {
            store = try KnowledgeStore(databaseURL: databaseURL)
        } catch {
            report.failure = error.localizedDescription
            DebugLogger.shared.log(report.summary, source: "Knowledge")
            return report
        }

        do {
            let imported = try store.importMeetings(from: meetings)
            report.meetingsImported = imported.meetingsSeen
            report.segmentsImported = imported.segmentsImported
        } catch {
            report.failure = error.localizedDescription
            DebugLogger.shared.log(report.summary, source: "Knowledge")
            return report
        }

        guard let meetingID, let model else {
            DebugLogger.shared.log(report.summary, source: "Knowledge")
            return report
        }

        let segments = meetings.transcript(for: meetingID)
        guard !segments.isEmpty else {
            DebugLogger.shared.log(report.summary + " (no transcript to read)", source: "Knowledge")
            return report
        }

        // Proposals only, and deduplicated against what is already there, so
        // running this twice on one meeting does not double its inbox.
        // No per-meeting claim query exists; filtering all of them is fine at
        // the scale of one person's meetings and avoids widening the store's API
        // for a dedup check.
        let modelName = (model as? TextCorrector)?.model(for: .full)
            ?? String(describing: type(of: model))

        let existingClaims = ((try? store.allClaims()) ?? []).filter { $0.meetingID == meetingID }
        let claimCapture = RawAnswerCapture(model)
        do {
            let claims = try await ClaimExtraction(model: claimCapture)
                .extractClaims(meetingID: meetingID, segments: segments, existingClaims: existingClaims)
            if claims.isEmpty {
                // The model can answer - no throw - with text this file
                // cannot read at all; that is `.couldNotBeUsed`, not the
                // model correctly saying there was nothing here.
                // `ClaimExtraction` treats both the same internally (`[]`);
                // this is the check that tells them apart from outside it.
                if let raw = claimCapture.lastRawAnswer, !Self.answerIsParsableJSON(raw) {
                    report.claimExtractionOutcome = .couldNotBeUsed(model: modelName)
                    DebugLogger.shared.log(
                        "claim extraction for meeting \(meetingID) got an answer from \(modelName) that could not be used",
                        source: "Knowledge"
                    )
                } else {
                    report.claimExtractionOutcome = .foundNothing
                    DebugLogger.shared.log(
                        "claim extraction for meeting \(meetingID) found nothing to propose",
                        source: "Knowledge"
                    )
                }
            }
            for claim in claims where (try? store.proposeClaim(claim)) != nil {
                report.claimsProposed += 1
            }
        } catch {
            // Non-fatal on purpose: a broken model must not lose the meeting
            // that was already imported above. It only means this pass
            // proposes no claims - the next ingest of this meeting tries again.
            report.claimExtractionOutcome = .failed(model: modelName, error: error.localizedDescription)
            DebugLogger.shared.log(
                "claim extraction failed - model \(modelName), error: \(error.localizedDescription)."
                    + " Meeting \(meetingID) stays imported; no claims proposed this pass, retried on the next ingest.",
                source: "Knowledge"
            )
        }

        let people = (try? store.people(inMeeting: meetingID)) ?? []
        let meetingDate = meetings.session(forMeetingID: meetingID)?.startedAt ?? Date()
        let existingTasks = (try? store.tasks(forMeeting: meetingID)) ?? []
        let taskCapture = RawAnswerCapture(model)
        do {
            let tasks = try await TaskExtraction(model: taskCapture).extractTasks(
                meetingID: meetingID,
                meetingDate: meetingDate,
                segments: segments,
                people: people,
                existingTasks: existingTasks
            )
            if tasks.isEmpty {
                // See the identical branch in claim extraction above: an
                // answer this file cannot read is `.couldNotBeUsed`, not a
                // meeting with no action items in it.
                if let raw = taskCapture.lastRawAnswer, !Self.answerIsParsableJSON(raw) {
                    report.taskExtractionOutcome = .couldNotBeUsed(model: modelName)
                    DebugLogger.shared.log(
                        "task extraction for meeting \(meetingID) got an answer from \(modelName) that could not be used",
                        source: "Knowledge"
                    )
                } else {
                    report.taskExtractionOutcome = .foundNothing
                    DebugLogger.shared.log(
                        "task extraction for meeting \(meetingID) found nothing to propose",
                        source: "Knowledge"
                    )
                }
            }
            for task in tasks where (try? store.upsertTask(task)) != nil {
                report.tasksProposed += 1
            }
        } catch {
            // Non-fatal for the same reason as claim extraction above: the
            // meeting is already imported, and only this pass's task
            // proposals are lost.
            report.taskExtractionOutcome = .failed(model: modelName, error: error.localizedDescription)
            DebugLogger.shared.log(
                "task extraction failed - model \(modelName), error: \(error.localizedDescription)."
                    + " Meeting \(meetingID) stays imported; no tasks proposed this pass, retried on the next ingest.",
                source: "Knowledge"
            )
        }

        // The durable half of the two outcomes above - `Report` and
        // `DebugLogger` both die with the process. This is what lets the
        // Library's Knowledge section answer "what happened to this
        // meeting" after the process that ran ingestion has quit. Never
        // fatal: losing this write must not be reported as losing the
        // meeting or its claims/tasks, which are already safely stored
        // above by the time this runs.
        do {
            let outcomes = try MeetingOutcomeStore(databaseURL: databaseURL)
            let combined = Self.combinedState(claim: report.claimExtractionOutcome, task: report.taskExtractionOutcome)
            try outcomes.record(
                meetingID: meetingID,
                state: combined.state,
                model: combined.model,
                detail: combined.detail,
                claimsProposed: report.claimsProposed,
                tasksProposed: report.tasksProposed
            )
        } catch {
            DebugLogger.shared.log(
                "could not record the extraction outcome for meeting \(meetingID): \(error.localizedDescription)",
                source: "Knowledge"
            )
        }

        DebugLogger.shared.log(report.summary, source: "Knowledge")
        return report
    }
}

/// The durable half of what `KnowledgeIngestion.ingest` computes about one
/// meeting's extraction pass. `Report` and `DebugLogger` both die with the
/// process that ran `ingest`; this is what lets `LibraryWindowController`
/// answer "what happened to this meeting" afterwards, including on a run
/// where nobody was watching the log.
///
/// A sibling table (`meeting_extraction_outcome`) in the same
/// `knowledge.sqlite` file `KnowledgeStore` already owns - not a second
/// file, and not a column on `KnowledgeStore`'s own `meeting` table: that
/// table's schema is defined in `KnowledgeStore.swift`, which this file
/// does not touch. `CREATE TABLE IF NOT EXISTS` makes opening either an
/// existing database (meetings recorded before this table existed) or a
/// brand new one equally safe - a meeting with no row here has simply never
/// been recorded, which reads as unknown
/// (`KnowledgeIngestion.MeetingOutcomeRecord.unknownLine`), never as "found
/// nothing". Opening this never rewrites a `meeting` row and never fails
/// because that table happens to already hold history.
///
/// Its own SQLite connection, not `KnowledgeStore`'s - that one is private
/// to `KnowledgeStore.swift`. Both connections point at the same file;
/// `sqlite3_busy_timeout` gives the rare moment they overlap something to
/// wait on instead of failing outright, and every write here is a single
/// short autocommit statement, never a transaction held open across an
/// `await`.
final class MeetingOutcomeStore {
    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(databaseURL: URL) throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var handle: OpaquePointer?
        let rc = sqlite3_open(databaseURL.path, &handle)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open failed (\(rc))"
            sqlite3_close(handle)
            throw KnowledgeStoreError.openFailed(message)
        }
        db = handle
        sqlite3_busy_timeout(db, 2_000)

        var errorPointer: UnsafeMutablePointer<CChar>?
        let createSQL = """
            CREATE TABLE IF NOT EXISTS meeting_extraction_outcome (
                meeting_id TEXT PRIMARY KEY,
                state TEXT NOT NULL,
                model TEXT,
                detail TEXT,
                claims_proposed INTEGER NOT NULL,
                tasks_proposed INTEGER NOT NULL,
                recorded_at TEXT NOT NULL
            )
            """
        guard sqlite3_exec(db, createSQL, nil, nil, &errorPointer) == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? "create table failed"
            sqlite3_free(errorPointer)
            sqlite3_close(db)
            db = nil
            throw KnowledgeStoreError.sql(message)
        }
    }

    deinit {
        if db != nil { sqlite3_close(db) }
    }

    /// Closes the connection early - a test that deletes the database file
    /// right after using it needs this the same way `KnowledgeStore.close()`
    /// does, for the same reason.
    func close() {
        guard db != nil else { return }
        sqlite3_close(db)
        db = nil
    }

    /// Replaces whatever this file previously recorded for `meetingID` -
    /// the question this answers is "what did the most recent extraction
    /// pass do", not a history of every pass that has ever run.
    func record(
        meetingID: String,
        state: KnowledgeIngestion.MeetingOutcomeRecord.State,
        model: String?,
        detail: String?,
        claimsProposed: Int,
        tasksProposed: Int,
        at date: Date = Date()
    ) throws {
        let sql = """
            INSERT INTO meeting_extraction_outcome
                (meeting_id, state, model, detail, claims_proposed, tasks_proposed, recorded_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(meeting_id) DO UPDATE SET
                state = excluded.state,
                model = excluded.model,
                detail = excluded.detail,
                claims_proposed = excluded.claims_proposed,
                tasks_proposed = excluded.tasks_proposed,
                recorded_at = excluded.recorded_at
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw KnowledgeStoreError.sql(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, meetingID, -1, Self.transient)
        sqlite3_bind_text(stmt, 2, state.rawValue, -1, Self.transient)
        Self.bindOptionalText(stmt, 3, model)
        Self.bindOptionalText(stmt, 4, detail)
        sqlite3_bind_int64(stmt, 5, Int64(claimsProposed))
        sqlite3_bind_int64(stmt, 6, Int64(tasksProposed))
        sqlite3_bind_text(stmt, 7, KnowledgeStore.isoFormatter.string(from: date), -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw KnowledgeStoreError.sql(lastErrorMessage())
        }
    }

    /// Reads back what `record` last wrote for one meeting - `nil` when
    /// this file has no row for it at all. Absent is unknown, never "found
    /// nothing"; see `KnowledgeIngestion.MeetingOutcomeRecord.unknownLine`.
    func outcome(meetingID: String) throws -> KnowledgeIngestion.MeetingOutcomeRecord? {
        let sql = """
            SELECT state, model, detail, claims_proposed, tasks_proposed
            FROM meeting_extraction_outcome WHERE meeting_id = ?
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw KnowledgeStoreError.sql(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, meetingID, -1, Self.transient)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else {
            if rc == SQLITE_DONE { return nil }
            throw KnowledgeStoreError.sql(lastErrorMessage())
        }
        guard let stateText = Self.columnText(stmt, 0),
              let state = KnowledgeIngestion.MeetingOutcomeRecord.State(rawValue: stateText) else {
            return nil
        }
        return KnowledgeIngestion.MeetingOutcomeRecord(
            state: state,
            model: Self.columnText(stmt, 1),
            detail: Self.columnText(stmt, 2),
            claimsProposed: Int(sqlite3_column_int64(stmt, 3)),
            tasksProposed: Int(sqlite3_column_int64(stmt, 4))
        )
    }

    private func lastErrorMessage() -> String { String(cString: sqlite3_errmsg(db)) }

    private static func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let stmt, sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        guard let cString = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cString)
    }

    private static func bindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        guard let stmt else { return }
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, Self.transient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }
}
