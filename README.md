# tinyVoice

A native macOS menu bar app for hold-to-dictate, meeting notes, and notch-aware recording feedback. The app keeps the cursor in the current text field while dictation is processed.

![Synthetic tinyVoice recording overlay demo](demo/overlay-runtime.gif)

*This demo uses generated text and synthetic animation input. It contains no recording.*

[Build](#build-a-local-app-bundle) · [Overlay demos](#run-the-overlay-demos) · [Component notices](Notices) · [Little helpers](https://github.com/edwin0912-00/little-helpers)

## Features

- Hold a configurable hotkey to record a dictation and paste the result into the focused app.
- Show recording and processing states around a MacBook notch, or at the top centre of a display without a notch.
- Record separate microphone and system-audio lanes for meetings, then create speaker-grouped notes, search, tasks, and exports.
- Apply a local glossary and optional text correction. The optional ElevenLabs path can send audio off-device; selected Claude, Codex, or other service-backed correction and assistant paths can send transcript text.

![Synthetic comparison of the overlay styles](demo/overlay-styles.gif)

*The styles demo uses the standalone preview page and synthetic audio-level animation.*

## Requirements

- macOS 14 or later.
- Swift 5.9 or later and the Xcode Command Line Tools to build.
- A Mac with microphone access for dictation. System-audio capture needs the relevant macOS permission and may be unavailable on some setups.

## Build a local app bundle

The package pins Swift dependencies in `Package.resolved`. Resolving them may contact their upstream repositories. The script below builds and assembles a local `.app`; it does not install or launch it. It does not fetch speech models or produce a signed/notarized release.

```sh
swift package resolve
./scripts/build-app.sh /path/to/new/tinyVoice.app
```

The output path must not already exist. For a build without dependency resolution, first make sure the pinned packages are already present locally, then run:

```sh
swift build -c release --disable-automatic-resolution
./scripts/build-app.sh /path/to/new/tinyVoice.app
```

`AEDWhisper` remains the Swift package executable and bundle identifier `com.aed.whisper` remains the app's identifier for compatibility. The generated app bundle is unsigned and unnotarized. Do not treat it as a release installer.

## Run the overlay demos

These pages use synthetic data and can be opened locally without running the app:

```sh
open Resources/OverlayRenderer/runtime.html
open Resources/OverlayRenderer/preview.html
```

Static frames: [runtime](demo/overlay-runtime.png) · [style comparison](demo/overlay-styles.png).

## Data and network behavior

This source snapshot contains no recordings, meeting segments, transcripts, or customer documents. A running app creates its own local recording and meeting data when used. Review the app's selected transcription, correction, and meeting providers before entering private conversations. Local providers stay on-device; service-backed providers can send audio or transcript text to their respective services. The app's Info.plist retains its configured Sparkle update feed, so Sparkle may check that feed when the app is launched.

The app's default transcription backend uses FluidAudio/Parakeet. Its Parakeet model is not bundled and can be downloaded by the app at runtime. Other WhisperKit model choices can also download model files at runtime. This source snapshot does not install, start, or run the app or any ASR model.

## Included and excluded

Included: app source, test sources without private fixture data, Swift package pins, app resources, the licensed Smart Turn and Silero VAD Core ML bundles, dependency notices, and synthetic overlay demos.

Excluded: internal handoffs and engineering history, real-segment and private-audio evaluation probes, meeting/history data, recordings, model caches, the twelve WAV sound cues (their provenance is not established), local signing identities, and signed release artifacts. Procedural gesture feedback remains in source; the themed WAV cues are absent from this snapshot.

The only test removed from `AssistantMomentClassifierTests` was the opt-in Ollama evaluation that reads a private meeting-segment corpus. Audio/history-backed probe tests were also omitted. The remaining test sources are included but were not run while preparing this snapshot.

## Credits and licensing

- FluidAudio — Apache-2.0. The runtime can obtain Parakeet TDT 0.6B v3 under CC BY 4.0; see `Notices/` and `Resources/THIRD_PARTY_NOTICES.txt`.
- Silero VAD Core ML resource — MIT; source revision and file hashes are recorded in `Resources/VoiceActivity/provenance.json`.
- Smart Turn Core ML resource — BSD-2-Clause; see `Resources/SmartTurn/LICENSE` and `README.md` for its model source.
- WhisperKit — MIT; Sparkle — MIT. Additional dependency notices are in `Notices/`.

## Authorship and rights

Original project code by [Edwin Novak](https://github.com/edwin0912-00). Publication grants no additional license to reuse, modify or redistribute this work. Existing licenses, contributor rights and third-party notices remain in effect. See the [upstream notices](Notices/).
