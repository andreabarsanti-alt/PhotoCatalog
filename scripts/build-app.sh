#!/bin/zsh
# Build "PhotoCatalog.app" (universal: Apple silicon + Intel) into build/, zip it (for in-app updates) and put it in a DMG (for the
# Python versions ≤ 1.7, whose updater installs from a DMG).
# Needs the Xcode Command Line Tools (xcode-select --install); full Xcode is not required.
set -euo pipefail
cd "$(dirname "$0")/.."

# Universal: Apple silicon and Intel (e.g. an iMac 2019), built one after the other and joined with lipo.
swift build -c release --package-path app --arch arm64
swift build -c release --package-path app --arch x86_64
ARM=$(swift build -c release --package-path app --arch arm64 --show-bin-path)
X86=$(swift build -c release --package-path app --arch x86_64 --show-bin-path)

APP="build/PhotoCatalog.app"
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/web"
lipo -create "$ARM/PhotoCatalog" "$X86/PhotoCatalog" -output "$APP/Contents/MacOS/PhotoCatalog"
cp app/Info.plist "$APP/Contents/"
cp app/AppIcon.icns "$APP/Contents/Resources/"
cp visualizer/index.html visualizer/app.js visualizer/assistant.js visualizer/assistant-tools.js "$APP/Contents/Resources/web/"

# Ad-hoc signature: enough to run locally; another Mac needs "Open Anyway" once.
codesign --force --deep -s - "$APP"
ditto -c -k --keepParent "$APP" build/PhotoCatalog.zip
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' app/Info.plist)
hdiutil create -quiet -volname "PhotoCatalog $VERSION" -srcfolder "$APP" -ov -format UDZO "build/PhotoCatalog-$VERSION.dmg"
echo "Built $APP, build/PhotoCatalog.zip and build/PhotoCatalog-$VERSION.dmg"
