#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
xcrun clang -O2 -Wall -Wextra -Werror Tests/light-check.c -o build/light-check && build/light-check
xcrun swiftc -import-objc-header Luma/Light.h Luma/Director.swift Tests/main.swift -o build/check-director && build/check-director &
checks=$!
xcodebuild -quiet -project Luma.xcodeproj -scheme Luma -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$PWD/build/DerivedData" \
  CODE_SIGNING_ALLOWED=NO build
app="$PWD/build/DerivedData/Build/Products/Release-iphoneos/Luma.app"
wait "$checks"
test -f "$app/Luma"
file "$app/Luma"
xcrun lipo "$app/Luma" -verify_arch arm64
xcrun vtool -show-build "$app/Luma"
plutil -lint "$app/Info.plist"
test "$(plutil -extract CFBundleSupportedPlatforms.0 raw "$app/Info.plist")" = iPhoneOS
test -s "$app/Assets.car"
test ! -e "$app/embedded.mobileprovision"
test ! -d "$app/_CodeSignature"
mkdir -p build/Payload
ditto "$app" build/Payload/Luma.app
(cd build && zip -q -r -y Luma-unsigned.ipa Payload)
unzip -tq build/Luma-unsigned.ipa
echo 'Created build/Luma-unsigned.ipa. Sign before installing on a device.'
