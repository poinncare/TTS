#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "$0")"
stage="$(mktemp -d .tts-build.XXXXXXXX)"
trap 'rm -rf -- "$stage"' EXIT
mkdir -p "$stage/TTS.app/Contents/MacOS"
cp Info.plist "$stage/TTS.app/Contents/Info.plist"
/usr/bin/clang -fobjc-arc -O2 -mmacosx-version-min=14.0 \
    -framework AppKit -framework AVFoundation -framework ApplicationServices \
    -framework Carbon -framework NaturalLanguage -framework Vision main.m -o "$stage/TTS.app/Contents/MacOS/TTS"
signing_identity="${TTS_SIGNING_IDENTITY:-Local TTS Code Signing}"
if ! /usr/bin/security find-identity -v -p codesigning | /usr/bin/grep -Fq "\"$signing_identity\""; then
    echo "Не найден сертификат подписи: $signing_identity. Сборка остановлена, чтобы сохранить разрешения macOS." >&2
    exit 1
fi
/usr/bin/codesign --force --sign "$signing_identity" "$stage/TTS.app"
if [[ -e TTS.app ]]; then
    mv TTS.app "$stage/previous.app"
fi
mv "$stage/TTS.app" TTS.app
