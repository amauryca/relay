#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app=build/Relay.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/plugins"
cp resources/Info.plist "$app/Contents/"
cp resources/setup.sh "$app/Contents/Resources/"
clang -O2 -mmacosx-version-min=14 -fobjc-arc -c src/Display.m -o build/Display.o
clang -dynamiclib -O2 src/RelayOutput.m $(pkg-config --cflags --libs gstreamer-video-1.0) -framework CoreMedia -o "$app/Contents/Resources/plugins/libgstrelayoutput.dylib"
swiftc -O -module-cache-path build/ModuleCache -target arm64-apple-macos14 -import-objc-header src/Display.h src/*.swift build/Display.o -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework QuartzCore -o "$app/Contents/MacOS/Relay"
codesign -f -s - "$app/Contents/Resources/plugins/libgstrelayoutput.dylib"
xattr -cr "$app"
codesign -f -s - "$app"
codesign --verify --strict --deep "$app"
