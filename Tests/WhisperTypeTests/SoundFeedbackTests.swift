import AVFoundation
import XCTest
@testable import AEDWhisper

final class SoundFeedbackTests: XCTestCase {
    private var soundsDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Sounds", isDirectory: true)
    }

    func testMenuContainsOnlyOffAndUserProvidedSounds() {
        XCTAssertEqual(
            SoundTheme.allCases.map(\.rawValue),
            [
                "off",
                "sci_fi_interface",
                "smartphone_ui",
                "casual_notification",
                "clear_ui",
                "spaceship_ui",
                "casual_click",
            ]
        )
        XCTAssertEqual(SoundTheme.defaultTheme, .casualClick)
    }

    func testRemovedGeneratedThemesMigrateToCasualClick() {
        for removedTheme in [
            "aperture_silk", "glass_thread", "magnetic_snap", "vacuum_bloom",
            "photon_drop", "carbon_pulse", "prism_gate", "liquid_arc",
            "neon_filament", "ghost_fold", "unknown_legacy_sound",
        ] {
            XCTAssertEqual(SoundTheme.resolvedTheme(storedValue: removedTheme), .casualClick)
        }
        XCTAssertEqual(SoundTheme.resolvedTheme(storedValue: "none"), .off)
    }

    func testEveryProvidedSoundHasForwardAndExactReverseAssetsAtMinusSeventeenDB() throws {
        XCTAssertEqual(soundFeedbackGainDecibels, -17)
        XCTAssertEqual(soundFeedbackLinearGain, 0.141_253_75, accuracy: 0.000_001)

        for theme in SoundTheme.allCases where theme != .off {
            let resourceID = try XCTUnwrap(theme.resourceID)
            let openURL = soundsDirectory.appendingPathComponent("\(resourceID)-open.wav")
            let closeURL = soundsDirectory.appendingPathComponent("\(resourceID)-close.wav")
            XCTAssertTrue(FileManager.default.fileExists(atPath: openURL.path), theme.label)
            XCTAssertTrue(FileManager.default.fileExists(atPath: closeURL.path), theme.label)

            let open = try samples(at: openURL)
            let close = try samples(at: closeURL)
            XCTAssertEqual(open.count, close.count)
            XCTAssertFalse(open.isEmpty)
            XCTAssertLessThanOrEqual(
                open.flatMap { $0 }.map(abs).max() ?? 1,
                soundFeedbackLinearGain + 0.000_1
            )

            for channel in open.indices {
                XCTAssertEqual(open[channel].count, close[channel].count)
                for index in stride(
                    from: 0,
                    to: open[channel].count,
                    by: max(1, open[channel].count / 257)
                ) {
                    XCTAssertEqual(
                        open[channel][index],
                        close[channel][close[channel].count - 1 - index],
                        accuracy: 0.000_1,
                        "\(theme.label) close cue must be the open cue reversed"
                    )
                }
            }
        }
    }

    @MainActor
    func testControllerLoadsEveryProvidedSoundAndPersistsSelection() {
        let suiteName = "WhisperType.SoundFeedbackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("magnetic_snap", forKey: SoundTheme.persistenceKey)

        let controller = SoundFeedbackController(
            defaults: defaults,
            resourceDirectory: soundsDirectory
        )
        XCTAssertEqual(controller.selectedTheme, .casualClick)
        XCTAssertEqual(defaults.string(forKey: SoundTheme.persistenceKey), SoundTheme.casualClick.rawValue)

        for theme in SoundTheme.allCases {
            XCTAssertTrue(controller.hasAudioFiles(for: theme), theme.label)
        }

        controller.selectTheme(.sciFiInterface, preview: false)
        XCTAssertEqual(controller.selectedTheme, .sciFiInterface)
    }

    // MARK: - Effects volume

    /// Round-trips through an injected suite - never `UserDefaults.standard`
    /// - the same way `testControllerLoadsEveryProvidedSoundAndPersistsSelection`
    /// proves the sound theme does. Also proves zero means silence through
    /// `isEffectivelyMuted`, the one gate every play path in
    /// `SoundFeedbackController` actually checks - not a parallel condition
    /// that only looks like the real one - and that the theme's own "Off"
    /// switch keeps working independently of the volume.
    @MainActor
    func testEffectsVolumeRoundTripsThroughAnInjectedSuiteAndZeroMeansSilent() {
        let suiteName = "WhisperType.SoundFeedbackTests.volume.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = SoundFeedbackController(
            defaults: defaults,
            resourceDirectory: soundsDirectory
        )

        // Never set: reads back as full volume, matching how loud every cue
        // played before this setting existed.
        XCTAssertEqual(controller.effectsVolume, 1.0)
        XCTAssertNil(defaults.object(forKey: EffectsVolume.persistenceKey))

        controller.effectsVolume = 0.42
        XCTAssertEqual(controller.effectsVolume, 0.42, accuracy: 0.0001)
        XCTAssertEqual(defaults.float(forKey: EffectsVolume.persistenceKey), 0.42, accuracy: 0.0001)

        // A second controller reading the same suite sees the identical
        // value - this is the round trip, not just an in-memory echo.
        let reopened = SoundFeedbackController(defaults: defaults, resourceDirectory: soundsDirectory)
        XCTAssertEqual(reopened.effectsVolume, 0.42, accuracy: 0.0001)

        // Out-of-range values are clamped both on write and on a raw read.
        controller.effectsVolume = 4.0
        XCTAssertEqual(controller.effectsVolume, 1.0)
        controller.effectsVolume = -1.0
        XCTAssertEqual(controller.effectsVolume, 0.0)
        XCTAssertEqual(EffectsVolume.resolvedVolume(storedValue: 4.0), 1.0)
        XCTAssertEqual(EffectsVolume.resolvedVolume(storedValue: -1.0), 0.0)

        // Zero means silence, and the theme's own off switch keeps working
        // independently of it.
        controller.selectedTheme = .casualClick
        controller.effectsVolume = 1.0
        XCTAssertFalse(controller.isEffectivelyMuted)

        controller.effectsVolume = 0
        XCTAssertTrue(controller.isEffectivelyMuted)

        controller.effectsVolume = 1.0
        controller.selectedTheme = .off
        XCTAssertTrue(controller.isEffectivelyMuted, "the theme's own Off switch must keep working")
    }

    private func samples(at url: URL) throws -> [[Float]] {
        let file = try AVAudioFile(forReading: url)
        let capacity = AVAudioFrameCount(file.length)
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity)
        )
        try file.read(into: buffer)
        let channelData = try XCTUnwrap(buffer.floatChannelData)
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        var channels: [[Float]] = []
        channels.reserveCapacity(channelCount)
        for channel in 0..<channelCount {
            channels.append(Array(UnsafeBufferPointer(start: channelData[channel], count: frameCount)))
        }
        return channels
    }
}
