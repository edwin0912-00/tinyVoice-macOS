import Foundation

struct RecordingStartGate {
    enum ReleaseAction: Equatable {
        case none
        case cancelPending
        case stopRecording
    }

    private enum State: Equatable {
        case idle
        case waiting(UUID)
        case recording
    }

    private var state: State = .idle

    var isPending: Bool {
        if case .waiting = state { return true }
        return false
    }

    mutating func begin() -> UUID? {
        guard state == .idle else { return nil }
        let token = UUID()
        state = .waiting(token)
        return token
    }

    mutating func startIfPending(_ token: UUID) -> Bool {
        guard state == .waiting(token) else { return false }
        state = .recording
        return true
    }

    mutating func failStart() {
        state = .idle
    }

    mutating func release() -> ReleaseAction {
        switch state {
        case .idle:
            return .none
        case .waiting:
            state = .idle
            return .cancelPending
        case .recording:
            state = .idle
            return .stopRecording
        }
    }
}
