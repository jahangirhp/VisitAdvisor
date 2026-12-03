#!/usr/bin/env bash
# Downloads the Phonon 31m Core ML model bundle (English voices, Apache-2.0)
# into ios/Vendor/PhononModels, where both apps pick it up as a folder.
# Run once, then `xcodegen` and build. Pinned to the runtime version in project.yml.
set -euo pipefail
VERSION=v0.8.0
URL="https://github.com/gradium-ai/xn-ptts/releases/download/$VERSION/phonon-31m-en-coreml.zip"
SHA256=843f9b39bed2068861777b121f12b9a233c2595d0175317ed2f12c55ea78217f
cd "$(dirname "$0")/.."
DEST=Vendor/PhononModels
if [ -f "$DEST/bundle.json" ]; then echo "Phonon model already in $DEST"; exit 0; fi
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
echo "Downloading Phonon 31m ($VERSION, about 95 MB)…"
curl -fL --progress-bar -o "$TMP/phonon.zip" "$URL"
if command -v shasum >/dev/null; then SUM="shasum -a 256"; else SUM=sha256sum; fi
echo "$SHA256  $TMP/phonon.zip" | $SUM -c -
unzip -q "$TMP/phonon.zip" -d "$TMP/x"
mkdir -p Vendor
rm -rf "$DEST"
mv "$TMP/x/phonon-31m-en" "$DEST"
echo "Done: $DEST ($(du -sh "$DEST" | cut -f1))"
