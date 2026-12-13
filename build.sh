#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "$0")"
stage="$(mktemp -d .tts-build.XXXXXXXX)"
trap 'rm -rf -- "$stage"' EXIT
mkdir -p "$stage/TTS.app/Contents/MacOS"
cp Info.plist "$stage/TTS.app/Contents/Info.plist"
/usr/bin/clang -fobjc-arc -O2 -mmacosx-version-min=14.0 \
    -framework AppKit -framework AudioToolbox -framework ApplicationServices \
    -framework Carbon -framework Vision main.m speech_audio.m -o "$stage/TTS.app/Contents/MacOS/TTS"
signing_identity="${TTS_SIGNING_IDENTITY:-}"
if [[ -z "$signing_identity" ]]; then
    if /usr/bin/security find-identity -v -p codesigning | /usr/bin/grep -Fq '"Local TTS Code Signing"'; then
        signing_identity="Local TTS Code Signing"
    else
        signing_identity="-"
    fi
fi
if ! command -v uv >/dev/null; then
    echo "Для сборки компонента озвучки Ava установи uv." >&2
    exit 1
fi
uv run --no-project --python 3.12 --with edge-tts==7.4.2 --with pyinstaller==6.22.3 \
    pyinstaller --onedir --name tts-edge --log-level WARN \
    --distpath "$stage/TTS.app/Contents/Resources" --workpath "$stage/work" --specpath "$stage" \
    --recursive-copy-metadata edge-tts \
    edge_speech.py
/usr/bin/codesign --force --sign "$signing_identity" "$stage/TTS.app"
/usr/bin/codesign --verify --strict --deep "$stage/TTS.app"
if [[ -e TTS.app ]]; then
    mv TTS.app "$stage/previous.app"
fi
mv "$stage/TTS.app" TTS.app
