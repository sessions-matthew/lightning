#!/usr/bin/env bash
set -euo pipefail

# Downloads official SkiaSharp.NativeAssets.iOS prebuilt frameworks (arm64 device + arm64/x86_64 simulator)
# and extracts both libSkiaSharp.framework and libSkiaSharp.dylib for `-Dtarget=aarch64-ios` and `-Dtarget=aarch64-ios-simulator`.

VERSION="${1:-4.153.2}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

NUPKG_URL="https://api.nuget.org/v3-flatcontainer/skiasharp.nativeassets.ios/${VERSION}/skiasharp.nativeassets.ios.${VERSION}.nupkg"
echo "Fetching SkiaSharp.NativeAssets.iOS v${VERSION}..."
curl -fSL "$NUPKG_URL" -o "$TMP_DIR/skiasharp-ios.zip"
unzip -q "$TMP_DIR/skiasharp-ios.zip" -d "$TMP_DIR/extracted"

rm -rf "$ROOT_DIR/vendor/skiasharp/lib/ios-device" "$ROOT_DIR/vendor/skiasharp/lib/ios-sim"
mkdir -p "$ROOT_DIR/vendor/skiasharp/lib/ios-device"
mkdir -p "$ROOT_DIR/vendor/skiasharp/lib/ios-sim"

cp -R "$TMP_DIR/extracted/runtimes/ios/native/libSkiaSharp.framework" \
   "$ROOT_DIR/vendor/skiasharp/lib/ios-device/libSkiaSharp.framework"
cp "$TMP_DIR/extracted/runtimes/ios/native/libSkiaSharp.framework/libSkiaSharp" \
   "$ROOT_DIR/vendor/skiasharp/lib/ios-device/libSkiaSharp.dylib"

IOS_SDK_DIR="$(DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)"
if [[ -z "$IOS_SDK_DIR" ]]; then
    IOS_SDK_DIR="/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"
fi
IOS_SDK_TBD="${IOS_SDK_DIR}/usr/lib/libSystem.B.tbd"
if [[ -f "$IOS_SDK_TBD" ]]; then
    for tbd_name in libSystem_ios.tbd libSystem.B.tbd libSystem.tbd libc.tbd; do
        sed 's/\[ arm64e-ios/[ arm64-ios, arm64e-ios/g' "$IOS_SDK_TBD" > "$ROOT_DIR/vendor/skiasharp/lib/ios-device/${tbd_name}"
    done
fi

cp -R "$TMP_DIR/extracted/runtimes/iossimulator/native/libSkiaSharp.framework" \
   "$ROOT_DIR/vendor/skiasharp/lib/ios-sim/libSkiaSharp.framework"
cp "$TMP_DIR/extracted/runtimes/iossimulator/native/libSkiaSharp.framework/libSkiaSharp" \
   "$ROOT_DIR/vendor/skiasharp/lib/ios-sim/libSkiaSharp.dylib"

echo "Installed iOS device & simulator libSkiaSharp.framework + libSkiaSharp.dylib into vendor/skiasharp/lib/ios-{device,sim}/"
