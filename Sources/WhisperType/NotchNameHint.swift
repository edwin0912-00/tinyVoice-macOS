import Foundation

/// F4 (31 October): after a meeting, when a guest's voice matched a known
/// profile and nobody has named that speaker yet, one line under the notch
/// asks "це Оля?" with Yes / No. Yes assigns the speaker to the profile
/// (`SpeakerAssignment.assign`, the same write the naming window does);
/// No leaves it, and nothing asks again for that speaker. The hints are
/// `SpeakerAssignment.review`'s own - a confident match, no duplicates
/// across speakers - so the notch never invents a name.
struct NotchNameHint: Equatable {
    let meetingID: String
    let speakerID: String
    let profileID: String
    let profileName: String
    let score: Float
    let language: LanguageProfile.Language

    static let holdSeconds: TimeInterval = 30

    /// The confident hints of a meeting, newest speaker first: unnamed
    /// system-lane speakers whose best match is a named profile.
    static func hints(
        meetingID: String,
        store: MeetingStore,
        directory: SpeakerDirectory,
        language: LanguageProfile.Language
    ) -> [NotchNameHint] {
        let embeddings = store.voicePrints(for: meetingID)
        return SpeakerAssignment.review(meetingID: meetingID, store: store, directory: directory, embeddings: embeddings)
            .filter { !$0.isAssigned }
            .compactMap { row in
                guard let hint = row.hint, let name = hint.profileName, !name.isEmpty else { return nil }
                return NotchNameHint(meetingID: meetingID, speakerID: row.speakerID, profileID: hint.profileID,
                                     profileName: name, score: hint.score, language: language)
            }
    }
}

enum NotchNameHintWording {
    struct Lines: Equatable {
        let primary: String
        let secondary: String
        let yes: String
        let no: String
    }

    static func lines(for hint: NotchNameHint) -> Lines {
        let percent = Int((hint.score * 100).rounded())
        switch hint.language {
        case .ukrainian:
            return Lines(primary: "\(hint.speakerID) схожий на голос «\(hint.profileName)». Це \(hint.profileName)?",
                         secondary: "збіг \(percent)% · так = підписати в конспекті", yes: "Так", no: "Ні")
        case .russian:
            return Lines(primary: "\(hint.speakerID) похож на голос «\(hint.profileName)». Это \(hint.profileName)?",
                         secondary: "совпадение \(percent)% · да = подписать в конспекте", yes: "Да", no: "Нет")
        default:
            return Lines(primary: "\(hint.speakerID) sounds like \(hint.profileName). Is it \(hint.profileName)?",
                         secondary: "\(percent)% match · yes names them in the summary", yes: "Yes", no: "No")
        }
    }
}
