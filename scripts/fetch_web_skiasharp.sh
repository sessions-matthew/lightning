#!/usr/bin/env bash
set -euo pipefail

# Downloads SkiaSharp.NativeAssets.WebAssembly prebuilt static library (`libSkiaSharp.a`)
# into `vendor/skiasharp/lib/web/`.

VERSION="${1:-4.153.2}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

NUPKG_URL="https://api.nuget.org/v3-flatcontainer/skiasharp.nativeassets.webassembly/${VERSION}/skiasharp.nativeassets.webassembly.${VERSION}.nupkg"
echo "Fetching SkiaSharp.NativeAssets.WebAssembly v${VERSION}..."
curl -fSL "$NUPKG_URL" -o "$TMP_DIR/skiasharp-web.zip"
unzip -q "$TMP_DIR/skiasharp-web.zip" -d "$TMP_DIR/extracted"

mkdir -p "$ROOT_DIR/vendor/skiasharp/lib/web"

cp "$TMP_DIR/extracted/buildTransitive/netstandard1.0/libSkiaSharp.a/5.0.6/st/libSkiaSharp.a" \
   "$ROOT_DIR/vendor/skiasharp/lib/web/libSkiaSharp.a"

if [[ -f "$TMP_DIR/extracted/buildTransitive/netstandard1.0/libSkiaSharp.a/5.0.6/st,simd/libSkiaSharp.a" ]]; then
    cp "$TMP_DIR/extracted/buildTransitive/netstandard1.0/libSkiaSharp.a/5.0.6/st,simd/libSkiaSharp.a" \
       "$ROOT_DIR/vendor/skiasharp/lib/web/libSkiaSharp_simd.a"
fi

echo "Installed WebAssembly libSkiaSharp.a into vendor/skiasharp/lib/web/"
