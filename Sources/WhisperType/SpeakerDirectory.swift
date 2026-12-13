import Foundation

/// Who the voices belong to.
///
/// The diarizer can only say "this is the same person as that" inside one
/// meeting; across meetings its labels mean nothing. It does hand back a voice
/// embedding per speaker, so this keeps them: once a voice is given a name, the
/// same voice is recognised in every later meeting without asking again.
///
/// It is a list of vectors and names on disk. No audio is kept beyond a short
/// sample for the naming window, and nothing leaves the machine.
struct SpeakerDirectory: Codable, Equatable {

    struct Speaker: Codable, Equatable, Identifiable {
        var id: String
        /// Nil until a human names it; the meeting shows "Speaker 1" meanwhile.
        var name: String?
        var embedding: [Float]
        var firstHeard: Date
        var lastHeard: Date
        var totalSeconds: Double
        /// A few seconds of this voice, so naming is done by listening rather
        /// than by guessing from a transcript.
        var sampleFile: String?

        var displayName: String { name ?? "Unknown voice" }
    }

    var speakers: [Speaker] = []

    /// Two recordings of one person score around 0.7 and above on this measure;
    /// different people sit well below. Deliberately cautious: merging two people
    /// into one name is worse than asking again.
    static let matchThreshold: Float = 0.62

    static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AED Whisper", isDirectory: true)
            .appendingPathComponent("speakers.json")
    }

    static var samplesDirectory: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("Voices", isDirectory: true)
    }

    // MARK: - Matching

    static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Float {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return 0 }
        var dot: Float = 0
        var leftMagnitude: Float = 0
        var rightMagnitude: Float = 0
        for index in lhs.indices {
            dot += lhs[index] * rhs[index]
            leftMagnitude += lhs[index] * lhs[index]
            rightMagnitude += rhs[index] * rhs[index]
        }
        guard leftMagnitude > 0, rightMagnitude > 0 else { return 0 }
        return dot / (leftMagnitude.squareRoot() * rightMagnitude.squareRoot())
    }

    /// The known speaker this voice belongs to, or nil when it is new.
    func match(_ embedding: [Float]) -> Speaker? {
        var best: (speaker: Speaker, score: Float)?
        for speaker in speakers {
            let score = Self.cosineSimilarity(embedding, speaker.embedding)
            if score >= Self.matchThreshold, score > (best?.score ?? 0) {
                best = (speaker, score)
            }
        }
        return best?.speaker
    }

    /// Records a voice heard in a meeting: updates the one it belongs to, or adds
    /// it as a new unnamed speaker. Returns the speaker it resolved to.
    @discardableResult
    mutating func observe(
        embedding: [Float],
        seconds: Double,
        at date: Date,
        sampleFile: String? = nil,
        newID: String = UUID().uuidString
    ) -> Speaker {
        if let existing = match(embedding), let index = speakers.firstIndex(where: { $0.id == existing.id }) {
            // The stored voice drifts towards every new recording of it, so a
            // person recorded in different rooms stays one person.
            speakers[index].embedding = Self.blend(speakers[index].embedding, embedding)
            speakers[index].lastHeard = max(speakers[index].lastHeard, date)
            speakers[index].totalSeconds += seconds
            if speakers[index].sampleFile == nil { speakers[index].sampleFile = sampleFile }
            return speakers[index]
        }

        let speaker = Speaker(
            id: newID,
            name: nil,
            embedding: embedding,
            firstHeard: date,
            lastHeard: date,
            totalSeconds: seconds,
            sampleFile: sampleFile
        )
        speakers.append(speaker)
        return speaker
    }

    static func blend(_ stored: [Float], _ heard: [Float], weight: Float = 0.25) -> [Float] {
        guard stored.count == heard.count else { return stored }
        return zip(stored, heard).map { $0 * (1 - weight) + $1 * weight }
    }

    mutating func name(_ id: String, to name: String) {
        guard let index = speakers.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        speakers[index].name = trimmed.isEmpty ? nil : trimmed
    }

    /// Attaches a heard voice print to a known profile **by id**, rather than
    /// by matching. This is how an explicit human assignment - not automatic
    /// recognition - teaches the directory a voice for later meetings: a
    /// person picks "this is Nadia" in the review window, and the print that
    /// was just heard drifts the stored one the same way `observe` already
    /// does for an automatic match.
    ///
    /// Only ever updates an existing entry; a `profileID` the directory does
    /// not know is left alone and `false` is returned. Creating a brand new
    /// profile is a separate, explicit action (`SpeakerAssignment.createProfile`),
    /// never a side effect of this.
    @discardableResult
    mutating func recordVoicePrint(
        profileID: String,
        embedding: [Float],
        seconds: Double,
        at date: Date
    ) -> Bool {
        guard let index = speakers.firstIndex(where: { $0.id == profileID }) else { return false }
        guard !embedding.isEmpty else { return true }
        speakers[index].embedding = speakers[index].embedding.isEmpty
            ? embedding
            : Self.blend(speakers[index].embedding, embedding)
        speakers[index].lastHeard = max(speakers[index].lastHeard, date)
        speakers[index].totalSeconds += seconds
        return true
    }

    // MARK: - Persistence

    static func load() -> SpeakerDirectory {
        guard let data = try? Data(contentsOf: fileURL),
              let stored = try? JSONDecoder().decode(SpeakerDirectory.self, from: data)
        else {
            return SpeakerDirectory()
        }
        return stored
    }

    func save() {
        let url = Self.fileURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(self) { try? data.write(to: url) }
    }
}
