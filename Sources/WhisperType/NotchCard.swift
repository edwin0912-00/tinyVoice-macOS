import Foundation

/// F5 (31 October): when a meeting's summary is ready, one line under the
/// notch says so with the two counts that matter - tasks the meeting
/// produced and questions nobody answered on it - and a click opens the
/// meeting in the Library. It holds `holdSeconds`, then goes: a panel that
/// lingers after a meeting is the "did it stop?" anxiety.
struct NotchCard: Equatable {
    let meetingID: String
    let tasks: Int
    let openQuestions: Int
    let language: LanguageProfile.Language

    static let holdSeconds: TimeInterval = 20
}

enum NotchCardWording {
    struct Lines: Equatable {
        let primary: String
        let secondary: String
    }

    static func lines(for card: NotchCard) -> Lines {
        switch card.language {
        case .ukrainian:
            return Lines(
                primary: "Конспект готовий: " + count(card.tasks, "задача", "задачі", "задач") + " · "
                    + count(card.openQuestions, "відкрите питання", "відкриті питання", "відкритих питань"),
                secondary: "клік відкриває конспект"
            )
        case .russian:
            return Lines(
                primary: "Конспект готов: " + count(card.tasks, "задача", "задачи", "задач") + " · "
                    + count(card.openQuestions, "открытый вопрос", "открытых вопроса", "открытых вопросов"),
                secondary: "клик открывает конспект"
            )
        default:
            return Lines(
                primary: "Summary ready: " + countEnglish(card.tasks, "task") + " · " + countEnglish(card.openQuestions, "open question"),
                secondary: "click to open it"
            )
        }
    }

    /// 1 задача, 2-4 задачі, 5-20 задач, 21 задача, 22 задачі, 25 задач.
    static func count(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let last = n % 10
        let lastTwo = n % 100
        let form: String
        if (11...14).contains(lastTwo) {
            form = many
        } else if last == 1 {
            form = one
        } else if (2...4).contains(last) {
            form = few
        } else {
            form = many
        }
        return "\(n) \(form)"
    }

    static func countEnglish(_ n: Int, _ noun: String) -> String {
        "\(n) \(noun)\(n == 1 ? "" : "s")"
    }
}
