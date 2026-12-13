import Foundation

enum TriggerLearningCancellationReason: Equatable {
    case escape
    case timeout
}

struct TriggerLearningStateMachine {
    enum Event: Equatable {
        case beginRequested(tapActive: Bool)
        case learned(label: String)
        case cancelled(TriggerLearningCancellationReason)
    }

    enum Effect: Equatable {
        case clearStatusMessage
        case dim
        case undim
        case showPrompt
        case showLearned(String)
        case hideOverlay
        case startTimeout
        case cancelTimeout
        case rebuildMenu
    }

    private enum State {
        case idle
        case learning
    }

    private var state: State = .idle

    mutating func handle(_ event: Event) -> [Effect] {
        switch (state, event) {
        case (.idle, .beginRequested(tapActive: true)):
            state = .learning
            return [.clearStatusMessage, .dim, .showPrompt, .startTimeout, .rebuildMenu]

        case (.learning, .learned(let label)):
            state = .idle
            return [.cancelTimeout, .undim, .showLearned(label), .rebuildMenu]

        case (.learning, .cancelled):
            state = .idle
            return [.cancelTimeout, .undim, .hideOverlay, .rebuildMenu]

        case (.idle, _),
             (.learning, .beginRequested):
            return []
        }
    }
}
