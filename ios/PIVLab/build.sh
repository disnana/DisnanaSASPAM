#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$PWD/dist
mkdir -p "$out"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp ios/PIVLab/ProofTest.txt "$work/ProofTest.swift"
xcrun --sdk macosx swiftc -parse-as-library ios/PIVLab/Proof.swift "$work/ProofTest.swift" -o "$work/proof-test"
"$work/proof-test"
app=$work/Payload/PIVLab.app
mkdir -p "$app"
cp ios/PIVLab/Info.plist "$app"
cp ios/PIVLab/PIV*.png "$app/"
plutil -lint "$app/Info.plist"
source ios/PIVLab/sdk.sh iphoneos arm64-apple-ios26.0
xcrun -sdk iphoneos swiftc -swift-version 5 -parse-as-library -target arm64-apple-ios26.0 -Xlinker -no_adhoc_codesign -O -sdk "$(xcrun -sdk iphoneos --show-sdk-path)" -I "$base" -L "$base" -lYubiKit -lLogging -lz -Xlinker -dead_strip ios/PIVLab/*.swift -o "$app/PIVLab"
xcrun lipo "$app/PIVLab" -verify_arch arm64
cd "$work"
ditto -ck --keepParent Payload "$out/PIVLab.ipa"
cd "$out"
unzip -tq PIVLab.ipa
shasum -a 256 PIVLab*.ipa > PIVLab.sha256
cat PIVLab.sha256
