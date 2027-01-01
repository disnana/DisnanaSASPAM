#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p dist
work=$(mktemp -d)
app=$work/PIVLab.app
mkdir -p "$app"
cp ios/PIVLab/PIV*.png ios/PIVLab/Info.plist "$app/"
plutil -replace DTPlatformName -string iphonesimulator "$app/Info.plist"
plutil -replace CFBundleSupportedPlatforms.0 -string iPhoneSimulator "$app/Info.plist"
id=$(xcrun simctl list devices available -j | python3 -c 'import sys,json; print(next(d["udid"] for k,v in json.load(sys.stdin)["devices"].items() if "iOS-26" in k for d in v if d["name"].startswith("iPhone")))')
xcrun simctl boot "$id"
source ios/PIVLab/sdk.sh iphonesimulator "$(uname -m)-apple-ios26.0-simulator"
xcrun -sdk iphonesimulator swiftc -swift-version 5 -parse-as-library -target "$(uname -m)-apple-ios26.0-simulator" -sdk "$(xcrun -sdk iphonesimulator --show-sdk-path)" -I "$base" -L "$base" -lYubiKit -lLogging -lz -Xlinker -dead_strip ios/PIVLab/*.swift -o "$app/PIVLab"
codesign -s - --force "$app"
xcrun simctl bootstatus "$id" -b
xcrun simctl install "$id" "$app"
xcrun simctl launch "$id" com.disnana.PIVLab
sleep 5
xcrun simctl io "$id" screenshot dist/PIVLab-screen.png
xcrun simctl terminate "$id" com.disnana.PIVLab
