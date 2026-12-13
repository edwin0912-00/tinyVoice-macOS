import Foundation

/// How confident a diarized turn's speaker label is, measured from the
/// embeddings the diarizer already produced - never from anything about the
/// text that came out of the turn.
///
/// This pipeline does not diarize and transcribe separately and then vote on
/// where the boundaries fall: `MeetingCoordinator.buildSystemSegments` slices
/// the system-lane audio at each `MeetingDiarizer.Turn` and transcribes that
/// slice alone, so one turn is one segment and one speaker by construction.
/// There is no after-the-fact word-to-speaker assignment to score here, and
/// no boundary vote to keep - the only honest question left to ask is a
/// geometric one: inside this meeting, how much closer did this turn's own
/// voice print sit to the speaker it was filed under than to whoever else was
/// in the room? A turn deep inside its own speaker's cluster answers that
/// with a wide margin. A turn sitting between two speakers answers it with
/// none, and the record should say so rather than picking a side.
///
/// The distance is Euclidean over embeddings normalized to unit length first,
/// matching the notion of distance FluidAudio's own clustering uses:
/// `OfflineDiarizerConfig.Clustering.threshold`'s doc comment names it
/// "Euclidean distance threshold for unit-normalized embeddings" (see
/// `.build/checkouts/FluidAudio/Sources/FluidAudio/Diarizer/Offline/Core/OfflineDiarizerTypes.swift`),
/// and `AHCClustering.normalizeFeatures` scales every embedding to unit
/// length immediately before it ever measures a gap between two of them, for
/// the same reason. Normalizing here too means a margin computed here means
/// what the clustering step meant when it drew the line between two
/// speakers - not some other geometry that happens to share the word
/// "distance". This is the one place that notion of distance could actually
/// be determined; nothing else in FluidAudio's public surface says what
/// metric the VBx warm-start refinement itself uses internally, so this
/// assumes the same normalized-Euclidean geometry applies there too.
enum SpeakerConfidence {

    /// `nearestOtherDistance / (ownDistance + nearestOtherDistance)`, in
    /// **0...1**.
    ///
    /// - `1.0` is the confident end: the turn's embedding landed exactly on
    ///   its own speaker's voice print (`ownDistance == 0`) while every other
    ///   speaker sat some nonzero distance away. This is what the turn that
    ///   *defined* a speaker's voice print looks like - `voicePrints(from:)`
    ///   picks it from that speaker's longest turn, so scoring that same turn
    ///   against itself is expected to land here, not a coincidence.
    /// - `0.5` is a turn sitting exactly equidistant between its own speaker
    ///   and the nearest other one - the point at which nothing separates the
    ///   two clusters for this particular turn. Read a value near `0.5` as a
    ///   coin toss, not as "somewhat confident": the label may still be
    ///   right, but this measurement carries no opinion either way.
    /// - Below `0.5` means the turn's own embedding actually sat closer to
    ///   some *other* speaker's voice print than to the one it was filed
    ///   under. `MeetingDiarizer`'s VBx clustering does not assign purely by
    ///   nearest centroid - it is a generative model with a warm-start prior
    ///   (`MeetingDiarizer.speakerRegularisation`) - so this can happen
    ///   without the label being wrong, but it is a real disagreement between
    ///   this measurement and that label, worth surfacing rather than
    ///   silently rounding up.
    ///
    /// ## Read this before trusting it to vary per turn, because it mostly
    /// does not
    ///
    /// This lands on a per-segment field, so a reader will reasonably assume
    /// it says something about *this* turn. Usually it does not. FluidAudio's
    /// `OfflineReconstruction.buildSegments` gives most segments their
    /// speaker's cluster centroid as their embedding rather than a freshly
    /// extracted one - only spans it could not attribute get re-embedded. So
    /// in practice every turn from one speaker carries the same embedding and
    /// therefore the same number, and what this really measures is **how well
    /// separated that speaker is from the nearest other speaker in this
    /// meeting**, repeated on each of their turns.
    ///
    /// That is still worth recording: a meeting where two people sit close
    /// together in embedding space is one where every speaker label is shaky,
    /// and this says so. But a reader looking for "was this particular
    /// sentence attributed well" will not find it here, and should not read
    /// identical neighbouring values as agreement between independent
    /// measurements. They are one measurement, written down more than once.
    ///
    /// Returns `nil` when there is nothing to compute a margin from, rather
    /// than a manufactured `1.0` or `0.0`:
    /// - `embedding` is empty (no voice print was extracted for this turn).
    /// - `ownSpeaker` has no entry in `voicePrints`, or that entry is empty.
    /// - `voicePrints` holds no *other* speaker to measure against - a
    ///   meeting with one voice has no nearest neighbour, so there is no
    ///   margin to report, not a perfect one.
    static func margin(
        embedding: [Float],
        ownSpeaker: String,
        voicePrints: [String: [Float]]
    ) -> Double? {
        guard !embedding.isEmpty else { return nil }
        guard let ownPrint = voicePrints[ownSpeaker], !ownPrint.isEmpty else { return nil }

        let otherDistances: [Double] = voicePrints.compactMap { speaker, print in
            guard speaker != ownSpeaker, !print.isEmpty else { return nil }
            return euclideanDistance(embedding, print)
        }
        guard let nearestOtherDistance = otherDistances.min() else { return nil }

        let ownDistance = euclideanDistance(embedding, ownPrint)
        let total = ownDistance + nearestOtherDistance
        // Both distances zero would mean the own print and the nearest other
        // print are the identical point - the model should never hand back
        // two different speakers occupying one point, and there is no ratio
        // to take if it somehow did.
        guard total > 0 else { return nil }

        return nearestOtherDistance / total
    }

    /// Euclidean distance between two embeddings, each scaled to unit length
    /// first - the same normalize-then-measure order `AHCClustering` uses
    /// before it ever compares two embeddings.
    private static func euclideanDistance(_ a: [Float], _ b: [Float]) -> Double {
        let unitA = unitNormalized(a)
        let unitB = unitNormalized(b)
        let count = min(unitA.count, unitB.count)
        var sumOfSquares = 0.0
        for index in 0..<count {
            let delta = Double(unitA[index]) - Double(unitB[index])
            sumOfSquares += delta * delta
        }
        return sumOfSquares.squareRoot()
    }

    /// Scales a vector to unit length. A zero-length vector is returned
    /// unchanged rather than divided by zero - this only ever reaches a
    /// vector that is present but degenerate, since `margin` already turns
    /// away an empty embedding before this is called.
    private static func unitNormalized(_ vector: [Float]) -> [Float] {
        var sumOfSquares = 0.0
        for value in vector { sumOfSquares += Double(value) * Double(value) }
        guard sumOfSquares > 0 else { return vector }
        let scale = Float(1.0 / sumOfSquares.squareRoot())
        return vector.map { $0 * scale }
    }
}
