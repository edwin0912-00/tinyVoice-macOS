import Foundation
import SQLite3

/// A person, a project, a document, a claim - the pieces a meeting
/// transcript alone has nowhere to put. `KnowledgeStore` is a SQLite index
/// that sits **beside** the files `MeetingStore` already owns, never
/// instead of them.
///
/// The invariant that governs everything in this file: `meeting` and
/// `segment` are a derived index of `manifest.json`/`segments.jsonl` -
/// delete the database, call `rebuild(from:)`, and they come back exactly
/// as they were, because nothing here is their source of truth. Anything
/// that cannot be rebuilt that way - a person's company, a project's
/// objective, a confirmed claim - lives in tables `rebuild` never touches.
/// See `rebuild(from:)` for the reasoning in full.
enum KnowledgeStoreError: Error, Equatable {
    case openFailed(String)
    case sql(String)
    case notFound(String)
    /// A claim was asked to be constructed or superseded with neither a
    /// segment nor a chunk to cite. Named for what it refuses, not for
    /// which citation kind - `Claim.init?` accepts either.
    case noCitations
}

final class KnowledgeStore {

    /// A meeting exactly as `manifest.json`/`summary.md` describe it - the
    /// row `rebuild` regenerates from `MeetingStore`, never something a
    /// person edits directly.
    struct StoredMeeting: Equatable {
        let id: String
        let startedAt: Date
        let endedAt: Date?
        let summaryText: String?
    }

    let databaseURL: URL
    private var db: OpaquePointer?
    /// `true` when the linked SQLite was built with FTS5, so `search` can
    /// use it; `false` when it fell back to a plain `LIKE` index instead of
    /// failing to open at all. Read this after `init` to know which path a
    /// deployment actually got.
    private(set) var isFTS5Available = false

    static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    init(databaseURL: URL) throws {
        self.databaseURL = databaseURL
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
        try migrate()
        setupSearchIndex()
    }

    deinit {
        close()
    }

    /// Closes the underlying connection early. `deinit` calls this too, so
    /// it is only needed when a caller wants the file unlocked before the
    /// instance actually deallocates - e.g. a test that deletes the
    /// database file right after using it.
    func close() {
        guard db != nil else { return }
        sqlite3_close(db)
        db = nil
    }

    // MARK: - Schema / migrations

    /// Ordered, idempotent migrations. Each runs at most once per database
    /// (tracked in `schema_version`), so opening an existing database twice
    /// - or opening a brand new one - both leave exactly these tables, no
    /// more and no less.
    private static let migrations: [(version: Int64, statements: [String])] = [
        (1, [
            """
            CREATE TABLE IF NOT EXISTS meeting (
                id TEXT PRIMARY KEY,
                started_at TEXT NOT NULL,
                ended_at TEXT,
                summary_text TEXT
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS segment (
                segment_id TEXT PRIMARY KEY,
                meeting_id TEXT NOT NULL,
                speaker_id TEXT NOT NULL,
                profile_id TEXT,
                start_ms INTEGER NOT NULL,
                end_ms INTEGER NOT NULL,
                text TEXT NOT NULL,
                text_edited TEXT,
                language TEXT,
                stt_confidence REAL,
                diarization_confidence REAL,
                is_partial INTEGER NOT NULL,
                lane TEXT NOT NULL,
                chunk_index INTEGER NOT NULL
            )
            """,
            "CREATE INDEX IF NOT EXISTS idx_segment_meeting ON segment(meeting_id)",
            """
            CREATE TABLE IF NOT EXISTS person (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                company TEXT,
                role TEXT,
                notes TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS person_speaker (
                person_id TEXT NOT NULL,
                speaker_id TEXT NOT NULL,
                PRIMARY KEY (person_id, speaker_id)
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS project (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                objective TEXT,
                constraints TEXT,
                started_at TEXT,
                due_at TEXT,
                notes TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS document (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                source_path TEXT,
                checksum TEXT NOT NULL,
                extracted_at TEXT NOT NULL,
                byte_count INTEGER NOT NULL,
                project_id TEXT,
                person_id TEXT
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS claim (
                id TEXT PRIMARY KEY,
                text TEXT NOT NULL,
                meeting_id TEXT,
                speaker_id TEXT,
                person_id TEXT,
                extracted_at TEXT NOT NULL,
                confidence REAL,
                status TEXT NOT NULL,
                supersedes_id TEXT,
                last_edited_at TEXT
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS claim_segment (
                claim_id TEXT NOT NULL,
                segment_id TEXT NOT NULL,
                PRIMARY KEY (claim_id, segment_id)
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS task (
                id TEXT PRIMARY KEY,
                text TEXT NOT NULL,
                owner_person_id TEXT,
                status TEXT NOT NULL,
                due_at TEXT,
                source_claim_id TEXT,
                created_at TEXT NOT NULL
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS task_segment (
                task_id TEXT NOT NULL,
                segment_id TEXT NOT NULL,
                PRIMARY KEY (task_id, segment_id)
            )
            """
        ]),
        (2, [
            // A voice belongs to at most one person: this is what makes
            // `linkVoice` a move rather than a duplicate at the storage
            // level too, not only by the delete-then-insert it does above
            // that index.
            "CREATE UNIQUE INDEX IF NOT EXISTS idx_person_speaker_speaker ON person_speaker(speaker_id)",
            """
            CREATE TABLE IF NOT EXISTS meeting_project (
                meeting_id TEXT PRIMARY KEY,
                project_id TEXT NOT NULL
            )
            """
        ]),
        (3, [
            """
            CREATE TABLE IF NOT EXISTS document_chunk (
                id TEXT PRIMARY KEY,
                document_id TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                start_offset INTEGER NOT NULL,
                end_offset INTEGER NOT NULL,
                text TEXT NOT NULL
            )
            """,
            "CREATE INDEX IF NOT EXISTS idx_document_chunk_document ON document_chunk(document_id)"
        ]),
        (4, [
            // `document_id` is captured at citation time and never updated
            // afterwards - it is what lets `claimsCiting(documentID:)` and
            // `claimsAffectedByChangedDocuments(since:)` find a claim even
            // after the chunk it cited has been deleted by a re-ingest
            // (`replaceChunks` never touches `claim_chunk`). It is nullable
            // only for the edge case of a claim citing a chunk id that
            // never resolved to a document at persist time.
            """
            CREATE TABLE IF NOT EXISTS claim_chunk (
                claim_id TEXT NOT NULL,
                chunk_id TEXT NOT NULL,
                document_id TEXT,
                PRIMARY KEY (claim_id, chunk_id)
            )
            """,
            "CREATE INDEX IF NOT EXISTS idx_claim_chunk_document ON claim_chunk(document_id)",
            "CREATE INDEX IF NOT EXISTS idx_claim_chunk_claim ON claim_chunk(claim_id)"
        ])
    ]

    private func migrate() throws {
        try exec("CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL, applied_at TEXT NOT NULL)")
        let currentVersion = try query("SELECT COALESCE(MAX(version), 0) FROM schema_version") { stmt in
            self.columnInt(stmt, 0)
        }.first ?? 0

        for migration in Self.migrations where migration.version > currentVersion {
            try exec("BEGIN")
            do {
                for statement in migration.statements {
                    try exec(statement)
                }
                try run(
                    "INSERT INTO schema_version (version, applied_at) VALUES (?, ?)",
                    [.int(migration.version), .text(Self.isoFormatter.string(from: Date()))]
                )
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }

    /// Sets up full-text search over segment/claim/document text in one
    /// table so `search` can hit all three with one query. Tries FTS5
    /// first; if the linked SQLite was not built with it, this falls back
    /// to a plain table plus a `LIKE` index rather than throwing - `search`
    /// then degrades to substring matching instead of ranked full-text
    /// search, but it still returns citations rather than failing outright.
    private func setupSearchIndex() {
        do {
            try exec("""
                CREATE VIRTUAL TABLE IF NOT EXISTS knowledge_fts
                USING fts5(source UNINDEXED, ref_id UNINDEXED, meeting_id UNINDEXED, project_id UNINDEXED, text)
                """)
            isFTS5Available = true
        } catch {
            isFTS5Available = false
            try? exec("""
                CREATE TABLE IF NOT EXISTS knowledge_search (
                    source TEXT NOT NULL,
                    ref_id TEXT NOT NULL,
                    meeting_id TEXT,
                    project_id TEXT,
                    text TEXT NOT NULL
                )
                """)
            try? exec("CREATE INDEX IF NOT EXISTS idx_knowledge_search_text ON knowledge_search(text)")
        }
    }

    private var searchTableName: String { isFTS5Available ? "knowledge_fts" : "knowledge_search" }

    // MARK: - Low-level SQLite

    private enum SQLiteValue {
        case text(String)
        case int(Int64)
        case double(Double)
        case null

        static func optText(_ value: String?) -> SQLiteValue { value.map(SQLiteValue.text) ?? .null }
        static func optDouble(_ value: Double?) -> SQLiteValue { value.map(SQLiteValue.double) ?? .null }
        static func date(_ value: Date) -> SQLiteValue { .text(KnowledgeStore.isoFormatter.string(from: value)) }
        static func optDate(_ value: Date?) -> SQLiteValue { value.map { .text(KnowledgeStore.isoFormatter.string(from: $0)) } ?? .null }
        static func bool(_ value: Bool) -> SQLiteValue { .int(value ? 1 : 0) }
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func exec(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<Int8>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errorPointer)
        if rc != SQLITE_OK {
            let message = errorPointer.map { String(cString: $0) } ?? "sqlite3_exec failed (\(rc))"
            sqlite3_free(errorPointer)
            throw KnowledgeStoreError.sql(message)
        }
    }

    @discardableResult
    private func run(_ sql: String, _ bindings: [SQLiteValue] = []) throws -> Int32 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw KnowledgeStoreError.sql(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        bind(bindings, to: stmt)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw KnowledgeStoreError.sql(lastErrorMessage())
        }
        return sqlite3_changes(db)
    }

    private func query<T>(_ sql: String, _ bindings: [SQLiteValue] = [], map: (OpaquePointer?) -> T) throws -> [T] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw KnowledgeStoreError.sql(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        bind(bindings, to: stmt)
        var results: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                results.append(map(stmt))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw KnowledgeStoreError.sql(lastErrorMessage())
            }
        }
        return results
    }

    private func bind(_ bindings: [SQLiteValue], to stmt: OpaquePointer) {
        for (offset, value) in bindings.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .text(let string):
                sqlite3_bind_text(stmt, index, string, -1, Self.sqliteTransient)
            case .int(let intValue):
                sqlite3_bind_int64(stmt, index, intValue)
            case .double(let doubleValue):
                sqlite3_bind_double(stmt, index, doubleValue)
            case .null:
                sqlite3_bind_null(stmt, index)
            }
        }
    }

    private func lastErrorMessage() -> String { String(cString: sqlite3_errmsg(db)) }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let stmt, sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        guard let cString = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cString)
    }

    private func columnInt(_ stmt: OpaquePointer?, _ index: Int32) -> Int64 {
        guard let stmt else { return 0 }
        return sqlite3_column_int64(stmt, index)
    }

    private func columnDouble(_ stmt: OpaquePointer?, _ index: Int32) -> Double? {
        guard let stmt, sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    private func columnBool(_ stmt: OpaquePointer?, _ index: Int32) -> Bool { columnInt(stmt, index) != 0 }

    private func columnDate(_ stmt: OpaquePointer?, _ index: Int32) -> Date? {
        guard let text = columnText(stmt, index) else { return nil }
        return Self.isoFormatter.date(from: text)
    }

    // MARK: - Search index maintenance

    private func indexText(source: KnowledgeHit.Source, refID: String, meetingID: String?, projectID: String?, text: String) throws {
        try removeFromIndex(source: source, refID: refID)
        try run(
            "INSERT INTO \(searchTableName) (source, ref_id, meeting_id, project_id, text) VALUES (?, ?, ?, ?, ?)",
            [.text(source.rawValue), .text(refID), .optText(meetingID), .optText(projectID), .text(text)]
        )
    }

    private func removeFromIndex(source: KnowledgeHit.Source, refID: String) throws {
        try run("DELETE FROM \(searchTableName) WHERE source = ? AND ref_id = ?", [.text(source.rawValue), .text(refID)])
    }

    /// Turns a raw query into a safe FTS5 MATCH expression: each token
    /// quoted as its own phrase (implicit AND between them), so punctuation
    /// in a real sentence never produces an FTS5 syntax error.
    private static func ftsMatchQuery(for raw: String) -> String {
        let tokens = raw.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard !tokens.isEmpty else { return "\"\(raw.replacingOccurrences(of: "\"", with: ""))\"" }
        return tokens.map { "\"\($0)\"" }.joined(separator: " ")
    }

    /// Ranked hits across segments, claims and documents - a citation, same
    /// rule as `MeetingSearch.Hit`: a hit names what it matched, not just
    /// its text.
    func search(_ text: String, limit: Int = 20) throws -> [KnowledgeHit] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let sql: String
        let bindings: [SQLiteValue]
        if isFTS5Available {
            sql = "SELECT source, ref_id, meeting_id, project_id, text FROM knowledge_fts WHERE knowledge_fts MATCH ? ORDER BY rank LIMIT ?"
            bindings = [.text(Self.ftsMatchQuery(for: trimmed)), .int(Int64(limit))]
        } else {
            sql = "SELECT source, ref_id, meeting_id, project_id, text FROM knowledge_search WHERE text LIKE ? LIMIT ?"
            bindings = [.text("%\(trimmed)%"), .int(Int64(limit))]
        }

        let rawHits = try query(sql, bindings) { stmt in
            KnowledgeHit(
                source: KnowledgeHit.Source(rawValue: self.columnText(stmt, 0) ?? "") ?? .segment,
                id: self.columnText(stmt, 1) ?? "",
                text: self.columnText(stmt, 4) ?? "",
                meetingID: self.columnText(stmt, 2),
                projectID: self.columnText(stmt, 3)
            )
        }

        // A chunk hit is indexed under its own id with no document title or
        // ordinal of its own - those live on `document`/`document_chunk`,
        // joined in here so a citation can name the document a chunk came
        // from and where in it, not just show a floating snippet.
        return try rawHits.map { hit in
            guard hit.source == .chunk, let enrichment = try chunkEnrichment(chunkID: hit.id) else { return hit }
            var enriched = hit
            enriched.documentTitle = enrichment.title
            enriched.chunkOrdinal = enrichment.ordinal
            enriched.projectID = hit.projectID ?? enrichment.projectID
            return enriched
        }
    }

    private func chunkEnrichment(chunkID: String) throws -> (title: String, ordinal: Int, projectID: String?)? {
        try query("""
            SELECT dc.ordinal, d.title, d.project_id
            FROM document_chunk dc JOIN document d ON d.id = dc.document_id
            WHERE dc.id = ?
            """, [.text(chunkID)]
        ) { stmt in
            (title: self.columnText(stmt, 1) ?? "", ordinal: Int(self.columnInt(stmt, 0)), projectID: self.columnText(stmt, 2))
        }.first
    }

    // MARK: - Meeting / segment (derived from MeetingStore's files)

    @discardableResult
    private func upsertMeeting(id: String, startedAt: Date, endedAt: Date?, summaryText: String?) throws -> StoredMeeting {
        try run("""
            INSERT INTO meeting (id, started_at, ended_at, summary_text) VALUES (?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                started_at = excluded.started_at, ended_at = excluded.ended_at, summary_text = excluded.summary_text
            """, [.text(id), .date(startedAt), .optDate(endedAt), .optText(summaryText)])
        return StoredMeeting(id: id, startedAt: startedAt, endedAt: endedAt, summaryText: summaryText)
    }

    func meeting(id: String) throws -> StoredMeeting? {
        try query(
            "SELECT id, started_at, ended_at, summary_text FROM meeting WHERE id = ?",
            [.text(id)]
        ) { stmt in
            StoredMeeting(
                id: self.columnText(stmt, 0) ?? "",
                startedAt: self.columnDate(stmt, 1) ?? Date(),
                endedAt: self.columnDate(stmt, 2),
                summaryText: self.columnText(stmt, 3)
            )
        }.first
    }

    func allMeetings() throws -> [StoredMeeting] {
        try query("SELECT id, started_at, ended_at, summary_text FROM meeting ORDER BY started_at") { stmt in
            StoredMeeting(
                id: self.columnText(stmt, 0) ?? "",
                startedAt: self.columnDate(stmt, 1) ?? Date(),
                endedAt: self.columnDate(stmt, 2),
                summaryText: self.columnText(stmt, 3)
            )
        }
    }

    func meetingCount() throws -> Int { Int(try query("SELECT COUNT(*) FROM meeting") { self.columnInt($0, 0) }.first ?? 0) }
    func segmentCount() throws -> Int { Int(try query("SELECT COUNT(*) FROM segment") { self.columnInt($0, 0) }.first ?? 0) }

    @discardableResult
    private func upsertSegment(_ segment: MeetingSegment) throws -> MeetingSegment {
        try run("""
            INSERT INTO segment (
                segment_id, meeting_id, speaker_id, profile_id, start_ms, end_ms, text, text_edited,
                language, stt_confidence, diarization_confidence, is_partial, lane, chunk_index
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(segment_id) DO UPDATE SET
                speaker_id = excluded.speaker_id, profile_id = excluded.profile_id, start_ms = excluded.start_ms,
                end_ms = excluded.end_ms, text = excluded.text, text_edited = excluded.text_edited,
                language = excluded.language, stt_confidence = excluded.stt_confidence,
                diarization_confidence = excluded.diarization_confidence, is_partial = excluded.is_partial,
                lane = excluded.lane, chunk_index = excluded.chunk_index
            """, [
            .text(segment.segmentID), .text(segment.meetingID), .text(segment.speakerID), .optText(segment.profileID),
            .int(Int64(segment.startMs)), .int(Int64(segment.endMs)), .text(segment.text), .optText(segment.textEdited),
            .optText(segment.language), .optDouble(segment.sttConfidence), .optDouble(segment.diarizationConfidence),
            .bool(segment.isPartial), .text(segment.lane.rawValue), .int(Int64(segment.chunkIndex))
        ])
        try indexText(source: .segment, refID: segment.segmentID, meetingID: segment.meetingID, projectID: nil, text: segment.displayText)
        return segment
    }

    func segments(meetingID: String) throws -> [MeetingSegment] {
        try query("""
            SELECT segment_id, meeting_id, speaker_id, profile_id, start_ms, end_ms, text, text_edited,
                   language, stt_confidence, diarization_confidence, is_partial, lane, chunk_index
            FROM segment WHERE meeting_id = ? ORDER BY start_ms
            """, [.text(meetingID)]
        ) { stmt in
            MeetingSegment(
                segmentID: self.columnText(stmt, 0) ?? "",
                meetingID: self.columnText(stmt, 1) ?? "",
                speakerID: self.columnText(stmt, 2) ?? "",
                profileID: self.columnText(stmt, 3),
                startMs: Int(self.columnInt(stmt, 4)),
                endMs: Int(self.columnInt(stmt, 5)),
                text: self.columnText(stmt, 6) ?? "",
                textEdited: self.columnText(stmt, 7),
                language: self.columnText(stmt, 8),
                sttConfidence: self.columnDouble(stmt, 9),
                diarizationConfidence: self.columnDouble(stmt, 10),
                isPartial: self.columnBool(stmt, 11),
                lane: Lane(rawValue: self.columnText(stmt, 12) ?? "") ?? .mic,
                chunkIndex: Int(self.columnInt(stmt, 13))
            )
        }
    }

    private func segment(id: String) throws -> MeetingSegment? {
        try query("""
            SELECT segment_id, meeting_id, speaker_id, profile_id, start_ms, end_ms, text, text_edited,
                   language, stt_confidence, diarization_confidence, is_partial, lane, chunk_index
            FROM segment WHERE segment_id = ?
            """, [.text(id)]
        ) { stmt in
            MeetingSegment(
                segmentID: self.columnText(stmt, 0) ?? "",
                meetingID: self.columnText(stmt, 1) ?? "",
                speakerID: self.columnText(stmt, 2) ?? "",
                profileID: self.columnText(stmt, 3),
                startMs: Int(self.columnInt(stmt, 4)),
                endMs: Int(self.columnInt(stmt, 5)),
                text: self.columnText(stmt, 6) ?? "",
                textEdited: self.columnText(stmt, 7),
                language: self.columnText(stmt, 8),
                sttConfidence: self.columnDouble(stmt, 9),
                diarizationConfidence: self.columnDouble(stmt, 10),
                isPartial: self.columnBool(stmt, 11),
                lane: Lane(rawValue: self.columnText(stmt, 12) ?? "") ?? .mic,
                chunkIndex: Int(self.columnInt(stmt, 13))
            )
        }.first
    }

    // MARK: - Import and rebuild

    /// Reads every meeting `MeetingStore` knows about through its own API
    /// and upserts `meeting`/`segment` rows for each. Safe to call
    /// repeatedly: `INSERT ... ON CONFLICT DO UPDATE` on a stable id means
    /// importing the same unchanged meeting twice leaves the tables in the
    /// same state, not duplicated.
    ///
    /// Deliberately does not invent claims - it only ever writes `meeting`
    /// and `segment` rows, straight off what is already in `manifest.json`
    /// and `segments.jsonl`. Extraction (turning segments into `Claim`s) is
    /// a separate, later pass.
    @discardableResult
    func importMeetings(from store: MeetingStore) throws -> ImportReport {
        var report = ImportReport()
        for meetingID in store.allMeetingIDs() {
            report.meetingsSeen += 1
            guard let session = store.session(forMeetingID: meetingID) else {
                report.skipReasons.append("\(meetingID): no manifest")
                continue
            }
            let summaryURL = store.directory(forMeetingID: meetingID).appendingPathComponent("summary.md")
            let summaryText = try? String(contentsOf: summaryURL, encoding: .utf8)
            try upsertMeeting(id: meetingID, startedAt: session.startedAt, endedAt: session.endedAt, summaryText: summaryText)

            for segment in store.readSegments(for: meetingID) {
                guard !segment.segmentID.isEmpty else {
                    report.segmentsSkipped += 1
                    report.skipReasons.append("\(meetingID): segment with empty id skipped")
                    continue
                }
                try upsertSegment(segment)
                report.segmentsImported += 1
            }
        }
        return report
    }

    /// Rebuilds `meeting` and `segment` from `MeetingStore`'s files from
    /// scratch, then calls `importMeetings` again.
    ///
    /// **Decision:** `rebuild` clears and repopulates only `meeting`,
    /// `segment`, and their entries in the search index - it never touches
    /// `person`, `project`, `document`, `claim`, `task`, or their join
    /// tables (`person_speaker`, `claim_segment`, `task_segment`).
    ///
    /// Why: at this phase of the app, nothing ever writes a `person`,
    /// `project`, `document`, `claim` or `task` row *from a meeting file* -
    /// `importMeetings` is explicitly forbidden from inventing claims, and
    /// there is no file format yet for a person's company or a project's
    /// objective. Every row in those tables therefore exists only because
    /// something called `upsertPerson`/`proposeClaim`/`confirmClaim`/etc.
    /// directly. There is nothing in `meeting`/`segment` for those rows to
    /// go stale against, so wiping them on every rebuild would only ever
    /// destroy a person's own work for no correctness benefit - the failure
    /// mode this task explicitly warns against.
    ///
    /// Consequence: a confirmed claim, a person's company, a project's
    /// objective, all survive `rebuild` untouched, and a caller never has
    /// to check whether hand-entered data exists before calling it. The
    /// price is that `rebuild` is not a full "wipe the database and start
    /// over" - if that is ever wanted, it means deleting the database file
    /// and opening a fresh `KnowledgeStore`, which is exactly what the
    /// "delete the database, rebuild" test below does to prove the
    /// derived tables alone reproduce byte-for-byte.
    @discardableResult
    func rebuild(from store: MeetingStore) throws -> ImportReport {
        try run("DELETE FROM segment")
        try run("DELETE FROM meeting")
        try run("DELETE FROM \(searchTableName) WHERE source = ?", [.text(KnowledgeHit.Source.segment.rawValue)])
        return try importMeetings(from: store)
    }

    // MARK: - Person

    @discardableResult
    func upsertPerson(_ person: Person) throws -> Person {
        try run("""
            INSERT INTO person (id, name, company, role, notes, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, company = excluded.company, role = excluded.role,
                notes = excluded.notes, updated_at = excluded.updated_at
            """, [
            .text(person.id), .text(person.name), .optText(person.company), .optText(person.role),
            .optText(person.notes), .date(person.createdAt), .date(person.updatedAt)
        ])
        // Voices are added here and never removed here.
        //
        // This used to delete every link and rewrite them from `speakerIDs`,
        // which meant that saving an edited name from a `Person` fetched before
        // a `linkVoice` silently deleted the newer voice - a lost update with no
        // error and nothing on screen to notice. Editing someone's name is not a
        // statement about which voices are theirs. Removal has its own explicit
        // call, `unlinkVoice`, which is the only thing that should ever take a
        // voice away from a person.
        for speakerID in person.speakerIDs {
            try run("INSERT OR IGNORE INTO person_speaker (person_id, speaker_id) VALUES (?, ?)", [.text(person.id), .text(speakerID)])
        }
        return person
    }

    func person(id: String) throws -> Person? {
        guard var person = try query(
            "SELECT id, name, company, role, notes, created_at, updated_at FROM person WHERE id = ?",
            [.text(id)],
            map: { stmt in
            Person(
                id: self.columnText(stmt, 0) ?? "",
                name: self.columnText(stmt, 1) ?? "",
                company: self.columnText(stmt, 2),
                role: self.columnText(stmt, 3),
                notes: self.columnText(stmt, 4),
                speakerIDs: [],
                createdAt: self.columnDate(stmt, 5) ?? Date(),
                updatedAt: self.columnDate(stmt, 6) ?? Date()
            )
        }).first else { return nil }
        person.speakerIDs = try query("SELECT speaker_id FROM person_speaker WHERE person_id = ?", [.text(id)]) {
            self.columnText($0, 0) ?? ""
        }
        return person
    }

    func allPersons() throws -> [Person] {
        let ids = try query("SELECT id FROM person ORDER BY name") { self.columnText($0, 0) ?? "" }
        return try ids.compactMap { try person(id: $0) }
    }

    func deletePerson(id: String) throws {
        try run("DELETE FROM person WHERE id = ?", [.text(id)])
        try run("DELETE FROM person_speaker WHERE person_id = ?", [.text(id)])
    }

    // MARK: - Voice links (Person <-> voice)

    /// Links a voice (a `SpeakerDirectory.Speaker.id`, or any other stable
    /// id a caller uses the same way - see `MeetingSegment.profileID`) to a
    /// person. A voice belongs to at most one person, so linking one that
    /// is already somebody else's moves it rather than creating a second
    /// owner - `person_speaker` is deleted for that `speakerID` first, so
    /// there is never more than one row naming it.
    ///
    /// Throws `.notFound` when `personID` names nobody this store knows -
    /// this is deliberate, not defensive dressing: it is what lets
    /// `SpeakerAssignment.assignToPerson` roll back its segment write when
    /// the link half of that call fails, so a segment can never end up
    /// carrying a voice id the knowledge store does not also know is that
    /// person's.
    @discardableResult
    func linkVoice(speakerID: String, toPerson personID: String) throws -> VoiceLinkResult {
        guard try person(id: personID) != nil else {
            throw KnowledgeStoreError.notFound("person \(personID)")
        }
        let previousPersonID = try query(
            "SELECT person_id FROM person_speaker WHERE speaker_id = ?", [.text(speakerID)]
        ) { self.columnText($0, 0) ?? "" }.first

        try run("DELETE FROM person_speaker WHERE speaker_id = ?", [.text(speakerID)])
        try run(
            "INSERT INTO person_speaker (person_id, speaker_id) VALUES (?, ?)",
            [.text(personID), .text(speakerID)]
        )

        if let previousPersonID, previousPersonID != personID {
            return .moved(from: previousPersonID)
        }
        return .attached
    }

    /// Detaches a voice from whoever it belongs to, if anyone. A voice that
    /// was never linked is left alone - not an error, just nothing to undo.
    func unlinkVoice(speakerID: String) throws {
        try run("DELETE FROM person_speaker WHERE speaker_id = ?", [.text(speakerID)])
    }

    /// The person this voice belongs to, or nil when it is unlinked - a
    /// voice with nobody's name on it yet is not, in the words of the
    /// invariant this closes, "anybody" as far as the knowledge base goes.
    func person(forVoice speakerID: String) throws -> Person? {
        guard let personID = (try query(
            "SELECT person_id FROM person_speaker WHERE speaker_id = ?", [.text(speakerID)]
        ) { self.columnText($0, 0) ?? "" }).first else { return nil }
        return try person(id: personID)
    }

    /// Every voice known to belong to this person. Plural, because one
    /// person can be heard under more than one voice print - different
    /// rooms, different microphones, before or after they were linked.
    func voices(of personID: String) throws -> [String] {
        try query("SELECT speaker_id FROM person_speaker WHERE person_id = ?", [.text(personID)]) {
            self.columnText($0, 0) ?? ""
        }
    }

    // MARK: - Project

    @discardableResult
    func upsertProject(_ project: Project) throws -> Project {
        try run("""
            INSERT INTO project (id, name, objective, constraints, started_at, due_at, notes, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, objective = excluded.objective, constraints = excluded.constraints,
                started_at = excluded.started_at, due_at = excluded.due_at, notes = excluded.notes,
                updated_at = excluded.updated_at
            """, [
            .text(project.id), .text(project.name), .optText(project.objective), .optText(project.constraints),
            .optDate(project.startedAt), .optDate(project.dueAt), .optText(project.notes),
            .date(project.createdAt), .date(project.updatedAt)
        ])
        return project
    }

    func project(id: String) throws -> Project? {
        try query("""
            SELECT id, name, objective, constraints, started_at, due_at, notes, created_at, updated_at
            FROM project WHERE id = ?
            """, [.text(id)]
        ) { stmt in
            Project(
                id: self.columnText(stmt, 0) ?? "",
                name: self.columnText(stmt, 1) ?? "",
                objective: self.columnText(stmt, 2),
                constraints: self.columnText(stmt, 3),
                startedAt: self.columnDate(stmt, 4),
                dueAt: self.columnDate(stmt, 5),
                notes: self.columnText(stmt, 6),
                createdAt: self.columnDate(stmt, 7) ?? Date(),
                updatedAt: self.columnDate(stmt, 8) ?? Date()
            )
        }.first
    }

    func allProjects() throws -> [Project] {
        try query("""
            SELECT id, name, objective, constraints, started_at, due_at, notes, created_at, updated_at
            FROM project ORDER BY name
            """
        ) { stmt in
            Project(
                id: self.columnText(stmt, 0) ?? "",
                name: self.columnText(stmt, 1) ?? "",
                objective: self.columnText(stmt, 2),
                constraints: self.columnText(stmt, 3),
                startedAt: self.columnDate(stmt, 4),
                dueAt: self.columnDate(stmt, 5),
                notes: self.columnText(stmt, 6),
                createdAt: self.columnDate(stmt, 7) ?? Date(),
                updatedAt: self.columnDate(stmt, 8) ?? Date()
            )
        }
    }

    func deleteProject(id: String) throws {
        try run("DELETE FROM project WHERE id = ?", [.text(id)])
        try run("DELETE FROM meeting_project WHERE project_id = ?", [.text(id)])
    }

    // MARK: - Meeting <-> Project

    /// Attaches a meeting to a project. A meeting belongs to at most one
    /// project - `meeting_id` is the table's primary key, so attaching it
    /// to a second project moves it rather than adding a second row.
    func attachMeeting(_ meetingID: String, toProject projectID: String) throws {
        try run("""
            INSERT INTO meeting_project (meeting_id, project_id) VALUES (?, ?)
            ON CONFLICT(meeting_id) DO UPDATE SET project_id = excluded.project_id
            """, [.text(meetingID), .text(projectID)])
    }

    /// Detaches a meeting from whichever project it belongs to, if any.
    func detachMeeting(_ meetingID: String) throws {
        try run("DELETE FROM meeting_project WHERE meeting_id = ?", [.text(meetingID)])
    }

    func meetings(inProject projectID: String) throws -> [StoredMeeting] {
        let ids = try query(
            "SELECT meeting_id FROM meeting_project WHERE project_id = ?", [.text(projectID)]
        ) { self.columnText($0, 0) ?? "" }
        return try ids.compactMap { try meeting(id: $0) }
    }

    func project(ofMeeting meetingID: String) throws -> Project? {
        guard let projectID = (try query(
            "SELECT project_id FROM meeting_project WHERE meeting_id = ?", [.text(meetingID)]
        ) { self.columnText($0, 0) ?? "" }).first else { return nil }
        return try project(id: projectID)
    }

    // MARK: - Document

    @discardableResult
    func upsertDocument(_ document: KnowledgeDocument) throws -> KnowledgeDocument {
        try run("""
            INSERT INTO document (id, title, source_path, checksum, extracted_at, byte_count, project_id, person_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title, source_path = excluded.source_path, checksum = excluded.checksum,
                extracted_at = excluded.extracted_at, byte_count = excluded.byte_count,
                project_id = excluded.project_id, person_id = excluded.person_id
            """, [
            .text(document.id), .text(document.title), .optText(document.sourcePath), .text(document.checksum),
            .date(document.extractedAt), .int(Int64(document.byteCount)), .optText(document.projectID), .optText(document.personID)
        ])
        try indexText(source: .document, refID: document.id, meetingID: nil, projectID: document.projectID, text: document.title)
        return document
    }

    func document(id: String) throws -> KnowledgeDocument? {
        try query("""
            SELECT id, title, source_path, checksum, extracted_at, byte_count, project_id, person_id
            FROM document WHERE id = ?
            """, [.text(id)]
        ) { stmt in
            KnowledgeDocument(
                id: self.columnText(stmt, 0) ?? "",
                title: self.columnText(stmt, 1) ?? "",
                sourcePath: self.columnText(stmt, 2),
                checksum: self.columnText(stmt, 3) ?? "",
                extractedAt: self.columnDate(stmt, 4) ?? Date(),
                byteCount: Int(self.columnInt(stmt, 5)),
                projectID: self.columnText(stmt, 6),
                personID: self.columnText(stmt, 7)
            )
        }.first
    }

    func allDocuments() throws -> [KnowledgeDocument] {
        try query("""
            SELECT id, title, source_path, checksum, extracted_at, byte_count, project_id, person_id
            FROM document ORDER BY extracted_at
            """
        ) { stmt in
            KnowledgeDocument(
                id: self.columnText(stmt, 0) ?? "",
                title: self.columnText(stmt, 1) ?? "",
                sourcePath: self.columnText(stmt, 2),
                checksum: self.columnText(stmt, 3) ?? "",
                extractedAt: self.columnDate(stmt, 4) ?? Date(),
                byteCount: Int(self.columnInt(stmt, 5)),
                projectID: self.columnText(stmt, 6),
                personID: self.columnText(stmt, 7)
            )
        }
    }

    func deleteDocument(id: String) throws {
        for chunkID in try chunkIDs(documentID: id) {
            try removeFromIndex(source: .chunk, refID: chunkID)
        }
        try run("DELETE FROM document_chunk WHERE document_id = ?", [.text(id)])
        try run("DELETE FROM document WHERE id = ?", [.text(id)])
        try removeFromIndex(source: .document, refID: id)
    }

    private func document(sourcePath: String) throws -> KnowledgeDocument? {
        let ids = try query("SELECT id FROM document WHERE source_path = ?", [.text(sourcePath)]) {
            self.columnText($0, 0) ?? ""
        }
        guard let id = ids.first else { return nil }
        return try document(id: id)
    }

    // MARK: - Document ingest (extraction + chunking meet storage here)

    /// What `KnowledgeStore.ingest(document:chunks:)` actually did.
    ///
    /// `.unchanged` means the same source path was already stored under
    /// the same checksum - nothing was written. `.changed` means the
    /// checksum differed: the document's chunks were replaced and
    /// `extractedAt` moved forward, and `previous`/`current` let a caller
    /// diff what a citation used to point at against what it points at
    /// now. `.inserted` is a brand new document (no existing row for its
    /// `sourcePath`, or no `sourcePath` at all).
    enum DocumentIngestOutcome: Equatable {
        case inserted(KnowledgeDocument)
        case unchanged(KnowledgeDocument)
        case changed(previous: KnowledgeDocument, current: KnowledgeDocument)
    }

    /// Stores a document and its chunks, keyed on `sourcePath` so
    /// re-ingesting the same file finds what is already there:
    ///
    /// - No existing row for this path (or no `sourcePath` at all): insert
    ///   fresh, using `document.id`.
    /// - An existing row with the **same** checksum: no-op - nothing is
    ///   written, and the stored document is handed back so a caller
    ///   never has to re-fetch it.
    /// - An existing row with a **different** checksum: the document
    ///   changed underneath whatever cited it. The existing row's `id` is
    ///   kept (so an old citation by document id still resolves) while
    ///   its title/checksum/extractedAt/byteCount are updated from
    ///   `document`, its chunks are replaced with `chunks`, and both the
    ///   old and new document values come back so a caller can find every
    ///   claim citing the old chunks (`documentsChangedSince` is the
    ///   sweep for "what changed since I last looked").
    @discardableResult
    func ingest(document: KnowledgeDocument, chunks: [DocumentChunk]) throws -> DocumentIngestOutcome {
        let existing: KnowledgeDocument?
        if let sourcePath = document.sourcePath {
            existing = try self.document(sourcePath: sourcePath)
        } else {
            existing = try self.document(id: document.id)
        }

        guard let existing else {
            try upsertDocument(document)
            try replaceChunks(documentID: document.id, chunks: chunks)
            return .inserted(document)
        }

        if existing.checksum == document.checksum {
            return .unchanged(existing)
        }

        let updated = KnowledgeDocument(
            id: existing.id,
            title: document.title,
            sourcePath: document.sourcePath ?? existing.sourcePath,
            checksum: document.checksum,
            extractedAt: document.extractedAt,
            byteCount: document.byteCount,
            projectID: document.projectID ?? existing.projectID,
            personID: document.personID ?? existing.personID
        )
        try upsertDocument(updated)
        let remapped = chunks.enumerated().map { ordinal, chunk in
            DocumentChunk(
                documentID: updated.id,
                ordinal: ordinal,
                startOffset: chunk.startOffset,
                endOffset: chunk.endOffset,
                text: chunk.text
            )
        }
        try replaceChunks(documentID: updated.id, chunks: remapped)
        return .changed(previous: existing, current: updated)
    }

    /// Every document whose `extractedAt` is at or after `date` - what a
    /// caller sweeps after a re-ingest to find every document that
    /// changed since it last checked, then look up whatever cites those
    /// document ids.
    func documentsChangedSince(_ date: Date) throws -> [KnowledgeDocument] {
        let ids = try query(
            "SELECT id FROM document WHERE extracted_at >= ? ORDER BY extracted_at",
            [.text(Self.isoFormatter.string(from: date))]
        ) { self.columnText($0, 0) ?? "" }
        return try ids.compactMap { try document(id: $0) }
    }

    func chunks(documentID: String) throws -> [DocumentChunk] {
        try query("""
            SELECT id, document_id, ordinal, start_offset, end_offset, text
            FROM document_chunk WHERE document_id = ? ORDER BY ordinal
            """, [.text(documentID)]
        ) { stmt in
            DocumentChunk(
                id: self.columnText(stmt, 0) ?? "",
                documentID: self.columnText(stmt, 1) ?? "",
                ordinal: Int(self.columnInt(stmt, 2)),
                startOffset: Int(self.columnInt(stmt, 3)),
                endOffset: Int(self.columnInt(stmt, 4)),
                text: self.columnText(stmt, 5) ?? ""
            )
        }
    }

    private func chunkIDs(documentID: String) throws -> [String] {
        try query("SELECT id FROM document_chunk WHERE document_id = ?", [.text(documentID)]) {
            self.columnText($0, 0) ?? ""
        }
    }

    /// Deletes whatever chunks `documentID` currently has - from both the
    /// table and the search index - and inserts `chunks` in their place.
    /// Used for both a fresh ingest (nothing to delete) and a changed-file
    /// re-ingest (the old chunks are exactly what a stale citation would
    /// otherwise keep matching).
    private func replaceChunks(documentID: String, chunks: [DocumentChunk]) throws {
        for chunkID in try chunkIDs(documentID: documentID) {
            try removeFromIndex(source: .chunk, refID: chunkID)
        }
        try run("DELETE FROM document_chunk WHERE document_id = ?", [.text(documentID)])
        for chunk in chunks {
            try run("""
                INSERT INTO document_chunk (id, document_id, ordinal, start_offset, end_offset, text)
                VALUES (?, ?, ?, ?, ?, ?)
                """, [
                .text(chunk.id), .text(documentID), .int(Int64(chunk.ordinal)),
                .int(Int64(chunk.startOffset)), .int(Int64(chunk.endOffset)), .text(chunk.text)
            ])
            try indexText(source: .chunk, refID: chunk.id, meetingID: nil, projectID: nil, text: chunk.text)
        }
    }

    // MARK: - Claim (propose / confirm / reject / supersede)

    private func persistClaim(_ claim: Claim) throws {
        try run("""
            INSERT INTO claim (id, text, meeting_id, speaker_id, person_id, extracted_at, confidence, status, supersedes_id, last_edited_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                text = excluded.text, meeting_id = excluded.meeting_id, speaker_id = excluded.speaker_id,
                person_id = excluded.person_id, confidence = excluded.confidence, status = excluded.status,
                supersedes_id = excluded.supersedes_id, last_edited_at = excluded.last_edited_at
            """, [
            .text(claim.id), .text(claim.text), .optText(claim.meetingID), .optText(claim.speakerID),
            .optText(claim.personID), .date(claim.extractedAt), .optDouble(claim.confidence),
            .text(claim.status.rawValue), .optText(claim.supersedesID), .optDate(claim.lastEditedAt)
        ])
        try run("DELETE FROM claim_segment WHERE claim_id = ?", [.text(claim.id)])
        for segmentID in claim.segmentIDs {
            try run("INSERT OR IGNORE INTO claim_segment (claim_id, segment_id) VALUES (?, ?)", [.text(claim.id), .text(segmentID)])
        }
        // `document_id` is resolved and frozen here, at citation time - see
        // migration 4's comment for why that is what keeps the citation
        // findable after the chunk itself is gone.
        try run("DELETE FROM claim_chunk WHERE claim_id = ?", [.text(claim.id)])
        for chunkID in claim.chunkIDs {
            let documentID = try self.documentID(forChunk: chunkID)
            try run(
                "INSERT OR IGNORE INTO claim_chunk (claim_id, chunk_id, document_id) VALUES (?, ?, ?)",
                [.text(claim.id), .text(chunkID), .optText(documentID)]
            )
        }
        try indexText(source: .claim, refID: claim.id, meetingID: claim.meetingID, projectID: nil, text: claim.text)
    }

    /// Stores a freshly proposed claim exactly as constructed - `Claim.init`
    /// already refused one with neither `segmentIDs` nor `chunkIDs`, so
    /// there is nothing left for the store to validate before persisting it
    /// `.proposed`.
    @discardableResult
    func proposeClaim(_ claim: Claim) throws -> Claim {
        try persistClaim(claim)
        return claim
    }

    func claim(id: String) throws -> Claim? {
        guard var claim = try query("""
            SELECT id, text, meeting_id, speaker_id, person_id, extracted_at, confidence, status, supersedes_id, last_edited_at
            FROM claim WHERE id = ?
            """, [.text(id)],
            map: { stmt -> Claim in
            Claim(
                rehydrating: self.columnText(stmt, 0) ?? "",
                text: self.columnText(stmt, 1) ?? "",
                meetingID: self.columnText(stmt, 2),
                segmentIDs: [],
                chunkIDs: [],
                speakerID: self.columnText(stmt, 3),
                personID: self.columnText(stmt, 4),
                extractedAt: self.columnDate(stmt, 5) ?? Date(),
                confidence: self.columnDouble(stmt, 6),
                status: ClaimStatus(rawValue: self.columnText(stmt, 7) ?? "") ?? .proposed,
                supersedesID: self.columnText(stmt, 8),
                lastEditedAt: self.columnDate(stmt, 9)
            )
        }).first else { return nil }
        claim.segmentIDs = try query("SELECT segment_id FROM claim_segment WHERE claim_id = ?", [.text(id)]) {
            self.columnText($0, 0) ?? ""
        }
        claim.chunkIDs = try query("SELECT chunk_id FROM claim_chunk WHERE claim_id = ?", [.text(id)]) {
            self.columnText($0, 0) ?? ""
        }
        return claim
    }

    func allClaims() throws -> [Claim] {
        let ids = try query("SELECT id FROM claim ORDER BY extracted_at") { self.columnText($0, 0) ?? "" }
        return try ids.compactMap { try claim(id: $0) }
    }

    /// The click that confirms a proposed claim. This, `rejectClaim`, and
    /// `supersedeClaim` below are the only ways a stored claim's status
    /// ever changes - there is no general "update claim status" call.
    @discardableResult
    func confirmClaim(_ id: String, at date: Date = Date()) throws -> Claim {
        guard var claim = try claim(id: id) else { throw KnowledgeStoreError.notFound("claim \(id)") }
        claim.confirm(at: date)
        try persistClaim(claim)
        return claim
    }

    @discardableResult
    func rejectClaim(_ id: String, at date: Date = Date()) throws -> Claim {
        guard var claim = try claim(id: id) else { throw KnowledgeStoreError.notFound("claim \(id)") }
        claim.reject(at: date)
        try persistClaim(claim)
        return claim
    }

    /// Supersedes `oldClaimID` with a brand new claim carrying `newText`.
    /// The old claim's status becomes `.superseded` - it stays in the table,
    /// fully readable - and the new claim's `supersedesID` points back at
    /// it, so the relationship reads in either direction. Both are
    /// returned so a caller never has to guess the new claim's id.
    @discardableResult
    func supersedeClaim(
        _ oldClaimID: String,
        with newText: String,
        segmentIDs: [String]? = nil,
        chunkIDs: [String]? = nil,
        confidence: Double? = nil,
        at date: Date = Date()
    ) throws -> (old: Claim, new: Claim) {
        guard var old = try claim(id: oldClaimID) else { throw KnowledgeStoreError.notFound("claim \(oldClaimID)") }
        guard let new = Claim(
            text: newText,
            meetingID: old.meetingID,
            segmentIDs: segmentIDs ?? old.segmentIDs,
            chunkIDs: chunkIDs ?? old.chunkIDs,
            speakerID: old.speakerID,
            personID: old.personID,
            extractedAt: date,
            confidence: confidence,
            supersedesID: old.id
        ) else {
            throw KnowledgeStoreError.noCitations
        }
        old.markSuperseded(by: new.id, at: date)
        try persistClaim(old)
        try persistClaim(new)
        return (old, new)
    }

    func deleteClaim(id: String) throws {
        try run("DELETE FROM claim WHERE id = ?", [.text(id)])
        try run("DELETE FROM claim_segment WHERE claim_id = ?", [.text(id)])
        try run("DELETE FROM claim_chunk WHERE claim_id = ?", [.text(id)])
        try removeFromIndex(source: .claim, refID: id)
    }

    // MARK: - Claim <-> Document (via chunk citations)

    /// Every claim citing at least one chunk of `documentID` - found through
    /// `claim_chunk.document_id`, which is captured once at citation time
    /// and never rewritten, so this still finds a claim after its cited
    /// chunk has been deleted by a re-ingest (`ingest(document:chunks:)`
    /// replaces a changed document's chunks; it never touches
    /// `claim_chunk`). A claim found this way may or may not still have a
    /// live chunk behind every citation - `orphanedChunkIDs(for:)` is how a
    /// caller tells which.
    func claimsCiting(documentID: String) throws -> [Claim] {
        let ids = try query(
            "SELECT DISTINCT claim_id FROM claim_chunk WHERE document_id = ?", [.text(documentID)]
        ) { self.columnText($0, 0) ?? "" }
        return try ids.compactMap { try claim(id: $0) }
    }

    /// Every claim standing on a document that changed on or after `date` -
    /// the sweep `documentsChangedSince` alone could not answer, because a
    /// changed checksum says which documents moved but not who cited them.
    /// Chains `documentsChangedSince(date)` into `claimsCiting(documentID:)`
    /// for each, deduplicated so a claim citing two changed documents is
    /// only listed once.
    func claimsAffectedByChangedDocuments(since date: Date) throws -> [Claim] {
        var seen = Set<String>()
        var result: [Claim] = []
        for document in try documentsChangedSince(date) {
            for claim in try claimsCiting(documentID: document.id) {
                guard !seen.contains(claim.id) else { continue }
                seen.insert(claim.id)
                result.append(claim)
            }
        }
        return result
    }

    /// Chunk ids `claim` cites that no longer exist in `document_chunk` -
    /// e.g. because the document behind them was re-ingested with different
    /// bytes and `replaceChunks` deleted the old chunks. The citation is
    /// never silently dropped to make this true: `claim.chunkIDs` still
    /// names the dead id, and `claimsCiting(documentID:)` still finds the
    /// claim through the frozen `document_id` on `claim_chunk` - this is
    /// simply how a caller learns that a citation stopped quoting anything
    /// real, so a person can be asked to re-confirm or supersede the claim
    /// instead of trusting a citation that quietly went stale.
    func orphanedChunkIDs(for claim: Claim) throws -> [String] {
        guard !claim.chunkIDs.isEmpty else { return [] }
        var orphaned: [String] = []
        for chunkID in claim.chunkIDs {
            let exists = try query("SELECT 1 FROM document_chunk WHERE id = ? LIMIT 1", [.text(chunkID)]) { _ in true }.first ?? false
            if !exists { orphaned.append(chunkID) }
        }
        return orphaned
    }

    // MARK: - Contradiction

    /// Live claims (`.proposed` or `.confirmed`) paired up as unable to both
    /// be true, restricted to claims from the same meeting - see
    /// `ClaimExtraction.subjectKey(for:)` and `.polarity(of:)` for what
    /// "same subject, opposite polarity" means and what it misses. This
    /// never resolves anything: a pair found here stays exactly as
    /// contradictory until a person confirms one and calls
    /// `supersedeClaim`/`rejectClaim` on the other, or a person looks and
    /// decides it was never really a contradiction at all.
    ///
    /// Restricting pairs to the same meeting is deliberate, not an
    /// oversight: two claims that merely use the same words in unrelated
    /// meetings are far more likely to be a false positive than a real
    /// contradiction, and a false positive is the failure this heuristic is
    /// built to avoid.
    func contradictions() throws -> [ClaimContradiction] {
        let live = try allClaims().filter { $0.status == .proposed || $0.status == .confirmed }
        let byMeeting = Dictionary(grouping: live.filter { $0.meetingID != nil }, by: { $0.meetingID! })

        var result: [ClaimContradiction] = []
        for (_, claims) in byMeeting {
            guard claims.count > 1 else { continue }
            for i in 0..<(claims.count - 1) {
                let subjectA = ClaimExtraction.subjectKey(for: claims[i].text)
                let polarityA = ClaimExtraction.polarity(of: claims[i].text)
                guard !subjectA.isEmpty else { continue }
                for j in (i + 1)..<claims.count {
                    let subjectB = ClaimExtraction.subjectKey(for: claims[j].text)
                    let shared = subjectA.intersection(subjectB)
                    guard ClaimExtraction.sharesSubject(subjectA, subjectB) else { continue }
                    let polarityB = ClaimExtraction.polarity(of: claims[j].text)
                    guard polarityA != polarityB else { continue }
                    result.append(ClaimContradiction(first: claims[i], second: claims[j], sharedSubjectWords: shared))
                }
            }
        }
        return result
    }

    // MARK: - Task

    @discardableResult
    func upsertTask(_ task: KnowledgeTask) throws -> KnowledgeTask {
        try run("""
            INSERT INTO task (id, text, owner_person_id, status, due_at, source_claim_id, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                text = excluded.text, owner_person_id = excluded.owner_person_id, status = excluded.status,
                due_at = excluded.due_at, source_claim_id = excluded.source_claim_id
            """, [
            .text(task.id), .text(task.text), .optText(task.ownerPersonID), .text(task.status.rawValue),
            .optDate(task.dueAt), .optText(task.sourceClaimID), .date(task.createdAt)
        ])
        try run("DELETE FROM task_segment WHERE task_id = ?", [.text(task.id)])
        for segmentID in task.sourceSegmentIDs {
            try run("INSERT OR IGNORE INTO task_segment (task_id, segment_id) VALUES (?, ?)", [.text(task.id), .text(segmentID)])
        }
        return task
    }

    func task(id: String) throws -> KnowledgeTask? {
        guard var task = try query("""
            SELECT id, text, owner_person_id, status, due_at, source_claim_id, created_at
            FROM task WHERE id = ?
            """, [.text(id)],
            map: { stmt -> KnowledgeTask in
            KnowledgeTask(
                id: self.columnText(stmt, 0) ?? "",
                text: self.columnText(stmt, 1) ?? "",
                ownerPersonID: self.columnText(stmt, 2),
                status: KnowledgeTaskStatus(rawValue: self.columnText(stmt, 3) ?? "") ?? .open,
                dueAt: self.columnDate(stmt, 4),
                sourceClaimID: self.columnText(stmt, 5),
                sourceSegmentIDs: [],
                createdAt: self.columnDate(stmt, 6) ?? Date()
            )
        }).first else { return nil }
        task.sourceSegmentIDs = try query("SELECT segment_id FROM task_segment WHERE task_id = ?", [.text(id)]) {
            self.columnText($0, 0) ?? ""
        }
        return task
    }

    func allTasks() throws -> [KnowledgeTask] {
        let ids = try query("SELECT id FROM task ORDER BY created_at") { self.columnText($0, 0) ?? "" }
        return try ids.compactMap { try task(id: $0) }
    }

    func deleteTask(id: String) throws {
        try run("DELETE FROM task WHERE id = ?", [.text(id)])
        try run("DELETE FROM task_segment WHERE task_id = ?", [.text(id)])
    }

    /// The click that marks a task done. This, `dropTask`, and `reopenTask`
    /// below are the only ways a stored task's status ever changes - there
    /// is no general "update task status" call, the same shape
    /// `confirmClaim`/`rejectClaim` already follow for claims.
    @discardableResult
    func completeTask(_ id: String) throws -> KnowledgeTask {
        guard var task = try task(id: id) else { throw KnowledgeStoreError.notFound("task \(id)") }
        task.complete()
        return try upsertTask(task)
    }

    /// The click that marks a task dropped. The row is not deleted - a
    /// dropped task stays fully readable, exactly as `task(id:)` and
    /// `allTasks()` already show it.
    @discardableResult
    func dropTask(_ id: String) throws -> KnowledgeTask {
        guard var task = try task(id: id) else { throw KnowledgeStoreError.notFound("task \(id)") }
        task.drop()
        return try upsertTask(task)
    }

    /// Reopens a task that was marked done or dropped.
    @discardableResult
    func reopenTask(_ id: String) throws -> KnowledgeTask {
        guard var task = try task(id: id) else { throw KnowledgeStoreError.notFound("task \(id)") }
        task.reopen()
        return try upsertTask(task)
    }

    /// Every task citing at least one segment of this meeting - through
    /// `task_segment`, not a `meeting_id` column on `task` itself, because a
    /// task's meeting is exactly whatever meeting its citing segments
    /// belong to, never a separately maintained field that could drift from
    /// that. A hand-entered task with no segment citation belongs to no
    /// meeting here, the same way a chunk-only claim belongs to no meeting.
    func tasks(forMeeting meetingID: String) throws -> [KnowledgeTask] {
        let ids = try query("""
            SELECT DISTINCT task_segment.task_id
            FROM task_segment
            JOIN segment ON segment.segment_id = task_segment.segment_id
            WHERE segment.meeting_id = ?
            """, [.text(meetingID)]
        ) { self.columnText($0, 0) ?? "" }
        let tasks = try ids.compactMap { try task(id: $0) }
        return tasks.sorted { $0.createdAt < $1.createdAt }
    }

    /// Every task still open, across every meeting - the flat "what is
    /// outstanding right now" list.
    func openTasks() throws -> [KnowledgeTask] {
        let ids = try query(
            "SELECT id FROM task WHERE status = ? ORDER BY created_at", [.text(KnowledgeTaskStatus.open.rawValue)]
        ) { self.columnText($0, 0) ?? "" }
        return try ids.compactMap { try task(id: $0) }
    }

    /// Tasks with a `dueAt` earlier than `date`. A task with no due date
    /// never matches here - "no date" is not "any date", it is unknown, and
    /// treating it as overdue would be inventing a deadline nobody said.
    func tasks(dueBefore date: Date) throws -> [KnowledgeTask] {
        let ids = try query(
            "SELECT id FROM task WHERE due_at IS NOT NULL AND due_at < ? ORDER BY due_at",
            [.date(date)]
        ) { self.columnText($0, 0) ?? "" }
        return try ids.compactMap { try task(id: $0) }
    }

    /// What a task cites, and what that citation says about who said it and
    /// where - resolved from the segments themselves each time, never a
    /// cached copy that could drift from them. `nil` only when `taskID`
    /// names no task at all; a task that exists but cites nothing (a
    /// hand-entered one) comes back with empty `segments`, a `nil`
    /// `meeting`, and empty `speakerIDs` - that emptiness is itself the
    /// answer to "can this be traced back to what was said", which is the
    /// question this method exists to let a caller ask.
    func taskProvenance(_ taskID: String) throws -> TaskProvenance? {
        guard let task = try task(id: taskID) else { return nil }
        let segments = try task.sourceSegmentIDs.compactMap { try segment(id: $0) }
        let meetingID = segments.first?.meetingID
        let meeting = try meetingID.flatMap { try self.meeting(id: $0) }
        // Plural, and sorted, because nothing stops a task from citing
        // segments spoken by more than one diarizer label - collapsing
        // that to a single value here would hide exactly the ambiguity a
        // caller needs to see, the same reasoning `ClaimExtraction` uses to
        // leave a claim's `speakerID` nil rather than pick one.
        let speakerIDs = Array(Set(segments.map(\.speakerID))).sorted()
        return TaskProvenance(segments: segments, meeting: meeting, speakerIDs: speakerIDs)
    }

    /// Open tasks from meetings strictly before `meetingID` - the "what did
    /// we promise last time and never do" list a new meeting starts from.
    ///
    /// Ordered most-recent-meeting-first: the meeting held closest to now
    /// (but still before `meetingID`) contributes its open tasks first,
    /// then the one before that, and so on - because a carry-forward review
    /// is read top to bottom as "most likely to still be relevant", and
    /// what was promised last time is more top-of-mind than what was
    /// promised three meetings ago. Within one meeting, its own tasks sort
    /// newest-created-first for the same reason. This is ordering by
    /// *meeting* recency, not by due date - a task with no `dueAt` is not
    /// dropped or pushed to the end, it simply carries no deadline and sits
    /// wherever its meeting and creation order put it; a caller that wants
    /// "most urgent first" instead should sort the result by `dueAt`
    /// itself, treating `nil` as it sees fit.
    ///
    /// Returns `[]` when `meetingID` names no meeting this store knows
    /// about yet - there is no "before" to compare against.
    func openTasksBefore(_ meetingID: String) throws -> [KnowledgeTask] {
        guard let reference = try meeting(id: meetingID) else { return [] }
        let earlierMeetings = try allMeetings()
            .filter { $0.id != meetingID && $0.startedAt < reference.startedAt }
            .sorted { $0.startedAt > $1.startedAt }

        var result: [KnowledgeTask] = []
        for earlier in earlierMeetings {
            let open = try tasks(forMeeting: earlier.id).filter { $0.status == .open }
            result.append(contentsOf: open.sorted { $0.createdAt > $1.createdAt })
        }
        return result
    }

    // MARK: - Reachability

    /// Every person heard in this meeting - derived from the segments'
    /// voice ids resolved through `person(forVoice:)`, never a separately
    /// maintained list. A segment whose voice nobody has linked yet
    /// contributes nothing here, which is correct: an unlinked voice is
    /// not yet a person, and this list can never drift from what
    /// `linkVoice`/`unlinkVoice` currently say, because it is not a copy
    /// of that fact - it is that fact, read back.
    func people(inMeeting meetingID: String) throws -> [Person] {
        let voiceIDs = Set(try segments(meetingID: meetingID).compactMap(\.profileID))
        var seen = Set<String>()
        var result: [Person] = []
        for voiceID in voiceIDs {
            guard let candidate = try person(forVoice: voiceID), !seen.contains(candidate.id) else { continue }
            seen.insert(candidate.id)
            result.append(candidate)
        }
        return result.sorted { $0.name < $1.name }
    }

    /// Every meeting this person was heard in - derived the same way, from
    /// their linked voices and whichever segments carry one of them.
    func meetings(ofPerson personID: String) throws -> [StoredMeeting] {
        let voiceIDs = try voices(of: personID)
        guard !voiceIDs.isEmpty else { return [] }
        let placeholders = voiceIDs.map { _ in "?" }.joined(separator: ", ")
        let meetingIDs = try query(
            "SELECT DISTINCT meeting_id FROM segment WHERE profile_id IN (\(placeholders))",
            voiceIDs.map { SQLiteValue.text($0) }
        ) { self.columnText($0, 0) ?? "" }
        return try meetingIDs.compactMap { try meeting(id: $0) }
    }

    /// Every claim attributed to this person, directly - `claim.person_id`
    /// already carries this whenever one was set when the claim was
    /// proposed or edited.
    func claims(ofPerson personID: String) throws -> [Claim] {
        let ids = try query(
            "SELECT id FROM claim WHERE person_id = ? ORDER BY extracted_at", [.text(personID)]
        ) { self.columnText($0, 0) ?? "" }
        return try ids.compactMap { try claim(id: $0) }
    }

    /// Every task owned by this person.
    func tasks(ofPerson personID: String) throws -> [KnowledgeTask] {
        let ids = try query(
            "SELECT id FROM task WHERE owner_person_id = ? ORDER BY created_at", [.text(personID)]
        ) { self.columnText($0, 0) ?? "" }
        return try ids.compactMap { try task(id: $0) }
    }

    /// Every project this person appears in, derived from the meetings
    /// they were heard in and whichever project (if any) each belongs to -
    /// not a field anyone sets directly.
    func projects(ofPerson personID: String) throws -> [Project] {
        var seen = Set<String>()
        var result: [Project] = []
        for meeting in try meetings(ofPerson: personID) {
            guard let candidate = try project(ofMeeting: meeting.id), !seen.contains(candidate.id) else { continue }
            seen.insert(candidate.id)
            result.append(candidate)
        }
        return result
    }

    /// Resolves a search hit back to the person it came from, so a hit is a
    /// citation someone can actually follow, not a floating snippet. A
    /// claim hit uses its own `person_id` when one was set, and otherwise
    /// falls back to its `speaker_id` resolved as a voice; a segment hit
    /// has no person id of its own, only the voice on the segment it
    /// names; a document hit uses whatever `person_id` it was filed under.
    func person(forHit hit: KnowledgeHit) throws -> Person? {
        switch hit.source {
        case .segment:
            guard let voiceID = try segmentVoiceID(hit.id) else { return nil }
            return try person(forVoice: voiceID)
        case .claim:
            guard let claim = try claim(id: hit.id) else { return nil }
            if let personID = claim.personID { return try person(id: personID) }
            if let speakerID = claim.speakerID { return try person(forVoice: speakerID) }
            return nil
        case .document:
            guard let document = try document(id: hit.id), let personID = document.personID else { return nil }
            return try person(id: personID)
        case .chunk:
            guard let documentID = try documentID(forChunk: hit.id),
                  let document = try document(id: documentID),
                  let personID = document.personID else { return nil }
            return try person(id: personID)
        }
    }

    /// Resolves a search hit back to the project it came from: a document
    /// or chunk hit carries its own project id directly (already resolved
    /// onto `hit.projectID` for a chunk by `search`), a segment or claim
    /// hit reaches one (if any) through the meeting it belongs to.
    func project(forHit hit: KnowledgeHit) throws -> Project? {
        if hit.source == .document || hit.source == .chunk, let projectID = hit.projectID {
            return try project(id: projectID)
        }
        guard let meetingID = hit.meetingID else { return nil }
        return try project(ofMeeting: meetingID)
    }

    private func documentID(forChunk chunkID: String) throws -> String? {
        try query("SELECT document_id FROM document_chunk WHERE id = ?", [.text(chunkID)]) {
            self.columnText($0, 0) ?? ""
        }.first
    }

    private func segmentVoiceID(_ segmentID: String) throws -> String? {
        let rows = try query(
            "SELECT profile_id FROM segment WHERE segment_id = ?", [.text(segmentID)]
        ) { stmt in self.columnText(stmt, 0) }
        guard let first = rows.first else { return nil }
        return first
    }
}
