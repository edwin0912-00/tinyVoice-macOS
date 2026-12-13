import XCTest

/// The gate for tests that open real audio hardware.
///
/// Measured 5 September. `AVAudioRecorder.record()` blocked for 738 seconds
/// inside the suite; a sample of the stuck process named the frame -
/// `HALC_ProxyIOContext::_StartIO`, the HAL retrying an IO start that
/// coreaudiod never answers. Once the audio server is in that state nothing
/// in user space clears it: with every client gone, a fresh process still
/// blocks on `record()` while `prepareToRecord()` returns in 78 ms.
///
/// The state is reachable from this suite. Seven test files opened the real
/// microphone or created a real Core Audio process tap on every plain
/// `swift test`, and a run interrupted while one of them was capturing -
/// a timeout, an impatient Ctrl-C, an agent killing a build - can leave the
/// IO context half torn down. So the suite must not touch hardware unless
/// somebody asks for it: without `TINYVOICE_PROBE=1` these tests skip, and
/// `swift test` becomes deterministic, fast, and safe to interrupt.
///
/// What this does not do is prove the capture works. That is what the probes
/// are for, run deliberately with the flag set and read by a person.
enum RealAudio {
    static var isAllowed: Bool {
        ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1"
    }

    /// Skips the calling test unless real audio was asked for.
    static func required(_ what: String) throws {
        guard isAllowed else {
            throw XCTSkip("\(what) opens real audio hardware - set TINYVOICE_PROBE=1 to run it")
        }
    }
}
