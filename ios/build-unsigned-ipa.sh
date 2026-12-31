#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcodebuild -project ios/DisnanaApproval.xcodeproj -target DisnanaApproval \
  -configuration Release -sdk iphoneos \
  ARCHS=arm64 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  SYMROOT="$work/saspam-build" build
app="$work/saspam-build/Release-iphoneos/DisnanaApproval.app"
test -f "$app/Info.plist"
test -x "$app/DisnanaApproval"
test ! -e "$app/embedded.mobileprovision"
test ! -e "$app/_CodeSignature"
xcrun lipo "$app/DisnanaApproval" -verify_arch arm64
mkdir -p "$work/saspam-ipa/Payload" dist
ditto "$app" "$work/saspam-ipa/Payload/DisnanaApproval.app"
ditto -c -k --keepParent "$work/saspam-ipa/Payload" \
  "$work/DisnanaApproval.ipa"
unzip -tq "$work/DisnanaApproval.ipa"
mv "$work/DisnanaApproval.ipa" dist/
(cd dist && shasum -a 256 DisnanaApproval.ipa > DisnanaApproval.ipa.sha256)
