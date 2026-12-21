#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
swift build -c release
APP="Dimmer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/dimmer "$APP/Contents/MacOS/dimmer"
cp Resources/Info.plist "$APP/Contents/Info.plist"
chmod +x "$APP/Contents/MacOS/dimmer"

# Prefer a freshly built Apple iconset on macOS so every Retina size is valid.
ICNS=""
if [ "$(uname -s)" = "Darwin" ] && [ -f Resources/AppIcon.png ] \
	&& command -v sips >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
	ICONSET=".build/AppIcon.iconset"
	rm -rf "$ICONSET"
	mkdir -p "$ICONSET"
	sips -z 16 16 Resources/AppIcon.png --out "$ICONSET/icon_16x16.png" >/dev/null
	sips -z 32 32 Resources/AppIcon.png --out "$ICONSET/icon_16x16@2x.png" >/dev/null
	sips -z 32 32 Resources/AppIcon.png --out "$ICONSET/icon_32x32.png" >/dev/null
	sips -z 64 64 Resources/AppIcon.png --out "$ICONSET/icon_32x32@2x.png" >/dev/null
	sips -z 128 128 Resources/AppIcon.png --out "$ICONSET/icon_128x128.png" >/dev/null
	sips -z 256 256 Resources/AppIcon.png --out "$ICONSET/icon_128x128@2x.png" >/dev/null
	sips -z 256 256 Resources/AppIcon.png --out "$ICONSET/icon_256x256.png" >/dev/null
	sips -z 512 512 Resources/AppIcon.png --out "$ICONSET/icon_256x256@2x.png" >/dev/null
	sips -z 512 512 Resources/AppIcon.png --out "$ICONSET/icon_512x512.png" >/dev/null
	sips -z 1024 1024 Resources/AppIcon.png --out "$ICONSET/icon_512x512@2x.png" >/dev/null
	iconutil -c icns "$ICONSET" -o .build/AppIcon.icns
	ICNS=".build/AppIcon.icns"
elif [ -f Resources/AppIcon.icns ]; then
	ICNS="Resources/AppIcon.icns"
else
	echo "missing app icon: need Resources/AppIcon.png on macOS, or Resources/AppIcon.icns" >&2
	exit 1
fi
cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$APP"

# Finder/LaunchServices can keep showing a cached icon-less bundle after a rebuild.
if [ "$(uname -s)" = "Darwin" ]; then
	touch "$APP"
	LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
	if [ -x "$LSREGISTER" ]; then
		"$LSREGISTER" -f "$APP" >/dev/null 2>&1 || true
	fi
fi

echo "built $(pwd)/$APP"
