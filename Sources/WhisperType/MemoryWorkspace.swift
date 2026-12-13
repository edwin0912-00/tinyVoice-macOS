import Foundation

enum MemoryWorkspace {
    enum Mode: Int, CaseIterable {
        case search
        case today
        case project

        var title: String {
            switch self {
            case .search: return "Memory search"
            case .today: return "Daily brief"
            case .project: return "Project context"
            }
        }
    }

    struct TaskCandidate: Equatable {
        let date: Date
        let text: String
    }

    struct Result {
        let title: String
        let body: String
        let sourceCount: Int
        let taskCandidates: [TaskCandidate]
        let fileURL: URL?
        /// The dictations the answer was built from, so the window can show them
        /// instead of asking the user to trust a paragraph of model prose.
        var sources: [TranscriptLog.Entry] = []
        /// The terms that actually carried the search.
        var terms: [String] = []
        /// True when the model did not answer and this is the source-only view.
        var usedFallback: Bool = false
    }

    private static let maximumContextCharacters = 18_000

    /// A memory question is a foreground action: the user is looking at a window
    /// waiting for it. The default 180 s model timeout would read as a hang, so
    /// this path gives up early and shows the sources it already has.
    static let modelTimeout: TimeInterval = 45

    static func analyze(mode: Mode, query: String, corrector: TextCorrector, now: Date = Date()) async -> Result {
        let ranking = ranking(for: mode, query: query, now: now)
        let selected = ranking.entries
        let tasks = taskCandidates(in: selected)
        let title = mode.title
        guard !selected.isEmpty else {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let body: String
            if mode == .today {
                body = "Nothing was dictated today yet."
            } else if trimmed.isEmpty {
                body = "Say or type what you want to find."
            } else {
                body = "Nothing in the retained memory matches that."
            }
            return Result(
                title: title,
                body: body,
                sourceCount: 0,
                taskCandidates: [],
                fileURL: nil,
                sources: [],
                terms: ranking.terms
            )
        }

        let fallback = fallbackText(mode: mode, query: query, entries: selected, tasks: tasks)
        var body = fallback
        var usedFallback = true
        do {
            let answer = try await corrector.ask(
                prompt(mode: mode, query: query, entries: selected, tasks: tasks),
                timeout: modelTimeout
            )
            if !answer.isEmpty {
                body = answer
                usedFallback = false
            }
        } catch {
            body = fallback
        }
        let fileURL = writeInsight(title: title, query: query, body: body, entries: selected, now: now)
        return Result(
            title: title,
            body: body,
            sourceCount: selected.count,
            taskCandidates: tasks,
            fileURL: fileURL,
            sources: selected,
            terms: ranking.terms,
            usedFallback: usedFallback
        )
    }

    /// Words are matched on a short stem, because dictated Ukrainian inflects
    /// everything: a search for "словника" has to reach an entry that says
    /// "словник".
    static func stem(_ token: String) -> String {
        token.count > 6 ? String(token.prefix(6)) : token
    }

    static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" })
            .map(String.init)
            .filter { $0.count >= 2 }
    }

    /// A term that appears in a large share of the corpus carries no signal.
    /// Measured on a real 584-dictation log: "що" is in 32% of entries, "ми" in
    /// 25%, "з" in 24% - counting those the same as "меню", which is in one
    /// entry, is why asking a whole question used to return the noise floor.
    static let minimumUsefulWeight = 2.0

    struct Ranking {
        var entries: [TranscriptLog.Entry]
        /// The terms that actually decided the result, strongest first. Shown in
        /// the window so a bad answer can be traced to a bad question.
        var terms: [String]
    }

    /// The result of `rankItems`, generic over whatever document type was
    /// ranked - `TranscriptLog.Entry` for dictation, `MeetingSegment` for
    /// meeting search (`MeetingSearch.swift`). Same shape as `Ranking`, just
    /// not tied to one document type.
    struct GenericRanking<Item> {
        var items: [Item]
        var terms: [String]
    }

    /// The IDF-weighted stemmed ranking dictation search runs, lifted out of
    /// `rank(entries:query:limit:)` so a second corpus (meeting segments) can
    /// reuse the exact same scoring rather than reimplementing it - two
    /// different relevance behaviours in one app is a bug waiting to be
    /// reported as "search is inconsistent". `rank` below is a thin wrapper
    /// over this that keeps its own signature and behaviour unchanged.
    ///
    /// - Parameters:
    ///   - text: the text to index and match for one item.
    ///   - date: the item's date, used to break score ties and, when
    ///     `chronological` is true, to reorder the final winners back into
    ///     time order (what dictation search wants: the window reads like a
    ///     timeline). Meeting search wants relevance order instead, so it
    ///     passes `chronological: false` and the winners stay in score order.
    static func rankItems<Item>(
        _ items: [Item],
        text: (Item) -> String,
        date: (Item) -> Date,
        query: String,
        limit: Int,
        chronological: Bool = true
    ) -> GenericRanking<Item> {
        let queryTerms = tokens(query)
        guard !queryTerms.isEmpty else {
            return GenericRanking(items: Array(items.suffix(limit)), terms: [])
        }

        let documents = items.map { tokens(text($0)) }
        let total = Double(documents.count)
        var documentFrequency: [String: Int] = [:]
        for document in documents {
            for stemmed in Set(document.map(stem)) {
                documentFrequency[stemmed, default: 0] += 1
            }
        }

        func weight(_ term: String) -> Double {
            let seen = Double(documentFrequency[stem(term)] ?? 0)
            return log((total + 1) / (seen + 1))
        }

        let weighted = queryTerms.map { ($0, weight($0)) }
        let strong = weighted.filter { $0.1 >= minimumUsefulWeight }
        // A question made only of common words still gets answered, just with
        // everything it has, rather than pretending the top hits mean something.
        let used = strong.isEmpty ? weighted : strong
        guard !used.isEmpty else { return GenericRanking(items: [], terms: []) }

        var scored: [(item: Item, when: Date, score: Double)] = []
        for (item, document) in zip(items, documents) {
            var frequency: [String: Int] = [:]
            for stemmed in document.map(stem) { frequency[stemmed, default: 0] += 1 }

            var score = 0.0
            var matched = 0
            for (term, termWeight) in used {
                let count = frequency[stem(term)] ?? 0
                guard count > 0 else { continue }
                score += termWeight * (1 + log(Double(count)))
                matched += 1
            }
            guard matched > 0 else { continue }
            // Covering more of the question beats repeating one word of it.
            score *= Double(matched) / Double(used.count)
            scored.append((item, date(item), score))
        }

        // Ties are broken by recency (newest first) - the same rule for both
        // callers, since it is the same comparator either way.
        scored.sort { lhs, rhs in
            lhs.score == rhs.score ? lhs.when > rhs.when : lhs.score > rhs.score
        }
        let top = scored.prefix(limit).map(\.item)
        let ordered = chronological ? top.sorted { date($0) < date($1) } : Array(top)
        return GenericRanking(
            items: ordered,
            terms: used.sorted { $0.1 > $1.1 }.map(\.0)
        )
    }

    static func rank(entries: [TranscriptLog.Entry], query: String, limit: Int) -> Ranking {
        let generic = rankItems(
            entries,
            text: { "\($0.corrected) \($0.raw)" },
            date: { $0.date },
            query: query,
            limit: limit
        )
        return Ranking(entries: generic.items, terms: generic.terms)
    }

    static func ranked(entries: [TranscriptLog.Entry], query: String, limit: Int) -> [TranscriptLog.Entry] {
        rank(entries: entries, query: query, limit: limit).entries
    }

    static func taskCandidates(in entries: [TranscriptLog.Entry]) -> [TaskCandidate] {
        let leads = [
            "зроби", "додай", "прибери", "перевір", "знайди", "онови", "виправ", "треба", "потрібно", "давай",
            "fix", "add", "remove", "check", "find", "update", "need", "let's"
        ]
        var seen = Set<String>()
        return entries.flatMap { entry in
            entry.corrected
                .split(whereSeparator: { ".!?;\n".contains($0) })
                .compactMap { fragment -> TaskCandidate? in
                    let text = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
                    let lowered = text.lowercased()
                    guard text.count >= 8, leads.contains(where: { lowered.hasPrefix($0) }) else { return nil }
                    let key = lowered.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    guard seen.insert(key).inserted else { return nil }
                    return TaskCandidate(date: entry.date, text: text)
                }
        }
    }

    /// The whole retained history in order, with the query's matches marked and
    /// the best one identified. The scroller reads history, not a result list:
    /// the answer to "what did I say around then" is the neighbours in time, so
    /// the matches are positions inside the timeline rather than a separate set.
    struct TimelineSelection {
        var entries: [TranscriptLog.Entry]
        var matchIndices: [Int]
        var bestIndex: Int?
        var terms: [String]
    }

    static func timeline(query: String, now: Date = Date()) -> TimelineSelection {
        let all = TranscriptLog.entries(since: now.addingTimeInterval(-TranscriptLog.retention), now: now)
            .sorted { $0.date < $1.date }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !all.isEmpty else {
            return TimelineSelection(
                entries: all,
                matchIndices: [],
                bestIndex: all.isEmpty ? nil : all.count - 1,
                terms: []
            )
        }

        let ranking = rank(entries: all, query: trimmed, limit: 200)
        let matched = Set(ranking.entries.map(\.date))
        let indices = all.indices.filter { matched.contains(all[$0].date) }
        // rank() returns oldest-first among the winners; the strongest one is
        // wanted here, so it is found again by score order.
        let strongest = rank(entries: all, query: trimmed, limit: 1).entries.first
        let best = strongest.flatMap { top in all.firstIndex { $0.date == top.date } }
        return TimelineSelection(
            entries: all,
            matchIndices: indices,
            bestIndex: best ?? indices.first ?? all.count - 1,
            terms: ranking.terms
        )
    }

    private static func ranking(for mode: Mode, query: String, now: Date) -> Ranking {
        let all = TranscriptLog.entries(since: now.addingTimeInterval(-TranscriptLog.retention), now: now)
        switch mode {
        case .today:
            let today = all.filter { Calendar.current.isDate($0.date, inSameDayAs: now) }
            return Ranking(entries: today, terms: [])
        case .search, .project:
            return rank(entries: all, query: query, limit: 24)
        }
    }

    private static func prompt(mode: Mode, query: String, entries: [TranscriptLog.Entry], tasks: [TaskCandidate]) -> String {
        let source = sourceText(entries)
        let taskText = tasks.isEmpty ? "No task candidates." : tasks.map { "- \($0.text)" }.joined(separator: "\n")
        switch mode {
        case .search:
            return """
            Answer the question using only the dictated excerpts below. Be concise, do not invent facts, and cite times in parentheses.

            Question: \(query)

            EXCERPTS:
            \(source)

            TASK CANDIDATES:
            \(taskText)
            """
        case .today:
            return """
            Turn today's dictated excerpts into a compact working brief. Use these sections exactly: Done, Decisions, Open loops, Task candidates, Tone. Tone is descriptive only, never medical or diagnostic. Do not invent facts.

            EXCERPTS:
            \(source)

            TASK CANDIDATES:
            \(taskText)
            """
        case .project:
            return """
            Build a project context from the dictated excerpts that match the requested project. Use these sections exactly: Current state, Decisions, Constraints, Open loops, Next tasks. Do not invent facts.

            PROJECT OR QUESTION: \(query)

            EXCERPTS:
            \(source)

            TASK CANDIDATES:
            \(taskText)
            """
        }
    }

    private static func fallbackText(mode: Mode, query: String, entries: [TranscriptLog.Entry], tasks: [TaskCandidate]) -> String {
        var lines = [mode.title]
        if !query.isEmpty { lines.append("Query: \(query)") }
        lines.append("")
        lines.append(sourceText(entries))
        if !tasks.isEmpty {
            lines.append("\nTask candidates:")
            lines.append(contentsOf: tasks.map { "- \($0.text)" })
        }
        return lines.joined(separator: "\n")
    }

    private static func sourceText(_ entries: [TranscriptLog.Entry]) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, HH:mm"
        var remaining = maximumContextCharacters
        var lines: [String] = []
        for entry in entries.reversed() {
            let line = "[\(formatter.string(from: entry.date))] \(entry.corrected)"
            guard line.count <= remaining else { continue }
            lines.append(line)
            remaining -= line.count
        }
        return lines.reversed().joined(separator: "\n")
    }

    private static func writeInsight(title: String, query: String, body: String, entries: [TranscriptLog.Entry], now: Date) -> URL? {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AED Whisper/Insights", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let filename = title.replacingOccurrences(of: " ", with: "-").lowercased()
        let url = directory.appendingPathComponent("\(formatter.string(from: now))-\(filename).md")
        let markdown = "# \(title)\n\n\(query.isEmpty ? "" : "Query: \(query)\n\n")\(body)\n\n## Sources\n\(sourceText(entries))\n"
        do {
            try markdown.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }
}
