#!/usr/bin/env bash
# Standalone build of Whisper Dictate Lite for a third-party Mac (Apple Silicon).
# Does NOT touch the installed app, ~/.config/whisper-dictate or any keys: it only writes to
# build-client/ and dist/client/ in the repository.
#   bash macbook/build_client.sh
# Result: dist/client/WhisperDictateLite-<ver>-arm64.dmg (+ .sha256, secret-scan report)
# Contents: ad-hoc signed .app with whisper-cli (static, Metal embedded) and ggml-small inside,
# so it works offline without a Gemini key; the user enters a key in the menu if they want cloud.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WORK="$ROOT/build-client"
DIST="$ROOT/dist/client"
WHISPER_SRC="$ROOT/vendor/whisper.cpp"
WHISPER_BUILD="$WORK/whisper"
MODEL="$WORK/model/ggml-small.bin"
MODEL_SHA="1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b"
VERSION="${WDL_VERSION:-0.1.1}"   # client build version (build.sh default stays for our install)
APP_NAME="Whisper Dictate Lite.app"
STAGE="$WORK/stage"
APP="$STAGE/$APP_NAME"
DMG="$DIST/WhisperDictateLite-$VERSION-arm64.dmg"

mkdir -p "$WORK/model" "$DIST"

echo "== whisper-cli (static, arm64, macOS 13+, Metal embedded)"
if [ ! -x "$WHISPER_BUILD/bin/whisper-cli" ]; then
  MACOSX_DEPLOYMENT_TARGET=13.0 cmake -S "$WHISPER_SRC" -B "$WHISPER_BUILD" -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_NATIVE=OFF -DGGML_BLAS=OFF \
    -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF -DWHISPER_SDL2=OFF -DWHISPER_CURL=OFF \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 \
    "-DCMAKE_C_FLAGS=-ffile-prefix-map=$WHISPER_SRC=whisper.cpp" \
    "-DCMAKE_CXX_FLAGS=-ffile-prefix-map=$WHISPER_SRC=whisper.cpp" >/dev/null
  cmake --build "$WHISPER_BUILD" --target whisper-cli -j 8 >/dev/null
fi

echo "== model ggml-small"
if [ ! -f "$MODEL" ]; then
  curl -fL --retry 3 -o "$MODEL.part" https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.bin
  mv "$MODEL.part" "$MODEL"
fi
echo "$MODEL_SHA  $MODEL" | shasum -a 256 -c -

echo "== app (ad-hoc)"
rm -rf "$STAGE"
mkdir -p "$STAGE"
WDL_VERSION="$VERSION" WDL_SIGN_IDENTITY=- bash "$HERE/build.sh" "$APP" >/dev/null
cp "$HERE/dictionary.client.example.txt" "$APP/Contents/Resources/dictionary.example.txt"
mkdir -p "$APP/Contents/Resources/whisper"
cp "$WHISPER_BUILD/bin/whisper-cli" "$APP/Contents/Resources/whisper/"
cp "$MODEL" "$APP/Contents/Resources/whisper/"
cp "$WHISPER_SRC/LICENSE" "$APP/Contents/Resources/whisper/LICENSE-whisper.cpp.txt"
xattr -cr "$APP"
codesign --force --sign - --identifier com.whisperdictate.lite.whisper-cli "$APP/Contents/Resources/whisper/whisper-cli"
codesign --force --sign - --identifier com.whisperdictate.lite "$APP"
codesign --verify --strict --verbose=1 "$APP"
for b in "$APP/Contents/MacOS/WhisperDictateLite" "$APP/Contents/Resources/whisper/whisper-cli"; do echo "$(basename "$b"): $(lipo -archs "$b")"; done

echo "== secret scan"
bash "$HERE/tools/scan_client.sh" "$APP" | tee "$DIST/secret-scan.txt"

echo "== dmg"
cp "$HERE/client/ИНСТРУКЦИЯ.txt" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "Whisper Dictate Lite" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
cp "$HERE/client/ИНСТРУКЦИЯ.txt" "$DIST/"
(cd "$DIST" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "Готово: $DMG ($(du -h "$DMG" | cut -f1))"
cat "$DMG.sha256"
