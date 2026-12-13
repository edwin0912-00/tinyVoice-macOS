# Two clocks in a dictation

**Key release → paste command.** The sample spans 27 November to 11 December 2026 across builds on one Mac. Of 319 posted events, 315 matched a down/up pair, one Parakeet result after release and a posted callback. The clip and held durations differed by less than one second. Elapsed time minus recorded pipeline time had to fall between −2 and 350 ms. The short subset contains 62 clips up to five seconds, with a median length of 2.69 seconds.

Across 315 events, the median recognition interval was 249 ms, the correction interval was below 1 ms in 219 events, and the median paste interval was 97 ms. Intervals are truncated to integer milliseconds. Medians do not add. The [paste code](../Sources/WhisperType/TextPaster.swift) allows 50 ms for focus before posting. Failed deliveries are outside this sample. No personal logs or transcripts are included.

**Glossary only.** An Apple M2 Max running macOS 26.7.3 processed one fixed sentence with the built-in glossary plus one alias. After 64 warmups, 2,000 calls to `fix` measured 49 µs median and 54.083 µs at the 95th percentile. This excludes speech recognition, disk writes, learning and pasting. It is a small warm benchmark.

Run from the tinyVoice repository root on macOS. The first example checks the edit and applies it in memory. The second times only the replacement.

```sh
out=$(mktemp -d)
src=Sources/WhisperType
swiftc -O "$src/TermFixer.swift" "$src/PasteCorrectionLearner.swift" demo/Learn.swift -o "$out/learn"
"$out/learn"
swiftc -O -whole-module-optimization "$src/TermFixer.swift" demo/AliasTiming.swift -o "$out/time"
"$out/time"
```

The English and two Ukrainian inputs were selected from synthetic speech recognized by Parakeet v3 without glossary processing. They illustrate one correction, not an accuracy test. The replay illustrates the key presses and paste in a sample editor. It uses word timings from the audio, with pauses added to read the edits.

## Check the meeting handoff

With [tinyBrain](https://github.com/edwin0912-00/tinyBrain-macOS) cloned beside this repository as `tinyBrain-macOS`, run the following in a fresh shell. The fixture writes three tinyVoice segments into a temporary directory, imports them into a temporary tinyBrain database and checks the quoted speaker turn.

```sh
out=$(mktemp -d)
swiftc -parse-as-library -emit-library -emit-module -module-name TinyBrainCore \
  ../tinyBrain-macOS/Sources/TinyBrainCore/*.swift -lsqlite3 \
  -emit-module-path "$out/TinyBrainCore.swiftmodule" -o "$out/libTinyBrainCore.dylib"
swiftc -parse-as-library -I "$out" -L "$out" -lTinyBrainCore \
  Sources/WhisperType/MeetingSegment.swift demo/MemoryProof.swift -o "$out/meeting"
"$out/meeting"
```

Expected results are one meeting each for `Caravela` and `Friday`, and none for `Monday`.
