import Foundation

struct StatusButtonInteractionStateMachine {
    enum Event {
        case leftMouseDown
        case leftMouseUp
        case rightMouseDown
        case longPressElapsed
        case cancel
    }

    enum Effect: Equatable {
        case scheduleLongPress
        case cancelLongPress
        case installMouseUpMonitors
        case removeMouseUpMonitors
        case startRecording
        case stopRecording
        case openMenu
    }

    private enum State {
        case idle
        case pressed
        case recording
    }

    private var state: State = .idle

    mutating func handle(_ event: Event) -> [Effect] {
        switch (state, event) {
        case (.idle, .leftMouseDown):
            state = .pressed
            return [.installMouseUpMonitors, .scheduleLongPress]

        case (.idle, .rightMouseDown):
            return [.openMenu]

        case (.pressed, .leftMouseUp):
            state = .idle
            return [.cancelLongPress, .removeMouseUpMonitors, .openMenu]

        case (.pressed, .rightMouseDown):
            state = .idle
            return [.cancelLongPress, .removeMouseUpMonitors, .openMenu]

        case (.pressed, .longPressElapsed):
            state = .recording
            return [.startRecording]

        case (.pressed, .cancel):
            state = .idle
            return [.cancelLongPress, .removeMouseUpMonitors]

        case (.recording, .leftMouseUp):
            state = .idle
            return [.removeMouseUpMonitors, .stopRecording]

        case (.recording, .cancel):
            state = .idle
            return [.removeMouseUpMonitors, .stopRecording]

        case (.idle, _),
             (.pressed, .leftMouseDown),
             (.recording, .rightMouseDown),
             (.recording, .longPressElapsed),
             (.recording, .leftMouseDown):
            return []
        }
    }
}
