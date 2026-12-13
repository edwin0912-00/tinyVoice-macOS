# Can I install tinyVoice?

The public repository offers a [local build](../README.md#build-a-local-app-bundle). There is no notarized download or active public update channel. The local signature seals the assembled bundle. It does not establish a Developer ID.

## What was checked on 13 December 2026

- The 113 Swift app files compiled and linked against previously built dependency objects. This was not a clean SwiftPM release build. The packaging step initially left a broken resource seal. [The build script](../scripts/build-app.sh) now signs after copying resources and verifies the result. After a ZIP round trip, all 122 files and links matched, including executable permissions. Gatekeeper rejected the ad hoc build.
- The [configuration check](../Sources/WhisperType/AppDelegate.swift) requires the approved HTTPS feed and a 32-byte public key. Both the public build 42 and a separate installed build 310 failed this check. The [feed](https://edwin0912-00.github.io/verstat-updates/tinyvoice/appcast.xml) returned HTTP 200 with zero items.
- Sparkle 2.9.6’s command-line driver found, downloaded and installed a signed test update from 42 to 43 over loopback. The test used copies with a unique bundle ID, a disposable key and a test version bump. The installed bundle passed strict code-signature verification. Flipping one bit in the ZIP produced Sparkle error 4005 and left build 42 intact.

The test exercised the installer outside the running app. It did not launch tinyVoice, run a scheduled update or replace an existing installation. Build 43 was a fixture.

A public release still needs a Developer ID distribution build, notarization, a persistent Sparkle signing key with its public half embedded, a signed release in the feed, and a clean-Mac install and upgrade check.
