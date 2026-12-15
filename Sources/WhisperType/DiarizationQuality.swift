import FluidAudio
import Foundation

/// The measurement an earlier diarization review found missing: not a fix to the
/// diarizer, a way to say whether one is working at all.
///
/// The project's one diarization number, for months, was a speech ratio - the
/// fraction of audio a VAD calls speech - which says nothing about whether
/// speakers are told apart. Measured on real audio holding three or more
/// people, the diarizer returned one speaker, and nothing in the test suite
/// would have caught that, because nothing compared its output to a person's
/// account of who actually spoke. This file is that comparison, in two
/// grades: a speaker-count confusion matrix that needs nothing but a person
/// counting voices, and DER, which needs a full hand-labelled timeline but
/// answers a sharper question - not "how many speakers" but "are the right
/// stretches of audio attributed to the right person, under the best
/// possible renaming of the diarizer's own arbitrary labels".
///
/// ## Reference format: RTTM
///
/// RTTM (`SPEAKER <uri> 1 <start> <duration> <NA> <NA> <speaker-id> <NA>
/// <NA>`) is the field's own convention for "who spoke when" - NIST defined
/// it for the Rich Transcription evaluations that DER itself comes from, and
/// pyannote and every corpus this project might ever compare against
/// (VoxConverse, AMI, DIHARD) ship references in exactly this shape. Using it
/// rather than inventing a simpler one means a hand-labelled file here can be
/// checked against, or produced by, that existing tooling with no
/// translation step, and the only fields that matter for a human writing one
/// by hand - start, duration, speaker id - are three plain numbers-and-a-name
/// per line. The five `<NA>` fields are constant boilerplate, not a growing
/// cost.
enum DiarizationReferenceError: Error, CustomStringConvertible {
    /// `number` is 1-based, matching what an editor's line gutter shows, so a
    /// person fixing the file does not have to recount.
    case malformedLine(number: Int, text: String, reason: String)

    var description: String {
        switch self {
        case let .malformedLine(number, text, reason):
            return "reference line \(number) (\"\(text)\"): \(reason)"
        }
    }
}

/// Parses and writes RTTM. Pure text in, pure text out - no file I/O here, so
/// a caller decides for itself whether reading the file is something the
/// ordinary test suite is allowed to do (it is not; see
/// `DiarizerFixtureProbeTests`, gated behind `TINYVOICE_PROBE=1`).
enum DiarizationReference {

    /// Parses RTTM turns. A malformed line throws immediately, naming the
    /// line and the reason - never skips it, because a silently dropped turn
    /// is a reference file that quietly stopped meaning what it says it
    /// means. Blank lines and lines starting with `#` are comments, for a
    /// human annotating the file to leave themselves a note.
    static func parse(_ text: String) throws -> [DERSpeakerSegment] {
        var turns: [DERSpeakerSegment] = []
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (offset, rawLine) in rawLines.enumerated() {
            let lineNumber = offset + 1
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }

            let fields = line.split(separator: " ").map(String.init)
            guard fields.count == 10 else {
                throw DiarizationReferenceError.malformedLine(
                    number: lineNumber, text: line,
                    reason: "expected 10 space-separated fields, found \(fields.count)")
            }
            guard fields[0] == "SPEAKER" else {
                throw DiarizationReferenceError.malformedLine(
                    number: lineNumber, text: line,
                    reason: "first field must be SPEAKER, found \"\(fields[0])\"")
            }
            guard let start = Double(fields[3]) else {
                throw DiarizationReferenceError.malformedLine(
                    number: lineNumber, text: line,
                    reason: "start time \"\(fields[3])\" is not a number")
            }
            guard let duration = Double(fields[4]), duration > 0 else {
                throw DiarizationReferenceError.malformedLine(
                    number: lineNumber, text: line,
                    reason: "duration \"\(fields[4])\" must be a positive number")
            }
            let speaker = fields[7]
            guard speaker != "<NA>" else {
                throw DiarizationReferenceError.malformedLine(
                    number: lineNumber, text: line,
                    reason: "speaker id is the placeholder <NA> - every turn needs a real id")
            }
            turns.append(DERSpeakerSegment(speaker: speaker, start: start, end: start + duration))
        }
        return turns
    }

    /// Writes turns as RTTM, sorted by start so a hand-edited file reads in
    /// the order the recording happened, regardless of the order the caller
    /// built the array in. `uri` is RTTM's recording identifier (field 2);
    /// it means nothing to the parser above, which ignores it, but a real
    /// corpus file needs one so multiple recordings can share a directory.
    static func write(_ turns: [DERSpeakerSegment], uri: String = "reference") -> String {
        turns
            .sorted { $0.start < $1.start }
            .map { turn in
                "SPEAKER \(uri) 1 \(formatSeconds(turn.start)) "
                    + "\(formatSeconds(turn.end - turn.start)) <NA> <NA> \(turn.speaker) <NA> <NA>"
            }
            .joined(separator: "\n")
    }

    /// Millisecond precision: a choice, not a limit of the underlying Double
    /// - plenty for a turn a human placed by ear, and it keeps the file
    /// readable instead of trailing sixteen digits of binary rounding noise.
    private static func formatSeconds(_ value: Double) -> String {
        String(format: "%.3f", value)
    }
}

// MARK: - Speaker-count confusion

/// One recording's ground truth speaker count against what the diarizer
/// predicted for it. `recording` is a label for print output, not a key
/// anything is looked up by.
struct SpeakerCountObservation: Equatable {
    let recording: String
    let trueCount: Int
    let predictedCount: Int
}

/// How often the diarizer's speaker count matched reality, and what it said
/// instead when it did not - the cheapest honest diagnostic there is,
/// because it needs no frame alignment and no reference timeline, only
/// someone who listened to the recording and counted voices.
///
/// This is deliberately built before DER in this file, in the order the task
/// that produced it named: DER's optimal mapping presumes the two label sets
/// are even the same size before it goes looking for how they correspond,
/// and count confusion is the check for whether that presumption is
/// reasonable at all. That review's finding - one speaker returned for three or
/// more real ones - is a count-confusion finding; it needed no DER to be
/// damning.
struct SpeakerCountConfusion {
    let observations: [SpeakerCountObservation]

    /// `counts[trueCount][predictedCount]` = how many recordings landed
    /// there. Built once in `init` rather than recomputed per query, since
    /// every reader of this type wants some slice of the same matrix.
    let counts: [Int: [Int: Int]]

    init(_ observations: [SpeakerCountObservation]) {
        self.observations = observations
        var built: [Int: [Int: Int]] = [:]
        for obs in observations {
            built[obs.trueCount, default: [:]][obs.predictedCount, default: 0] += 1
        }
        self.counts = built
    }

    var total: Int { observations.count }

    /// Recordings where the diarizer named exactly as many speakers as are
    /// really there. Matching the count says nothing about whether it drew
    /// the boundaries in the right places - that is what DER is for - but a
    /// system that cannot even get the count right has nothing DER could
    /// call a pass.
    var exactMatches: Int { observations.filter { $0.trueCount == $0.predictedCount }.count }

    var exactMatchRate: Double { total > 0 ? Double(exactMatches) / Double(total) : 0 }

    /// Reported fewer speakers than are actually there - collapsed voices,
    /// the failure mode the earlier review measured on real multi-person
    /// audio.
    var underCounted: [SpeakerCountObservation] {
        observations.filter { $0.predictedCount < $0.trueCount }
    }

    /// Reported more speakers than are actually there - one voice split
    /// into several. `MeetingDiarizer`'s own doc comment names this as the
    /// risk on the system-audio lane, where the other party is often a
    /// single person.
    var overCounted: [SpeakerCountObservation] {
        observations.filter { $0.predictedCount > $0.trueCount }
    }

    func count(trueCount: Int, predictedCount: Int) -> Int {
        counts[trueCount]?[predictedCount] ?? 0
    }

    /// One line per (true, predicted) pair actually observed, sorted for a
    /// stable diff - this is a diagnostic dump for the probe's stdout, not a
    /// UI, so plain text is enough.
    func describe() -> String {
        counts.keys.sorted().flatMap { trueCount -> [String] in
            let row = counts[trueCount] ?? [:]
            return row.keys.sorted().map { predicted in
                "true=\(trueCount) predicted=\(predicted): \(row[predicted] ?? 0)"
            }
        }.joined(separator: "\n")
    }
}

// MARK: - DER

/// Wraps FluidAudio's own frame-wise DER
/// (`DiarizationDER.compute`, in
/// `.build/checkouts/FluidAudio/Sources/FluidAudio/Diarizer/DiarizationDER.swift`),
/// confirmed to already do the one part worth not reimplementing: the
/// Hungarian optimal mapping from hypothesis labels to reference labels
/// before any error is counted. The question DER answers is never "did the
/// labels match" - a diarizer invents its own speaker ids and is never told
/// anyone's name - it is "do the clusters correspond to the real people
/// under the best possible renaming". `DERResult.mapping` is that renaming,
/// carried through in case a caller wants to show it.
///
/// This function is a narrow, stable name for this codebase to call instead
/// of reaching into FluidAudio's diarizer internals directly, and it is
/// where the calibration below lives next to the number it explains.
enum DiarizationQuality {
    static func der(
        reference: [DERSpeakerSegment],
        hypothesis: [DERSpeakerSegment],
        frameStep: Double = 0.01,
        collar: Double = 0
    ) -> DERResult {
        DiarizationDER.compute(ref: reference, hyp: hypothesis, frameStep: frameStep, collar: collar)
    }
}

/// A DER read through published calibration, for whoever is staring at a
/// probe's stdout rather than a benchmark paper. Pyannote's own published
/// benchmark tables report roughly 8-25% DER across public corpora
/// (VoxConverse, AMI, DIHARD) for systems considered to be working, and NIST's
/// Rich Transcription evaluations - the benchmark series DER was defined
/// for - are where "commercial systems reach the high single digits" comes
/// from. A DER at or above 50% means the hypothesis is, on average, as wrong
/// as it is right: the earlier review ("Diarization: measured, and found
/// broken") is exactly this shape of failure, one speaker returned for three
/// or more real ones, which is what a DER near 100% looks like before anyone
/// runs the number.
///
/// The 25% and 50% breakpoints below are a reading aid drawn from that
/// published range, not a threshold this codebase has validated against its
/// own diarizer - a choice about where to draw the line, not a measurement.
/// The project decision log is explicit that no number is pinned here yet: "no
/// number is pinned on one file" applies as much to a DER pass/fail bar as
/// it did to `warmStartFb`.
enum DiarizationQualityBand: String, CustomStringConvertible {
    case good = "within published range for working systems (roughly <=25% DER)"
    case borderline = "above the published good-system range but below chance-level confusion (25-50% DER)"
    case notSeparating = "at or above 50% DER, consistent with a diarizer that is not separating speakers"

    var description: String { rawValue }

    static func classify(der: Double) -> DiarizationQualityBand {
        if der >= 0.5 { return .notSeparating }
        if der <= 0.25 { return .good }
        return .borderline
    }
}
