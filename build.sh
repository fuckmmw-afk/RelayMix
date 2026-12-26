#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
work=$(mktemp -d "$PWD/build/relay.XXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/Payload/RelayMix.app"
mkdir -p "$app"
cp Resources/* "$app/"
plutil -lint "$app/Info.plist"
xcrun --sdk iphoneos swiftc -swift-version 5 -parse-as-library -O \
    -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" -target arm64-apple-ios15.0 \
    App/*.swift -o "$app/RelayMix"
otool -L "$app/RelayMix"
cd "$work"
zip -qr RelayMix.ipa Payload
unzip -t RelayMix.ipa
mv RelayMix.ipa ../../RelayMix.ipa
