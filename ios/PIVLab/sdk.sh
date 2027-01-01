# Sourced by both builds. Check the exact source archives before compilation.
set -euo pipefail
sdk="$1"
triple="$2"
base="$work/deps"
mkdir -p "$base"
(
cd "$base"
curl -fsSL --retry 2 https://codeload.github.com/apple/swift-log/tar.gz/refs/tags/1.6.4 -o log.tar.gz
curl -fsSL --retry 2 https://codeload.github.com/Yubico/yubikit-swift/tar.gz/03fe66d15b6e863e87a44c7a263b7bffedda9d79 -o yk.tar.gz
echo '0c5ce73e9e90da99391600436317e2ed7186645c63ae9e866321c3e977b7d587  log.tar.gz' | shasum -a 256 -c -
echo '6b29f9d172fdcd2ae5527badb4394fe55c7c7b098df6e6687388be322675289d  yk.tar.gz' | shasum -a 256 -c -
tar xzf log.tar.gz
tar xzf yk.tar.gz
cp swift-log-*/LICENSE.txt "$app/SwiftLogLicense.txt"
cp swift-log-*/NOTICE.txt "$app/SwiftLogNotice.txt"
cp yubikit-swift-*/LICENSE "$app/YubiKitLicense.txt"
compile=(xcrun -sdk "$sdk" swiftc -sdk "$(xcrun -sdk "$sdk" --show-sdk-path)" -target "$triple" -parse-as-library -emit-module -emit-library -static -whole-module-optimization -Osize)
"${compile[@]}" -swift-version 5 -module-name Logging -emit-module-path "$base/Logging.swiftmodule" swift-log-*/Sources/Logging/*.swift -o libLogging.a
find yubikit-swift-*/YubiKit/YubiKit -type f -name '*.swift' -not -path '*.docc/*' > sources.txt
sources=()
while IFS= read -r file; do sources+=("$file"); done < sources.txt
echo "::notice::Building ${#sources[@]} sources for $triple"
"${compile[@]}" -swift-version 6 -module-name YubiKit -emit-module-path "$base/YubiKit.swiftmodule" -package-name YubiKit -I . "${sources[@]}" -o libYubiKit.a
)

for artifact in Logging.swiftmodule YubiKit.swiftmodule libLogging.a libYubiKit.a; do
  test -s "$base/$artifact" || { echo "::error::Missing $artifact"; exit 1; }
done
echo "::notice::Modules ready in $base"
