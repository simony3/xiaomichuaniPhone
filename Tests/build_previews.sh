#!/bin/bash
set -euo pipefail
if [[ $# -ne 1 ]]; then echo "Usage: $0 OUTPUT_DIRECTORY" >&2; exit 2; fi
root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$1"
out="$(cd "$1" && pwd)"
dd="$(mktemp -d "${TMPDIR:-/tmp}/PhotoPort-release.XXXXXXXX")"
trap 'rm -rf "$dd"' EXIT
xcodebuild -quiet -project "$root/PhotoPort.xcodeproj" -scheme PhotoPortMac -configuration Release -destination 'generic/platform=macOS' -derivedDataPath "$dd" CODE_SIGN_IDENTITY=- GCC_GENERATE_DEBUGGING_SYMBOLS=NO build
xcodebuild -quiet -project "$root/PhotoPort.xcodeproj" -scheme PhotoPortReceiver -configuration Release -destination 'generic/platform=iOS Simulator' -derivedDataPath "$dd" CODE_SIGNING_ALLOWED=NO GCC_GENERATE_DEBUGGING_SYMBOLS=NO build
mac="$dd/Build/Products/Release/PhotoPortMac.app"
sim="$dd/Build/Products/Release-iphonesimulator/PhotoPortReceiver.app"
xcrun strip -S "$mac/Contents/MacOS/PhotoPortMedia" "$mac/Contents/MacOS/PhotoPortMac" "$sim/PhotoPortReceiver"
codesign --force --sign - "$mac/Contents/MacOS/PhotoPortMedia"
codesign --force --sign - "$mac"
codesign --force --sign - "$sim"
codesign --verify --deep --strict "$sim"
codesign --verify --deep --strict "$mac"
test -x "$mac/Contents/MacOS/PhotoPortMedia"
test -s "$mac/Contents/Resources/LiveTemplate.plist"
test -s "$sim/Assets.car"
ditto -c -k --keepParent "$mac" "$out/PhotoPort-macOS.zip"
ditto -c -k --keepParent "$sim" "$out/PhotoPort-iOS-Simulator.zip"
(cd "$root/android" && ./gradlew assembleDebug)
cp "$root/android/app/build/outputs/apk/debug/app-debug.apk" "$out/PhotoPort-Android-debug.apk"
