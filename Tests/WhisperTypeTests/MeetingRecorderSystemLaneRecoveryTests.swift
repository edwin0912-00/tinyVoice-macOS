import AVFoundation
import XCTest
@testable import AEDWhisper

/// The system lane used to give up for the rest of the meeting: three
/// consecutive `startSystemLane` failures set `systemAudioAvailable = false`
/// and nothing in `MeetingRecorder` ever read it back to `true`. A transient
/// Core Audio error a few minutes into an hour-long call therefore cost
/// every remaining minute of the guest's audio. These tests drive
/// `startSystemLane` directly rather than through `MeetingRecorder.start()`,
/// which calls `AVAudioRecorder.record()` and was confirmed (see
/// `MeetingRecorderTests`'s own doc comment) to hang indefinitely in this
/// sandboxed test environment - the same reason `SystemAudioTapRotationTests`
/// drives `SystemAudioTap.writeOrCarryOver` directly instead of a real
/// capture.
///
/// Failures are forced deterministically and independent of Screen Recording
/// permission by blocking `MeetingStore`'s own `audio/` directory with a
/// plain file: `MeetingStore.makeSystemChunkURL` always creates that
/// directory before handing back a URL inside it, so a regular file sitting
/// at that exact path makes directory creation fail every single time, on
/// any machine, with no dependency on Core Audio at all. Recovering the lane
/// for real (so a fresh `SystemAudioTap.start()` can succeed) does need a
/// real, permitted tap, so only the tests that actually reach that point are
/// skipped where one is not available - the give-up half never needs it.
final class MeetingRecorderSystemLaneRecoveryTests: XCTestCase {

    /// `probe()` says the tap is permitted; it does not say a tap can be
    /// created right now. In a full run, tests before this one have opened
    /// and closed real process taps, and Core Audio does not always hand out
    /// another one straight away: measured 5 September, the same two tests
    /// passed alone and failed inside the suite with the tap never created.
    /// A skip that names the cause beats a failure that blames the code.
    private func requireATapThatStarts() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("tap-smoke-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let smoke = SystemAudioTap()
        do { try smoke.start(writingTo: scratch) } catch {
            throw XCTSkip("a system audio tap cannot be created in this process right now: \(error)")
        }
        smoke.stop()
    }

    /// A session with `audio/` already blocked by a plain file, so every
    /// `startSystemLane` call this test drives fails before it ever reaches
    /// `SystemAudioTap` - see this type's own doc comment.
    private func makeBlockedSession() throws -> (store: MeetingStore, session: MeetingSession, audioPath: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-recorder-retry-\(UUID().uuidString)", isDirectory: true)
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession()
        let audioPath = store.directory(for: session).appendingPathComponent("audio")
        try Data().write(to: audioPath)
        return (store, session, audioPath)
    }

    /// Three consecutive failures must give up exactly as before - this is
    /// the half of the old behaviour this change does not touch, so it is
    /// asserted here too rather than only trusting the "it still compiles"
    /// of the untouched threshold constant.
    @MainActor
    func testThreeConsecutiveFailuresGiveUp() throws {
        let (store, session, _) = try makeBlockedSession()
        defer { try? FileManager.default.removeItem(at: store.rootDirectory) }
        let tap = SystemAudioTap()
        defer { tap.stop() } // a no-op here - every attempt fails before reaching the tap - kept for safety
        let recorder = MeetingRecorder(store: store, systemTap: tap)
        recorder.systemAudioAvailable = true // the state `start()` leaves it in after a successful probe

        recorder.startSystemLane(session: session, index: 0)
        XCTAssertTrue(recorder.systemAudioAvailable, "one failed chunk must not end the lane")
        recorder.startSystemLane(session: session, index: 1)
        XCTAssertTrue(recorder.systemAudioAvailable, "two failed chunks must not end the lane")
        recorder.startSystemLane(session: session, index: 2)
        XCTAssertFalse(recorder.systemAudioAvailable, "three consecutive failures must give up")
        XCTAssertEqual(tap.tapCreateCount, 0, "every attempt failed before ever reaching the tap")
    }

    /// The behaviour this change actually adds: a give-up is not permanent.
    /// After the countdown this file arms on give-up, `startSystemLane`
    /// tries again on its own - and when whatever was wrong is gone, it
    /// recovers.
    @MainActor
    func testSystemLaneRecoversAfterTheGiveUpCountdownElapses() throws {
        guard case .available = SystemAudioTap.probe() else {
            throw XCTSkip("system audio tap not available on this machine - recovering for real needs one")
        }
        try requireATapThatStarts()
        let (store, session, audioPath) = try makeBlockedSession()
        defer { try? FileManager.default.removeItem(at: store.rootDirectory) }
        let tap = SystemAudioTap()
        defer { tap.stop() }
        let recorder = MeetingRecorder(store: store, systemTap: tap)
        recorder.systemAudioAvailable = true

        var index = 0
        for _ in 0..<3 {
            recorder.startSystemLane(session: session, index: index)
            index += 1
        }
        XCTAssertFalse(recorder.systemAudioAvailable, "the setup for this test must actually reach a give-up")

        // The countdown window: every one of these must be skipped, not
        // retried immediately - `tapCreateCount` staying at 0 is what proves
        // no attempt reached the tap during the wait, not merely that
        // whatever attempts happened still failed.
        let initialWindow = MeetingRecorder.systemLaneInitialRetryChunks
        for _ in 0..<initialWindow {
            recorder.startSystemLane(session: session, index: index)
            index += 1
        }
        XCTAssertFalse(recorder.systemAudioAvailable, "the countdown must not have elapsed yet")
        XCTAssertEqual(tap.tapCreateCount, 0, "nothing must attempt the tap while the countdown is still running")

        // Whatever was wrong is gone now - unblock the directory - and let
        // the countdown's own retry chunk arrive.
        try FileManager.default.removeItem(at: audioPath)
        recorder.startSystemLane(session: session, index: index)

        XCTAssertTrue(recorder.systemAudioAvailable, "a retry after the countdown must be able to recover the lane")
        XCTAssertEqual(tap.tapCreateCount, 1, "recovery must go through the tap exactly once")
    }

    /// The "widening" half of the contract: a retry that itself fails must
    /// wait *longer* before trying again, not retry every `N` chunks
    /// forever. Proven by unblocking the directory right after the first
    /// failed retry - a flat (non-widening) implementation would then
    /// succeed the moment its unchanged `N`-chunk window elapsed again, so
    /// `tapCreateCount` reaching the tap early is exactly what a flat bug
    /// would look like here, and what this test would catch.
    @MainActor
    func testFailedRetryWidensTheWaitBeforeTheNextOne() throws {
        guard case .available = SystemAudioTap.probe() else {
            throw XCTSkip("system audio tap not available on this machine - proving the widened retry recovers needs one")
        }
        try requireATapThatStarts()
        let (store, session, audioPath) = try makeBlockedSession()
        defer { try? FileManager.default.removeItem(at: store.rootDirectory) }
        let tap = SystemAudioTap()
        defer { tap.stop() }
        let recorder = MeetingRecorder(store: store, systemTap: tap)
        recorder.systemAudioAvailable = true

        var index = 0
        for _ in 0..<3 {
            recorder.startSystemLane(session: session, index: index)
            index += 1
        }
        let initialWindow = MeetingRecorder.systemLaneInitialRetryChunks
        for _ in 0..<initialWindow {
            recorder.startSystemLane(session: session, index: index)
            index += 1
        }
        // This call is the first retry attempt - the directory is still
        // blocked, so it must fail again rather than recover.
        recorder.startSystemLane(session: session, index: index)
        index += 1
        XCTAssertFalse(recorder.systemAudioAvailable, "a retry against the same still-broken cause must fail again")
        XCTAssertEqual(tap.tapCreateCount, 0, "the failed retry must not have reached the tap")

        // Unblock now, before the widened window elapses - a flat
        // (non-widening) implementation would retry, and succeed, well
        // before `widenedWindow` more calls; the correct, widened one must
        // still be waiting.
        try FileManager.default.removeItem(at: audioPath)
        let widenedWindow = min(initialWindow * 2, MeetingRecorder.systemLaneMaximumRetryChunks)
        XCTAssertGreaterThan(widenedWindow, initialWindow, "the test fixture itself must describe an actual widening for this to prove anything")

        for _ in 0..<widenedWindow {
            recorder.startSystemLane(session: session, index: index)
            index += 1
        }
        XCTAssertFalse(recorder.systemAudioAvailable, "the widened window must not have elapsed yet after only its own length")
        XCTAssertEqual(tap.tapCreateCount, 0, "a flat, non-widening retry would already have reached the tap by now")

        recorder.startSystemLane(session: session, index: index)
        XCTAssertTrue(recorder.systemAudioAvailable, "the widened retry must eventually succeed once its own window elapses")
        XCTAssertEqual(tap.tapCreateCount, 1)
    }

    /// A lane that was never available this meeting at all (no permission,
    /// unsupported OS - `probeSystemAudioLane()` said so at `start()`) must
    /// never be retried - see `probeSystemAudioLane()`'s own doc comment on
    /// why: the permission does not change mid-meeting, and retrying it
    /// every chunk would be exactly the log-spamming cost that method
    /// exists to avoid.
    @MainActor
    func testALaneNeverAvailableThisMeetingIsNeverRetried() throws {
        let (store, session, _) = try makeBlockedSession()
        defer { try? FileManager.default.removeItem(at: store.rootDirectory) }
        let tap = SystemAudioTap()
        defer { tap.stop() } // a no-op here - the lane is never even attempted - kept for safety
        let recorder = MeetingRecorder(store: store, systemTap: tap)
        // `systemAudioAvailable` left at its default `false` - as if
        // `probeSystemAudioLane()` had already said no at `start()`.

        for index in 0..<10 {
            recorder.startSystemLane(session: session, index: index)
        }

        XCTAssertFalse(recorder.systemAudioAvailable)
        XCTAssertEqual(tap.tapCreateCount, 0, "a lane that was never available this meeting must never be attempted, retried, or reach the tap")
    }
}
