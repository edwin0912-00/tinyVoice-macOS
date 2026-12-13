#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/dist/tinyVoice.app}"

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "build-app.sh requires macOS." >&2
    exit 1
fi
if [[ -e "$OUT" ]]; then
    echo "Output already exists; choose a new path: $OUT" >&2
    exit 1
fi

swift build --package-path "$ROOT" -c release
BIN_DIR="$(swift build --package-path "$ROOT" -c release --show-bin-path)"
BINARY="$BIN_DIR/AEDWhisper"
SPARKLE="$BIN_DIR/Sparkle.framework"
if [[ ! -f "$BINARY" || ! -d "$SPARKLE" ]]; then
    echo "Expected release binary or Sparkle.framework is missing from $BIN_DIR" >&2
    exit 1
fi

CONTENTS="$OUT/Contents"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Frameworks" "$CONTENTS/Resources"
cp "$BINARY" "$CONTENTS/MacOS/AEDWhisper"
cp "$ROOT/Resources/Info.plist" "$CONTENTS/Info.plist"
printf 'APPL????' > "$CONTENTS/PkgInfo"
cp -R "$SPARKLE" "$CONTENTS/Frameworks/"

while IFS= read -r -d '' resource; do
    cp -R "$resource" "$CONTENTS/Resources/"
done < <(find "$ROOT/Resources" -mindepth 1 -maxdepth 1 ! -name Info.plist -print0)

cp -R "$ROOT/Notices" "$CONTENTS/Resources/"
chmod +x "$CONTENTS/MacOS/AEDWhisper"
# Seal the assembled resources after copying the executable and framework.
codesign --force --sign - --timestamp=none "$OUT"
codesign --verify --deep --strict "$OUT"
printf 'Created locally signed app bundle (ad hoc): %s\n' "$OUT"
