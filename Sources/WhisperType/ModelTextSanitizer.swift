import Foundation

/// Cleans raw model output before it is trusted as corrected dictation.
///
/// Small local models wrap the answer in reasoning blocks, announce it
/// ("Ось виправлений текст:"), fence it, or hand back the same paragraph twice.
/// Each of those is stripped here.
///
/// Every rule is *input-aware*: a fragment that also opens the source
/// transcript is never removed. A blind sanitizer eats the first word of
/// "Добре, поїхали далі" — the word is only a preamble when the speaker did
/// not say it.
enum ModelTextSanitizer {

    static func sanitize(_ raw: String, source: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        text = normalizeDashes(text)
        text = keeping(text) { stripReasoning($0) }
        text = keeping(text) { stripFrameEcho($0) }
        text = keeping(text) { unwrapDelimiters($0) }
        text = keeping(text) { stripPreamble($0, source: source) }
        text = keeping(text) { collapseDuplicate($0) }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A cleanup step may never be the reason the paste is empty. If a rule
    /// consumes everything, the step is reverted and the next one still runs.
    private static func keeping(_ text: String, _ step: (String) -> String) -> String {
        let result = step(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? text : result
    }

    // MARK: - Dashes

    /// Only the plain hyphen is ours. Models love an em dash and quietly sprinkle
    /// them through dictated text, which then looks nothing like what the user
    /// types by hand — so every long dash is folded down on the way out.
    static func normalizeDashes(_ text: String) -> String {
        var result = text
        for dash in ["—", "–", "‒", "―", "−"] {
            result = result.replacingOccurrences(of: dash, with: "-")
        }
        return result
    }

    // MARK: - Reasoning

    /// `<think>` blocks (closed, unclosed, or already-open at the prompt seam)
    /// plus the harness channel tags gemma/gpt-oss builds emit.
    static func stripReasoning(_ text: String) -> String {
        var result = text

        if let range = result.range(of: #"<\|channel\>final\n?"#, options: .regularExpression) {
            result = String(result[range.upperBound...])
        }
        result = result.replacingOccurrences(
            of: #"<\|channel\>thought[\s\S]*?<channel\|>"#,
            with: "",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?is)<think>.*?</think>"#,
            with: "",
            options: .regularExpression
        )
        // An unclosed block means the model never came back — whatever follows
        // the opening tag is reasoning, not an answer.
        result = result.replacingOccurrences(
            of: #"(?is)<think>[\s\S]*$"#,
            with: "",
            options: .regularExpression
        )
        // A stray closing tag means the block opened before the visible output.
        if let range = result.range(of: "</think>", options: [.backwards, .caseInsensitive]) {
            result = String(result[range.upperBound...])
        }
        return result
    }

    // MARK: - Prompt frame

    /// The model handed the request frame back instead of only the text.
    /// Unwrap the tags rather than reject: the payload between them is usually
    /// the corrected sentence.
    static func stripFrameEcho(_ text: String) -> String {
        var result = text
        if let inner = textBetween(result, start: "<transcription>", end: "</transcription>") {
            result = inner
        }
        for marker in ["<transcription>", "</transcription>"] {
            result = result.replacingOccurrences(of: marker, with: "")
        }
        result = result.replacingOccurrences(
            of: #"(?im)^\s*(MANDATORY|SOURCE TRANSCRIPTION)[^\n]*\n?"#,
            with: "",
            options: .regularExpression
        )
        return unwrapTaggedOutput(result)
    }

    /// Models that were told to return text sometimes invent their own wrapper
    /// (`<corrected_text>…</corrected_text>` — measured on qwen3.5:2b). Any tag
    /// pair that encloses the whole answer is packaging, not content.
    static func unwrapTaggedOutput(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<3 {
            guard let match = result.range(
                of: #"(?s)^<([A-Za-z_][A-Za-z0-9_.-]*)>\s*(.*?)\s*</\1>$"#,
                options: .regularExpression
            ), match.lowerBound == result.startIndex else {
                break
            }
            guard let open = result.range(of: ">"),
                  let close = result.range(of: "<", options: .backwards)
            else {
                break
            }
            let inner = String(result[open.upperBound..<close.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty else { break }
            result = inner
        }
        return result
    }

    // MARK: - Delimiters

    /// Code fences and matched quote pairs, only ever removed symmetrically.
    static func unwrapDelimiters(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if result.hasPrefix("```"), result.hasSuffix("```"), result.count > 6 {
            result = String(result.dropFirst(3).dropLast(3))
            // ```markdown\n … — the language tag lives on the opening line.
            if let newline = result.firstIndex(of: "\n") {
                let firstLine = result[..<newline].trimmingCharacters(in: .whitespaces)
                if !firstLine.isEmpty, firstLine.count <= 12, !firstLine.contains(" ") {
                    result = String(result[result.index(after: newline)...])
                }
            }
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let pairs: [(Character, Character)] = [("\"", "\""), ("«", "»"), ("“", "”"), ("'", "'")]
        for (open, close) in pairs {
            guard result.count > 2, result.first == open, result.last == close else { continue }
            let inner = String(result.dropFirst().dropLast())
            // Only unwrap when the quotes are the wrapper, not part of the text.
            guard !inner.contains(open), !inner.contains(close) else { continue }
            result = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    // MARK: - Preamble

    /// Announcements that end in a colon are always noise.
    private static let labelledPreambles = [
        #"^(ось|от)\s+[^\n:]{0,40}:\s*"#,
        #"^(вот|вот\s+ваш)\s+[^\n:]{0,40}:\s*"#,
        #"^(виправлений|скоригований|готовий)\s+текст\s*:\s*"#,
        #"^(исправленный|готовый)\s+текст\s*:\s*"#,
        #"^(here\s+is|here's)\s+[^\n:]{0,40}:\s*"#,
        #"^(corrected|processed|cleaned|formatted)\s+text\s*:\s*"#
    ]

    /// Bare acknowledgements. These are real words a person can dictate, so they
    /// are only removed when the source did not open with the same word.
    private static let acknowledgements = [
        "ok", "okay", "sure", "certainly",
        "добре", "гаразд", "звичайно", "зрозуміло",
        "хорошо", "конечно", "понятно"
    ]

    static func stripPreamble(_ text: String, source: String) -> String {
        var result = text

        for pattern in labelledPreambles {
            result = result.replacingOccurrences(
                of: pattern,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
        }
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)

        let sourceOpening = firstWord(of: source)
        for word in acknowledgements {
            guard sourceOpening != word else { continue }
            let pattern = "^\(NSRegularExpression.escapedPattern(for: word))\\s*[,.!:—-]+\\s+(?=\\p{L})"
            let stripped = result.replacingOccurrences(
                of: pattern,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            if stripped != result {
                result = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        return result
    }

    // MARK: - Duplication

    /// The measured failure of quantised models: the whole answer twice.
    /// Compared on normalized text, so a second pass that only re-punctuated
    /// the copy is still recognised as a copy.
    static func collapseDuplicate(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 24 else { return trimmed }

        let lines = trimmed
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if lines.count >= 2, lines.count % 2 == 0 {
            let middle = lines.count / 2
            let head = lines[..<middle].joined(separator: "\n")
            let tail = lines[middle...].joined(separator: "\n")
            if normalized(head) == normalized(tail), !normalized(head).isEmpty {
                return head.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Single-paragraph doubling: split on the sentence boundary nearest the
        // midpoint instead of the raw character midpoint.
        let words = trimmed.split(whereSeparator: \Character.isWhitespace).map(String.init)
        guard words.count >= 8, words.count % 2 == 0 else { return trimmed }
        let middle = words.count / 2
        let head = words[..<middle].joined(separator: " ")
        let tail = words[middle...].joined(separator: " ")
        if normalized(head) == normalized(tail), !normalized(head).isEmpty {
            return head.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    // MARK: - Helpers

    static func normalized(_ text: String) -> String {
        let stripped = text.unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar) || CharacterSet.whitespaces.contains(scalar)
        }
        return String(String.UnicodeScalarView(stripped))
            .lowercased()
            .split(whereSeparator: \Character.isWhitespace)
            .joined(separator: " ")
    }

    private static func firstWord(of text: String) -> String {
        normalized(text).split(separator: " ").first.map(String.init) ?? ""
    }

    private static func textBetween(_ text: String, start: String, end: String) -> String? {
        guard let startRange = text.range(of: start),
              let endRange = text.range(of: end, range: startRange.upperBound..<text.endIndex)
        else {
            return nil
        }
        let inner = String(text[startRange.upperBound..<endRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return inner.isEmpty ? nil : inner
    }
}
