import AppKit
import AVFoundation
import Foundation

enum SoundTheme: String, CaseIterable {
    case off = "off"
    case sciFiInterface = "sci_fi_interface"
    case smartphoneUI = "smartphone_ui"
    case casualNotification = "casual_notification"
    case clearUI = "clear_ui"
    case spaceshipUI = "spaceship_ui"
    case casualClick = "casual_click"

    static let defaultTheme: SoundTheme = .casualClick
    static let persistenceKey = "sound.theme.v1"

    private static let removedGeneratedThemes: Set<String> = [
        "aperture_silk", "glass_thread", "magnetic_snap", "vacuum_bloom",
        "photon_drop", "carbon_pulse", "prism_gate", "liquid_arc",
        "neon_filament", "ghost_fold",
    ]

    var label: String {
        switch self {
        case .off: return "Off"
        case .sciFiInterface: return "Sci-Fi Interface Menu Button"
        case .smartphoneUI: return "Smartphone UI Sound"
        case .casualNotification: return "Casual UI Notification"
        case .clearUI: return "Clear UI Sound"
        case .spaceshipUI: return "Spaceship UI Sound"
        case .casualClick: return "Casual UI Click"
        }
    }

    var resourceID: String? {
        switch self {
        case .off: return nil
        case .sciFiInterface: return "sci-fi-interface"
        case .smartphoneUI: return "smartphone-ui"
        case .casualNotification: return "casual-notification"
        case .clearUI: return "clear-ui"
        case .spaceshipUI: return "spaceship-ui"
        case .casualClick: return "casual-click"
        }
    }

    static func resolvedTheme(storedValue: String?) -> SoundTheme {
        guard let storedValue else { return defaultTheme }
        let normalized = storedValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "none" || normalized == "disabled" { return .off }
        if removedGeneratedThemes.contains(normalized) { return defaultTheme }
        return SoundTheme(rawValue: normalized) ?? defaultTheme
    }
}

/// The volume the theme's two cue sounds and every gesture confirmation play
/// at - stored the same way `SoundTheme` is, next to it, and read through the
/// same injectable `defaults`. A separate knob from the theme's own "Off"
/// entry on purpose: turning the volume down to nothing is a second way to
/// reach quiet, not a replacement for switching the theme off, and the two
/// must keep working independently of each other.
enum EffectsVolume {
    static let persistenceKey = "sound.effectsVolume.v1"
    /// A choice, not a measurement: full volume until someone turns it down,
    /// matching how loud every cue has always played before this existed.
    static let defaultValue: Float = 1.0

    /// Any raw stored value is clamped to 0...1 - a value written by hand
    /// into the defaults file, or a future version of this app storing a
    /// range that changes, must never come back louder than 100% or as a
    /// negative number.
    static func resolvedVolume(storedValue: Float?) -> Float {
        guard let storedValue else { return defaultValue }
        return max(0, min(1, storedValue))
    }
}

enum SoundCueKind: String, CaseIterable {
    case open
    case close
}

let soundFeedbackGainDecibels: Float = -17
let soundFeedbackLinearGain = powf(10, soundFeedbackGainDecibels / 20)

private struct SoundCuePlayers {
    let open: AVAudioPlayer
    let close: AVAudioPlayer

    func player(for cue: SoundCueKind) -> AVAudioPlayer {
        cue == .open ? open : close
    }
}

@MainActor
final class SoundFeedbackController {
    private let defaults: UserDefaults
    private let resourceDirectory: URL
    private var playerCache: [SoundTheme: SoundCuePlayers] = [:]
    private weak var activePlayer: AVAudioPlayer?

    init(
        defaults: UserDefaults = .standard,
        resourceDirectory: URL? = nil
    ) {
        self.defaults = defaults
        self.resourceDirectory = resourceDirectory
            ?? Bundle.main.resourceURL?.appendingPathComponent("Sounds", isDirectory: true)
            ?? URL(fileURLWithPath: "/dev/null")

        let migratedTheme = SoundTheme.resolvedTheme(
            storedValue: defaults.string(forKey: SoundTheme.persistenceKey)
        )
        defaults.set(migratedTheme.rawValue, forKey: SoundTheme.persistenceKey)
        prewarm(theme: migratedTheme)
    }

    var selectedTheme: SoundTheme {
        get {
            SoundTheme.resolvedTheme(
                storedValue: defaults.string(forKey: SoundTheme.persistenceKey)
            )
        }
        set {
            defaults.set(newValue.rawValue, forKey: SoundTheme.persistenceKey)
            prewarm(theme: newValue)
        }
    }

    /// `UserDefaults.float(forKey:)` cannot tell "never set" apart from
    /// "explicitly set to 0" - both read back as `0.0` - so presence is
    /// checked with `object(forKey:)` first, the same shape as
    /// `SoundTheme.resolvedTheme` reading a `String?` rather than assuming
    /// a default for a missing key ever looks like a stored value.
    var effectsVolume: Float {
        get {
            guard defaults.object(forKey: EffectsVolume.persistenceKey) != nil else {
                return EffectsVolume.defaultValue
            }
            return EffectsVolume.resolvedVolume(storedValue: defaults.float(forKey: EffectsVolume.persistenceKey))
        }
        set {
            defaults.set(max(0, min(1, newValue)), forKey: EffectsVolume.persistenceKey)
        }
    }

    /// The one gate every play path below actually checks - not a second,
    /// parallel copy of the same two conditions, so a test asserting on this
    /// is asserting on the exact thing that keeps a cue from playing, not on
    /// something that merely looks equivalent. Two independent ways to reach
    /// silence, and either one is enough: the theme's own "Off" entry, or
    /// the volume at zero.
    var isEffectivelyMuted: Bool {
        selectedTheme == .off || effectsVolume <= 0
    }

    func selectTheme(_ theme: SoundTheme, preview: Bool = true) {
        selectedTheme = theme
        if preview { play(cue: .open, theme: theme) }
    }

    func playOpenCue() {
        play(cue: .open, theme: selectedTheme)
    }

    func playCloseCue() {
        play(cue: .close, theme: selectedTheme)
    }

    /// Gesture confirmations, synthesised rather than themed. They respect the
    /// same off switch as everything else: sounds off means all sounds off.
    private var gestureCache: [GestureSound: AVAudioPlayer] = [:]

    func playGesture(_ sound: GestureSound) {
        guard !isEffectivelyMuted else { return }
        activePlayer?.stop()
        let player: AVAudioPlayer
        if let cached = gestureCache[sound] {
            player = cached
        } else if let made = try? AVAudioPlayer(data: GestureSoundSynth.waveData(for: sound)) {
            gestureCache[sound] = made
            player = made
        } else {
            return
        }
        player.currentTime = 0
        player.volume = effectsVolume
        player.prepareToPlay()
        player.play()
        activePlayer = player
    }

    func playErrorCue() {
        activePlayer?.stop()
        activePlayer = nil
        // Zero volume is silence for every cue this controller plays,
        // including this one - `NSSound.beep()` has no per-call volume to
        // set, so the only way to honour that here is not to play it at
        // all. Deliberately not gated on the theme's own off switch too
        // (`isEffectivelyMuted` would also block this on `selectedTheme ==
        // .off`): an error is worth surfacing even with the decorative
        // theme turned off, and that was already this method's behaviour
        // before effects volume existed.
        guard effectsVolume > 0 else { return }
        NSSound.beep()
    }

    func previewSelectedTheme() {
        play(cue: .open, theme: selectedTheme)
    }

    func preview(theme: SoundTheme) {
        play(cue: .open, theme: theme)
    }

    func hasAudioFiles(for theme: SoundTheme) -> Bool {
        guard let resourceID = theme.resourceID else { return theme == .off }
        return FileManager.default.fileExists(atPath: cueURL(resourceID: resourceID, cue: .open).path)
            && FileManager.default.fileExists(atPath: cueURL(resourceID: resourceID, cue: .close).path)
    }

    private func prewarm(theme: SoundTheme) {
        _ = players(for: theme)
    }

    private func play(cue: SoundCueKind, theme: SoundTheme) {
        activePlayer?.stop()
        // `theme` here is a parameter, not always `selectedTheme` (previewing
        // an unselected theme passes it in directly) - `isEffectivelyMuted`
        // reads `selectedTheme`, so the off check stays inline for this one
        // call, checked against whichever theme is actually about to play.
        guard theme != .off, effectsVolume > 0, let player = players(for: theme)?.player(for: cue) else {
            activePlayer = nil
            return
        }
        player.currentTime = 0
        player.volume = effectsVolume
        player.prepareToPlay()
        player.play()
        activePlayer = player
    }

    private func players(for theme: SoundTheme) -> SoundCuePlayers? {
        if let cached = playerCache[theme] { return cached }
        guard let resourceID = theme.resourceID else { return nil }
        do {
            let open = try AVAudioPlayer(contentsOf: cueURL(resourceID: resourceID, cue: .open))
            let close = try AVAudioPlayer(contentsOf: cueURL(resourceID: resourceID, cue: .close))
            open.prepareToPlay()
            close.prepareToPlay()
            let players = SoundCuePlayers(open: open, close: close)
            playerCache[theme] = players
            return players
        } catch {
            print("Sound asset unavailable for \(theme.rawValue): \(error.localizedDescription)")
            return nil
        }
    }

    private func cueURL(resourceID: String, cue: SoundCueKind) -> URL {
        resourceDirectory.appendingPathComponent("\(resourceID)-\(cue.rawValue).wav")
    }
}
