# tinyVoice

Hold a key, dictate a sentence in English or Ukrainian and release to paste it into your note. Correct a name once and tinyVoice can use that spelling next time.

[Watch the 21-second replay](demo/dictation.mp4) · [Run the example](docs/Measurements.md) · [Build for macOS](#build-a-local-app-bundle) · [Update status](docs/Distribution.md)

![English dictation followed by two Ukrainian notes. The second note uses the spelling Caravela learned from the first.](demo/dictation.gif)

*Silent replay using synthetic speech processed by Parakeet v3. The top line follows the spoken words. The illustrated note shows what gets pasted on release.*

> **English** &nbsp; The first draft is ready, and I love the new cover.
>
> **Українська** &nbsp; Ми презентували Caravela на виставці у Львові.

**Source build for macOS 14+.** There is no public installer yet. Automatic updates are inactive in this snapshot.

## Teach a spelling once

1. Select **Learning glossary**. Hold your dictation shortcut while speaking, then release it. FluidAudio runs Parakeet TDT v3 locally through Core ML.
2. In the field where the text landed, change `каравелу` to `Caravela`. Press **⌃⌥F** (Learn from my fix). Accessibility permission lets tinyVoice read the edited field.
3. Dictate a different sentence. The recognizer returned “Ми тестували каравелу, а потім пішли пити каву.” The glossary produced **“Ми тестували Caravela, а потім пішли пити каву.”**

[PasteCorrectionLearner](Sources/WhisperType/PasteCorrectionLearner.swift) compares the words before and after the edit. A single word can become one or two words. One explicit fix is enough. Background suggestions go through a separate review process.

[TermFixer](Sources/WhisperType/TermFixer.swift) checks protected words first, then exact aliases, then phonetic matches. A phonetic key shorter than six characters gets no fuzzy match. Longer keys allow one edit, or two from eight characters, with a narrow exception for inflected names. This step runs on the Mac without a language model.

## Where the time goes

| Measurement | Median | 95th percentile |
| --- | ---: | ---: |
| Key release to paste command, 62 clips up to 5 seconds | **242.5 ms** | 487 ms |
| Same interval, all 315 matched dictations | 360 ms | 768 ms |
| Glossary alone, 2,000 runs of the second Ukrainian sentence | **49 µs** | 54.1 µs |

The first two rows end when macOS receives the paste command. They do not measure when the destination draws the text or whether every word was correct. [Measurement method and runnable Swift examples](docs/Measurements.md).

## Where the comma comes from

The recognizer supplied the comma in the example. The glossary replaces the word and keeps the punctuation. Pressing ⌃⌥F after changing only a comma creates no word alias.

For a recurring preference such as a comma before *що*, [StyleRules](Sources/WhisperType/StyleRules.swift) compares raw and corrected sentences. It keeps up to 25 recent pairs of at least 20 characters with equal word counts and at most 10% changed words. After eight qualifying examples, the [teacher](Sources/WhisperType/GlossaryTeacher.swift) can ask a model to distill writing rules. **Quick model** and **Full model** can use those rules. The glossary path skips that extra model call.

## Who promised the Friday build?

![Native meeting transcript cells rendered with three sample turns](demo/meeting.png)

*Three sample turns rendered with the native transcript cells. No meeting was recorded for this image.*

tinyVoice captures microphone and system audio separately. Optional [speaker separation](Sources/WhisperType/MeetingDiarizer.swift) groups turns by voice. “Speaker 1” is a label, not a verified identity. Search the transcript, check the timestamp, edit a line or turn the discussion into notes and tasks.

In [tinyBrain](https://github.com/edwin0912-00/tinyBrain-macOS#find-a-promise-from-a-call), choose **Синхронізувати tinyVoice** and search for `Caravela`. The match includes the question at 00:12 and the reply at **00:17**. The two apps share local files directly. No export or agent is needed. [How selected notes could reach an MCP agent](https://github.com/edwin0912-00/tinyBrain-macOS#agent-access-and-semantic-search).

For meeting assistance, choose a local model through Ollama or configure a CLI such as Claude Code or Codex. A service-backed CLI can send transcript text off the Mac. Check the provider before recording a private conversation.

## Requirements

- macOS 14 or later.
- Swift 5.9 or later and the Xcode Command Line Tools to build.
- A Mac with microphone access for dictation. System-audio capture needs the relevant macOS permission and may be unavailable on some setups.

## Build a local app bundle

From a checkout with the Xcode command line tools installed, run

```sh
./scripts/build-app.sh
```

The script resolves Swift dependencies, builds the executable and seals `dist/tinyVoice.app` with an ad hoc signature. Choose a new output path if the destination exists. It does not launch or install the app. Speech models download separately. The app shares its identifier and storage with earlier versions, so test in a separate macOS account if you have an existing library.

[Package.swift](Package.swift) defines the `AEDWhisper` executable target (113 Swift files under `Sources/WhisperType`) and the `AEDWhisperTests` target (178 test files with 1,385 `func test*` tests under `Tests/WhisperTypeTests`). Run the test suite with `swift test`; it was not run while preparing this snapshot.

[What passed in the isolated packaging and Sparkle tests](docs/Distribution.md) · [Overlay animation](demo/overlay-runtime.gif) · [Style comparison](demo/overlay-styles.gif)

## Run the overlay demos

These pages use synthetic data and can be opened locally without running the app:

```sh
open Resources/OverlayRenderer/runtime.html
open Resources/OverlayRenderer/preview.html
```

Static frames: [runtime](demo/overlay-runtime.png) · [style comparison](demo/overlay-styles.png).

## Data and network behavior

This source snapshot contains no recordings, meeting segments, transcripts, or customer documents. A running app creates its own local recording and meeting data when used. Review the app's selected transcription, correction, and meeting providers before entering private conversations. Local providers stay on-device; service-backed providers can send audio or transcript text to their respective services. Sparkle stays inactive without a configured public key.

The default backend runs Parakeet through FluidAudio. Choosing ElevenLabs Scribe Realtime sends audio to ElevenLabs. Optional speaker separation downloads FluidAudio models on first use. Its Parakeet model is not bundled and can be downloaded by the app at runtime. Other WhisperKit model choices can also download model files at runtime. This source snapshot does not install, start, or run the app or any ASR model.

## Included and excluded

Included: app source, test sources without private fixture data, Swift package pins, app resources, the licensed Smart Turn and Silero VAD Core ML bundles, dependency notices, and synthetic overlay demos.

Excluded: internal handoffs and engineering history, private evaluation recordings, meeting/history data, recordings, model caches, the twelve WAV sound cues (their provenance is not established), local signing identities, and signed release artifacts. Procedural gesture feedback remains in source; the themed WAV cues are absent from this snapshot.

The only test removed from `AssistantMomentClassifierTests` was the opt-in Ollama evaluation that reads a private meeting-segment corpus. Opt-in probes gated behind `TINYVOICE_PROBE=1` remain and are skipped by default (`XCTSkip`), including [RealGlossaryTeachingProbe](Tests/WhisperTypeTests/RealGlossaryTeachingProbe.swift) (which can read local history and use Ollama) and [CaptureEvidenceProbeTests](Tests/WhisperTypeTests/CaptureEvidenceProbeTests.swift) (which records 3-second microphone and system-audio samples). The remaining test sources are included but were not run while preparing this snapshot.

## Credits and licensing

- FluidAudio — Apache-2.0. The runtime can obtain Parakeet TDT 0.6B v3 under CC BY 4.0; see `Notices/` and `Resources/THIRD_PARTY_NOTICES.txt`.
- Silero VAD Core ML resource — MIT; source revision and file hashes are recorded in `Resources/VoiceActivity/provenance.json`.
- Smart Turn Core ML resource — BSD-2-Clause; see `Resources/SmartTurn/LICENSE` and `README.md` for its model source.
- WhisperKit — MIT; Sparkle — MIT. Additional dependency notices are in `Notices/`.

## Authorship and rights

Original project code by [Edwin Novak](https://github.com/edwin0912-00). Publication grants no additional license to reuse, modify or redistribute this work. Existing licenses, contributor rights and third-party notices remain in effect. See the [upstream notices](Notices/).
