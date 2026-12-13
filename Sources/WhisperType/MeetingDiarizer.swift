import FluidAudio
import Foundation

/// The narrow surface `MeetingCoordinator` actually needs from a diarizer.
/// Exists so tests can hand the coordinator a fake that never touches
/// FluidAudio or any Core ML model, and - just as importantly - so a test can
/// assert exactly how many times, and with what audio, the real thing would
/// have been called.
protocol MeetingDiarizing {
    func turns(in audioURL: URL) async -> [MeetingDiarizer.Turn]?
}

/// Tells the voices in a meeting apart.
///
/// This is the same local Core ML stack the recogniser already uses - no cloud,
/// no account. It answers who spoke when, never who they are: the output is
/// "Speaker 1", and a name only appears if a person is addressed by one in the
/// conversation and the summary model picks it up.
///
/// Everything here is optional by design. The models are fetched on first use,
/// and if that fails the meeting still produces the plain transcript it always
/// did, just without speaker labels.
actor MeetingDiarizer: MeetingDiarizing {

    struct Turn: Equatable {
        let speaker: String
        let start: TimeInterval
        let end: TimeInterval
        /// The voice print for this turn, kept so a speaker can be recognised in
        /// later meetings once someone gives them a name.
        var embedding: [Float] = []

        var duration: TimeInterval { end - start }
    }

    /// Turns shorter than this are noise - a cough, a "мгм" over someone else -
    /// and asking the recogniser for them wastes a second per turn.
    static let minimumTurnSeconds: TimeInterval = 1.0
    /// Consecutive turns by the same speaker closer than this are one turn: the
    /// diarizer splits on breaths, a reader does not want to see that.
    static let mergeGapSeconds: TimeInterval = 0.8

    private var manager: OfflineDiarizerManager?

    /// Speaker turns across the whole session, or nil when diarization is not
    /// available on this machine.
    func turns(in audioURL: URL) async -> [Turn]? {
        do {
            let manager = try await preparedManager()
            let result = try await manager.process(audioURL)
            let raw = result.segments
                .map {
                    Turn(
                        speaker: $0.speakerId,
                        start: TimeInterval($0.startTimeSeconds),
                        end: TimeInterval($0.endTimeSeconds),
                        embedding: $0.embedding
                    )
                }
                .sorted { $0.start < $1.start }
            return Self.tidy(raw)
        } catch OfflineDiarizationError.noSpeechDetected {
            // Silence is a successful answer, not a failure, and the two must
            // not share a return value. `nil` here means "this machine cannot
            // diarize", which is what a caller falls back from and what the log
            // line says out loud. A recording with nothing in it would then be
            // reported as a broken diarizer, and someone would eventually spend
            // an afternoon chasing that.
            //
            // Found by running the diarizer over thirty real recordings on 29
            // August: seven came back nil, and every one of them was music with
            // no speech in it.
            DebugLogger.shared.log("no speech to diarize", source: "Meeting")
            return []
        } catch {
            DebugLogger.shared.log(
                "diarization unavailable: \(error.localizedDescription)",
                source: "Meeting"
            )
            return nil
        }
    }

    /// Merges neighbouring turns from the same speaker and drops the scraps.
    /// Pure, so the rule can be checked without any audio.
    static func tidy(_ turns: [Turn]) -> [Turn] {
        var merged: [Turn] = []
        for turn in turns.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last,
               last.speaker == turn.speaker,
               turn.start - last.end <= mergeGapSeconds {
                merged[merged.count - 1] = Turn(
                    speaker: last.speaker,
                    start: last.start,
                    end: max(last.end, turn.end),
                    embedding: last.embedding.isEmpty ? turn.embedding : last.embedding
                )
            } else {
                merged.append(turn)
            }
        }
        return merged.filter { $0.duration >= minimumTurnSeconds }
    }

    /// Stable, readable names in first-heard order: the diarizer's own ids are
    /// arbitrary strings that mean nothing to a reader.
    static func label(for speaker: String, in order: [String]) -> String {
        guard let index = order.firstIndex(of: speaker) else { return speaker }
        return "Speaker \(index + 1)"
    }

    /// One voice print per speaker in the meeting: the embedding of their
    /// longest turn, which is the cleanest sample of them talking.
    static func voicePrints(from turns: [Turn]) -> [String: [Float]] {
        var best: [String: Turn] = [:]
        for turn in turns where !turn.embedding.isEmpty {
            if let current = best[turn.speaker], current.duration >= turn.duration { continue }
            best[turn.speaker] = turn
        }
        return best.mapValues(\.embedding)
    }

    /// The VBx speaker regularisation coefficient, which is what actually
    /// decides how many speakers come out. It is lowered from FluidAudio's own
    /// default of 0.8 because that default was measured, on 29 August, to
    /// collapse every voice into one.
    ///
    /// The measurement: 39 seconds of real audio holding three or more people,
    /// confirmed by the person who recorded it. At Fb 0.8 the raw FluidAudio
    /// output was a single speaker across six segments. At 0.4 it was two, at
    /// 0.2 it was three. The clustering threshold was swept too and came out
    /// non-monotonic (0.30 to 0.60 all one, 0.70 two, 0.80 one again), which is
    /// what a warm start looks like when VBx re-decides afterwards - so this is
    /// the knob, and the threshold is not.
    ///
    /// Measured, on 29 August, on two recordings whose speaker count is known
    /// and on a corpus of thirty more where it is not:
    ///
    /// - A 39 s recording holding three or more people: Fb 0.2 finds three,
    ///   0.4 finds two, 0.8 finds one.
    /// - An 82 s recording made deliberately as a fixture, which announces its
    ///   own ground truth out loud - it introduces three characters by name,
    ///   the third being a child asking when dinner is: Fb 0.2 finds three,
    ///   0.4 and 0.8 both find two.
    /// - Thirty real recordings, mostly single-voice samples and music, run at
    ///   0.4 and again at 0.2: the counts are identical, twenty files reporting
    ///   one speaker under both. Lowering it does not start splitting people who
    ///   were never split.
    ///
    /// So 0.2 is right on both files where the answer is known, and costs
    /// nothing on the files where one voice is the answer. It was 0.4 for a few
    /// hours on 29 August, chosen conservatively before the over-splitting risk
    /// had been measured; that risk turned out not to materialise.
    ///
    /// Still not a general claim. Two labelled files is two, both recorded by
    /// the same person in the same room, and neither has overlapping speech or
    /// a phone-quality far end. Re-measure with `DiarizerFixtureProbeTests` and
    /// `DiarizerCorpusProbeTests` when there is material that is not.
    static let speakerRegularisation = 0.2

    private func preparedManager() async throws -> OfflineDiarizerManager {
        if let manager { return manager }
        var config = OfflineDiarizerConfig.default
        config.clustering.warmStartFb = Self.speakerRegularisation
        let created = OfflineDiarizerManager(config: config)
        try await created.prepareModels()
        manager = created
        return created
    }
}
