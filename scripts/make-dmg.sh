#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
./scripts/make-app.sh

STAGE=".build/dmg-stage"
DMG="Dimmer.dmg"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R Dimmer.app "$STAGE/Dimmer.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname Dimmer -srcfolder "$STAGE" -ov -format UDZO "$DMG"
rm -rf "$STAGE"
codesign --force --sign - "$DMG"
echo "built $(pwd)/$DMG"
