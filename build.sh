#!/bin/bash
# Builds "Lyrics Helper.app" into ./build (no Xcode project needed).
set -euo pipefail
cd "$(dirname "$0")"
APP="build/Lyrics Helper.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -swift-version 5 -O -target arm64-apple-macos14.4 \
  -framework Cocoa -framework SwiftUI -framework ServiceManagement -framework CoreAudio -framework AVFoundation \
  -o "$APP/Contents/MacOS/LyricsHelper" Sources/*.swift
# Listening engine: whisper.cpp (Homebrew) transcribing audio handed over through a pipe.
WH=/opt/homebrew/opt/whisper.cpp GG=/opt/homebrew/opt/ggml
if [ -f "$WH/include/whisper.h" ]; then
  swiftc -swift-version 5 -O -target arm64-apple-macos14.4 -import-objc-header Engine/bridge.h \
    -Xcc -I"$WH/include" -Xcc -I"$GG/include" -L"$WH/lib" -L"$GG/lib" -lwhisper -lggml \
    -o "$APP/Contents/MacOS/lyrics-listen-engine" Engine/main.swift 2>&1 | grep -v "built for newer" || true
  codesign --force --sign - "$APP/Contents/MacOS/lyrics-listen-engine"
else
  echo "whisper.cpp not installed: building without the listening engine"
fi
cp Info.plist "$APP/Contents/Info.plist"
cp tools/anchor.py tools/suggest.py tools/align.py tools/worker.py tools/library.js tools/needs_remove.js tools/lyrics_field.js tools/vocals.py tools/recheck.py tools/better.py tools/beats.py tools/music.py tools/songmap.py tools/mashup_scan.py tools/pairs.py "$APP/Contents/Resources/"
codesign --force --sign - "$APP"
echo "Built: $PWD/$APP"
