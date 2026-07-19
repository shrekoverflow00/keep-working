#!/bin/bash
# Builds KeepWorking.app into the project root.
# Signs with a Developer ID Application identity when one is in the keychain
# (hardened runtime, ready for notarization); falls back to ad-hoc otherwise.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP=KeepWorking.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/KeepWorking "$APP/Contents/MacOS/"
cp Info.plist "$APP/Contents/"

IDENTITY=$(security find-identity -v -p codesigning | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"' || true)
if [ -n "$IDENTITY" ]; then
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
    echo "Built $APP (signed: $IDENTITY)"
    echo "To notarize: ditto -c -k --keepParent $APP KeepWorking.zip"
    echo "  xcrun notarytool submit KeepWorking.zip --keychain-profile keepworking --wait"
    echo "  xcrun stapler staple $APP   # then re-zip for distribution"
else
    codesign --force --sign - "$APP"
    echo "Built $APP (ad-hoc signed — recipients need right-click → Open)"
fi
