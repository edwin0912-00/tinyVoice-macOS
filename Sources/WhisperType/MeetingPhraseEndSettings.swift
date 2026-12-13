import Foundation

enum MeetingPhraseEndSettings {
    static let key = "meeting.phrase-end.enabled.v1"

    static func enabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key)
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: key)
    }
}
