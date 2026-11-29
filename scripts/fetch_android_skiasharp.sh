#!/usr/bin/env bash
set -euo pipefail

# Downloads official SkiaSharp.NativeAssets.Android prebuilt libraries
# (arm64, arm, x64, x86) and extracts libSkiaSharp.so into vendor/skiasharp/lib/android-*/

VERSION="${1:-4.153.2}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

NUPKG_URL="https://api.nuget.org/v3-flatcontainer/skiasharp.nativeassets.android/${VERSION}/skiasharp.nativeassets.android.${VERSION}.nupkg"
echo "Fetching SkiaSharp.NativeAssets.Android v${VERSION}..."
curl -fSL "$NUPKG_URL" -o "$TMP_DIR/skiasharp-android.zip"
unzip -q "$TMP_DIR/skiasharp-android.zip" -d "$TMP_DIR/extracted"

mkdir -p "$ROOT_DIR/vendor/skiasharp/lib/android-arm64" \
         "$ROOT_DIR/vendor/skiasharp/lib/android-arm" \
         "$ROOT_DIR/vendor/skiasharp/lib/android-x64" \
         "$ROOT_DIR/vendor/skiasharp/lib/android-x86"

cp "$TMP_DIR/extracted/runtimes/android-arm64/native/libSkiaSharp.so" "$ROOT_DIR/vendor/skiasharp/lib/android-arm64/"
cp "$TMP_DIR/extracted/runtimes/android-arm/native/libSkiaSharp.so" "$ROOT_DIR/vendor/skiasharp/lib/android-arm/"
cp "$TMP_DIR/extracted/runtimes/android-x64/native/libSkiaSharp.so" "$ROOT_DIR/vendor/skiasharp/lib/android-x64/"
cp "$TMP_DIR/extracted/runtimes/android-x86/native/libSkiaSharp.so" "$ROOT_DIR/vendor/skiasharp/lib/android-x86/"

chmod +x "$ROOT_DIR/vendor/skiasharp/lib/android-"*"/libSkiaSharp.so" 2>/dev/null || true

echo "Installed Android libSkiaSharp.so into vendor/skiasharp/lib/android-{arm64,arm,x64,x86}/"
