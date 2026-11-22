#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
swift build -c release
APP="Dimmer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/dimmer "$APP/Contents/MacOS/dimmer"
cp Resources/Info.plist "$APP/Contents/Info.plist"
chmod +x "$APP/Contents/MacOS/dimmer"
codesign --force --sign - "$APP"
echo "built $(pwd)/$APP"
