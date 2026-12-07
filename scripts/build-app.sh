#!/bin/zsh
# Build "PhotoCatalog.app" (arm64) into build/, zip it (for in-app updates) and put it in a DMG (for the
# Python versions ≤ 1.7, whose updater installs from a DMG).
# Needs the Xcode Command Line Tools (xcode-select --install); full Xcode is not required.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --package-path app

APP="build/PhotoCatalog.app"
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/web"
cp app/.build/release/PhotoCatalog "$APP/Contents/MacOS/"
cp app/Info.plist "$APP/Contents/"
cp app/AppIcon.icns "$APP/Contents/Resources/"
cp visualizer/index.html visualizer/app.js "$APP/Contents/Resources/web/"

# Ad-hoc signature: enough to run locally; another Mac needs "Open Anyway" once.
codesign --force --deep -s - "$APP"
ditto -c -k --keepParent "$APP" build/PhotoCatalog.zip
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' app/Info.plist)
hdiutil create -quiet -volname "PhotoCatalog $VERSION" -srcfolder "$APP" -ov -format UDZO "build/PhotoCatalog-$VERSION.dmg"
echo "Built $APP, build/PhotoCatalog.zip and build/PhotoCatalog-$VERSION.dmg"
