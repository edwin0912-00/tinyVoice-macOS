import XCTest
@testable import AEDWhisper

/// `AssistantObservations` / `AssistantObservationsBuilder`: C3, the
/// three model-free observations built over `AssistantContext`'s own
/// inputs - see that file's doc comment for the full contract. Nothing
/// here reads or writes `~/Library/Application Support/AED Whisper`: this
/// task's own boundary forbids it, so the false-positive measurement
/// (`testFalsePositiveRateOnRealisticSentences`) runs over a generated
/// corpus rather than the real dictation log `ContradictionFalsePositiveTests`
/// reads - see that test's own comment for exactly what that does and does
/// not prove.
final class AssistantObservationsTests: XCTestCase {

    // MARK: - Fixtures

    private func segment(
        _ text: String,
        startMs: Int,
        ordinal: Int,
        speakerID: String,
        meetingID: String = "m-live"
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: .mic, ordinal: ordinal),
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: nil,
            startMs: startMs,
            endMs: startMs + 800,
            text: text,
            textEdited: nil,
            language: nil,
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: false,
            lane: .mic,
            chunkIndex: 0
        )
    }

    /// A claim built directly with `rehydrating:`, the same way
    /// `KnowledgeStore` reconstructs one from a stored row - lets a test
    /// set `status` and `meetingID` directly without going through a real
    /// store's propose/confirm round trip.
    private func claim(
        id: String,
        text: String,
        meetingID: String?,
        status: ClaimStatus
    ) -> Claim {
        Claim(
            rehydrating: id,
            text: text,
            meetingID: meetingID,
            segmentIDs: ["some-segment"],
            chunkIDs: [],
            speakerID: nil,
            personID: nil,
            extractedAt: Date(),
            confidence: nil,
            status: status,
            supersedesID: nil,
            lastEditedAt: nil
        )
    }

    // MARK: - 1. Topic: which derivation, and that a caller can tell

    func testTopicRecordsWhichDerivationProducedIt() {
        let summary = RollingSummary.Snapshot(
            text: "Команда обговорює дедлайн релізу і бюджет проєкту.",
            language: .unknown,
            generatedAt: Date()
        )
        let withSummary = AssistantObservationsBuilder.build(
            recentSpeech: [segment("Щось про бюджет.", startMs: 0, ordinal: 0, speakerID: "You")],
            rollingSummary: summary,
            earlierClaims: []
        )
        guard let summaryTopic = withSummary.topic else {
            return XCTFail("expected a topic when a rolling summary is present")
        }
        XCTAssertEqual(summaryTopic.source, .rollingSummary)
        XCTAssertEqual(summaryTopic.text, summary.text)

        // Same recent speech, no summary this time - the fallback must
        // fire and must say so.
        let speech = [
            segment("Бюджет проєкту готовий до затвердження команди.", startMs: 0, ordinal: 0, speakerID: "You"),
            segment("Бюджет проєкту команда ще обговорює деталі.", startMs: 1_000, ordinal: 1, speakerID: "Guest")
        ]
        let withoutSummary = AssistantObservationsBuilder.build(
            recentSpeech: speech, rollingSummary: nil, earlierClaims: []
        )
        guard let fallbackTopic = withoutSummary.topic else {
            return XCTFail("expected a fallback topic derived from repeated words")
        }
        XCTAssertEqual(fallbackTopic.source, .repeatedWords)
        XCTAssertFalse(fallbackTopic.contributingSegmentIDs.isEmpty)

        // The two are distinguishable by a caller, not by comparing text -
        // this is the property the whole test exists to pin.
        XCTAssertNotEqual(summaryTopic.source, fallbackTopic.source)
    }

    // MARK: - 2. Unanswered questions: found, and the answered one is not

    func testUnansweredQuestionIsFoundAndAnsweredOneIsNot() {
        let speech = [
            // Answered: a different speaker gives a substantive reply.
            segment("Коли буде готовий реліз?", startMs: 0, ordinal: 0, speakerID: "You"),
            segment("Реліз буде готовий у п'ятницю після обіду.", startMs: 1_000, ordinal: 1, speakerID: "Guest"),
            // Unanswered: nobody else replies at all.
            segment("А хто взагалі відповідає за бюджет цього кварталу?", startMs: 2_000, ordinal: 2, speakerID: "You"),
            segment("Добре, зрозуміло.", startMs: 3_000, ordinal: 3, speakerID: "You")
        ]
        let result = AssistantObservationsBuilder.build(recentSpeech: speech, rollingSummary: nil, earlierClaims: [])

        XCTAssertEqual(result.unansweredQuestions.count, 1)
        XCTAssertEqual(result.unansweredQuestions.first?.segment.text, "А хто взагалі відповідає за бюджет цього кварталу?")
    }

    // MARK: - 3. A speaker answering their own question does not count

    /// Decision: a speaker's own follow-up never answers their own
    /// question here, because the rule this file implements is "no
    /// substantive turn from a *different* speaker" - continuing your own
    /// thought out loud is not someone else answering you. See
    /// `AssistantObservations`'s doc comment, decision 2.
    func testSameSpeakerFollowUpDoesNotAnswerTheirOwnQuestion() {
        let speech = [
            segment("Коли ми нарешті домовимось про дедлайн?", startMs: 0, ordinal: 0, speakerID: "You"),
            segment("Мабуть варто перенести його на наступний тиждень взагалі.", startMs: 1_000, ordinal: 1, speakerID: "You")
        ]
        let result = AssistantObservationsBuilder.build(recentSpeech: speech, rollingSummary: nil, earlierClaims: [])

        XCTAssertEqual(result.unansweredQuestions.count, 1)
        XCTAssertEqual(result.unansweredQuestions.first?.segment.speaker, "You")
    }

    // MARK: - 4. A contradiction against a confirmed earlier claim

    func testContradictionAgainstConfirmedClaimFromEarlierMeeting() throws {
        let earlierClaim = claim(
            id: "claim-42",
            text: "Бюджет проєкту команда затверджено.",
            meetingID: "m-earlier",
            status: .confirmed
        )
        let speech = [
            segment(
                "Бюджет проєкту команда ще не затверджено.",
                startMs: 0, ordinal: 0, speakerID: "You", meetingID: "m-live"
            )
        ]
        let result = AssistantObservationsBuilder.build(
            recentSpeech: speech, rollingSummary: nil, earlierClaims: [earlierClaim]
        )

        XCTAssertEqual(result.contradictions.count, 1)
        let found = try XCTUnwrap(result.contradictions.first)
        XCTAssertEqual(found.earlierClaimID, "claim-42")
        XCTAssertEqual(found.earlierClaimText, earlierClaim.text)
        XCTAssertEqual(found.earlierClaimMeetingID, "m-earlier")
        XCTAssertEqual(found.recentSegment.text, speech[0].text)
        XCTAssertEqual(found.recentSegment.meetingID, "m-live")
        XCTAssertFalse(found.sharedSubjectWords.isEmpty)
    }

    // MARK: - 5. A proposed claim is never treated as a decision

    func testProposedClaimIsNeverTreatedAsADecision() {
        let proposedClaim = claim(
            id: "claim-99",
            text: "Бюджет проєкту команда затверджено.",
            meetingID: "m-earlier",
            status: .proposed
        )
        let speech = [
            segment(
                "Бюджет проєкту команда ще не затверджено.",
                startMs: 0, ordinal: 0, speakerID: "You", meetingID: "m-live"
            )
        ]
        let result = AssistantObservationsBuilder.build(
            recentSpeech: speech, rollingSummary: nil, earlierClaims: [proposedClaim]
        )

        XCTAssertTrue(result.contradictions.isEmpty, "a proposed claim must never produce a contradiction here")
    }

    // MARK: - D-20 tier 1: every observation carries which segment caused it

    /// `docs/ASSISTANT-DESIGN.md` §4, tier 1's own words: "the transcript
    /// line, and *candidate moments*" - a candidate moment is worthless to
    /// a caller that cannot point back at the live partial that produced
    /// it. This proves the contradiction half: three partials go in - a
    /// neutral opener, a neutral filler, and one that disagrees with an
    /// already-confirmed earlier claim carrying the exact text "the first"
    /// thing said about this subject would have been - and the resulting
    /// observation is anchored to the *third* partial's `segmentID` (the
    /// one whose own words actually disagreed), never the first or second,
    /// with that earlier text sitting in `earlierClaimText` as its source.
    func testContradictionIsAnchoredToTheCausingSegmentWithTheEarlierTextAsSource() throws {
        let firstText = "Бюджет проєкту команда затверджено."
        let earlierClaim = claim(id: "claim-1", text: firstText, meetingID: "m-earlier", status: .confirmed)

        let partial1 = segment("Обговорюємо план на завтра.", startMs: 0, ordinal: 0, speakerID: "You", meetingID: "m-live")
        let partial2 = segment("Хтось має інші питання по проєкту?", startMs: 1_000, ordinal: 1, speakerID: "You", meetingID: "m-live")
        let partial3 = segment("Бюджет проєкту команда ще не затверджено.", startMs: 2_000, ordinal: 2, speakerID: "You", meetingID: "m-live")

        let result = AssistantObservationsBuilder.build(
            recentSpeech: [partial1, partial2, partial3], rollingSummary: nil, earlierClaims: [earlierClaim]
        )

        XCTAssertEqual(result.contradictions.count, 1)
        let found = try XCTUnwrap(result.contradictions.first)
        XCTAssertEqual(found.recentSegment.segmentID, partial3.segmentID, "the contradicting statement must be the third partial")
        XCTAssertEqual(found.anchorSegmentID, partial3.segmentID, "the observation must be anchored to the causing segment, the third partial - not the first or second")
        XCTAssertEqual(found.earlierClaimText, firstText, "the source text must be exactly the earlier text this partial contradicted")
    }

    /// The unanswered-question half of the same requirement: a question
    /// with nobody answering it must carry its own `segmentID` as
    /// `anchorSegmentID`, since a question is anchored to itself - the
    /// live partial that asked it *is* the causing partial.
    func testUnansweredQuestionIsAnchoredToItsOwnSegment() {
        let question = segment("А хто взагалі відповідає за бюджет цього кварталу?", startMs: 0, ordinal: 0, speakerID: "You")
        let speech = [
            question,
            segment("Добре, зрозуміло.", startMs: 1_000, ordinal: 1, speakerID: "You")
        ]
        let result = AssistantObservationsBuilder.build(recentSpeech: speech, rollingSummary: nil, earlierClaims: [])

        XCTAssertEqual(result.unansweredQuestions.count, 1)
        XCTAssertEqual(result.unansweredQuestions.first?.anchorSegmentID, question.segmentID)
    }

    // MARK: - 6. False-positive measurement

    /// Same shape `ContradictionFalsePositiveTests` uses: build a sizeable
    /// corpus of realistic sentences, run the real check over every pair
    /// it would actually compare, assert the count actually measured, and
    /// print what was flagged so it can be inspected rather than trusted
    /// blind. See `AssistantObservations`'s doc comment for what this test
    /// does and does not prove: it is a generated corpus, not the real
    /// dictation log, because this task's boundary forbids any test here
    /// from touching `~/Library/Application Support/AED Whisper`.
    ///
    /// Measured 2026-08-28: 10 domains x 10 aspects x recentSpeech vs.
    /// earlierClaims (100 segments x 100 confirmed claims from a different
    /// meeting = 10,000 pairs actually compared by `buildContradictions`)
    /// flagged **0**. The corpus is built so no recent-speech sentence and
    /// claim sentence ever share all four content words (domain, aspect,
    /// filler, predicate) - see the generator below - so every pair that
    /// could be flagged is a *partial* overlap, exactly the shape the
    /// strict Jaccard rule exists to reject. Nothing was flagged to
    /// inspect.
    func testFalsePositiveRateOnRealisticSentences() {
        let domains = [
            "проєкт", "бюджет", "дедлайн", "клієнта", "релізу",
            "платформи", "бюджета", "зустрічі", "команди", "продукту"
        ]
        let aspects = [
            "документація", "архітектура", "презентація", "специфікація", "інфраструктура",
            "тестування", "інтеграція", "розробка", "аналітика", "підтримка"
        ]
        let fillers = ["команда", "рішення", "питання", "термін", "клієнт", "процес", "бюджет", "графік"]
        let predicates = [
            "готовий", "затверджено", "завершено", "узгоджено",
            "підтверджено", "розпочато", "опубліковано", "прийнято"
        ]
        let negationPrefixes = ["не", "ще не", "нема", "ніколи не"]

        func sentence(domain: String, aspect: String, filler: String, predicate: String, negated: Bool, prefixIndex: Int) -> String {
            let predicatePart = negated ? "\(negationPrefixes[prefixIndex % negationPrefixes.count]) \(predicate)" : predicate
            return "\(domain) \(aspect) \(filler) \(predicatePart)."
        }

        // recentSpeech: every (domain, aspect) combo, filler/predicate/polarity
        // derived from the pair's own indices.
        var recentSpeech: [MeetingSegment] = []
        var ordinal = 0
        for (i, domain) in domains.enumerated() {
            for (j, aspect) in aspects.enumerated() {
                let filler = fillers[(i + j) % fillers.count]
                let predicate = predicates[(i * 3 + j) % predicates.count]
                let negated = (i + j) % 2 != 0
                let text = sentence(domain: domain, aspect: aspect, filler: filler, predicate: predicate, negated: negated, prefixIndex: i + j)
                recentSpeech.append(segment(text, startMs: ordinal * 1_000, ordinal: ordinal, speakerID: "You", meetingID: "m-live"))
                ordinal += 1
            }
        }

        // earlierClaims: the same (domain, aspect) grid, but filler and
        // predicate are picked with a different formula so that, for the
        // same (domain, aspect) pair, the filler word always differs from
        // recentSpeech's - no recent-speech sentence and claim sentence
        // can ever be an exact restatement of each other.
        var earlierClaims: [Claim] = []
        for (i, domain) in domains.enumerated() {
            for (j, aspect) in aspects.enumerated() {
                let filler = fillers[(i + j + 3) % fillers.count]
                let predicate = predicates[(i + j * 3 + 1) % predicates.count]
                let negated = (i + j + 1) % 2 != 0
                let text = sentence(domain: domain, aspect: aspect, filler: filler, predicate: predicate, negated: negated, prefixIndex: i + j + 2)
                earlierClaims.append(claim(id: "claim-\(i)-\(j)", text: text, meetingID: "m-earlier", status: .confirmed))
            }
        }

        print("C3-FALSEPOS recentSpeech=\(recentSpeech.count) earlierClaims=\(earlierClaims.count) pairs=\(recentSpeech.count * earlierClaims.count)")

        let result = AssistantObservationsBuilder.build(
            recentSpeech: recentSpeech, rollingSummary: nil, earlierClaims: earlierClaims
        )

        print("C3-FALSEPOS flagged=\(result.contradictions.count)")
        for found in result.contradictions.prefix(10) {
            print("C3-FALSEPOS  recent: \(found.recentSegment.text.prefix(80))")
            print("C3-FALSEPOS  claim:  \(found.earlierClaimText.prefix(80))")
            print("C3-FALSEPOS  shared: \(found.sharedSubjectWords.sorted())")
        }

        // The measured number, written in on purpose rather than left as
        // "small" - see this test's own doc comment for exactly what was
        // measured and on 2026-08-28.
        XCTAssertEqual(result.contradictions.count, 0, "contradiction check flagged an unrelated pair - see printed output above")
    }

    // MARK: - 6b. The same measurement, on the real dictation log

    /// The generated-corpus measurement above is a stand-in, and it says so.
    /// This is the real thing, in exactly the shape
    /// `ContradictionFalsePositiveTests` already uses: sentences from this
    /// machine's own dictation log, read and never written, behind the same
    /// `TINYVOICE_PROBE` gate so it stays out of the ordinary suite and off
    /// any other machine where that log does not exist.
    ///
    /// It exists because the stand-in cannot answer the question that
    /// matters. The rule being extended here was replaced once precisely
    /// because a generated intuition disagreed with real sentences: the
    /// loose version flagged 56 of 24,090 real pairs and every one was
    /// wrong. A corpus written by the same hand that wrote the rule cannot
    /// catch that class of mistake.
    ///
    /// Measured 2026-08-28 on this machine: **14,400 pairs, 0 flagged**
    /// (240 sentences from the real log, split 120 live segments against 120
    /// confirmed earlier claims). Recall stays unmeasured, the same open
    /// question `ClaimExtraction`'s own doc comment already names: there is
    /// no corpus of real contradicting claims to check it against.
    func testFalsePositiveRateOnRealDictationSentences() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1" else {
            throw XCTSkip("set TINYVOICE_PROBE=1")
        }
        let entries = TranscriptLog.entries(since: Date(timeIntervalSince1970: 0), now: Date())
        guard entries.count > 50 else { throw XCTSkip("log too small") }

        var sentences: [String] = []
        for entry in entries {
            for piece in entry.corrected.split(whereSeparator: { ".!?".contains($0) }) {
                let text = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.split(separator: " ").count >= 4 { sentences.append(text) }
            }
        }
        let sample = Array(sentences.prefix(240))
        guard sample.count >= 40 else { throw XCTSkip("too few usable sentences") }

        // Split rather than paired both ways round: this check compares
        // live speech against an earlier confirmed claim, which is not a
        // symmetric relation the way claim-against-claim was.
        let half = sample.count / 2
        let speech = sample[0..<half].enumerated().map { index, text in
            segment(text, startMs: index * 1_000, ordinal: index, speakerID: "s1")
        }
        let earlier = sample[half...].enumerated().map { index, text in
            claim(id: "real-\(index)", text: text, meetingID: "m-earlier", status: .confirmed)
        }

        let result = AssistantObservationsBuilder.build(
            recentSpeech: speech, rollingSummary: nil, earlierClaims: earlier
        )

        let pairs = speech.count * earlier.count
        print("C3-REAL pairs=\(pairs) flagged=\(result.contradictions.count)")
        for found in result.contradictions.prefix(10) {
            print("C3-REAL  recent: \(found.recentSegment.text.prefix(80))")
            print("C3-REAL  claim:  \(found.earlierClaimText.prefix(80))")
            print("C3-REAL  shared: \(found.sharedSubjectWords.sorted())")
        }

        XCTAssertEqual(
            result.contradictions.count, 0,
            "contradiction check cried wolf on real sentences - see printed output above"
        )
    }

    // MARK: - 7. Empty in, empty out

    func testEmptyInputProducesEmptyObservations() {
        let result = AssistantObservationsBuilder.build(recentSpeech: [], rollingSummary: nil, earlierClaims: [])
        XCTAssertEqual(result, AssistantObservations.empty)
        XCTAssertNil(result.topic)
        XCTAssertTrue(result.unansweredQuestions.isEmpty)
        XCTAssertTrue(result.contradictions.isEmpty)
    }
}
