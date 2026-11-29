#!/usr/bin/env bash
set -euo pipefail

# Cross-compiles Lightning for Android (ARM64, ARM32, x86_64, or x86)
# and packages a self-contained debug APK with NativeActivity, libSkiaSharp, and assets.

CMD="${1:-apk}"
ARCH="${2:-arm64}"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

case "$ARCH" in
    arm64|aarch64)
        ZIG_TARGET="aarch64-linux-android"
        ABI_DIR="arm64-v8a"
        SKIA_SUBDIR="android-arm64"
        ;;
    arm|armv7|armeabi-v7a)
        ZIG_TARGET="arm-linux-androideabi"
        ABI_DIR="armeabi-v7a"
        SKIA_SUBDIR="android-arm"
        ;;
    x86_64|x64)
        ZIG_TARGET="x86_64-linux-android"
        ABI_DIR="x86_64"
        SKIA_SUBDIR="android-x64"
        ;;
    x86|i686)
        ZIG_TARGET="i686-linux-android"
        ABI_DIR="x86"
        SKIA_SUBDIR="android-x86"
        ;;
    *)
        echo "Unknown architecture: $ARCH (choose arm64, arm, x86_64, or x86)"
        exit 1
        ;;
esac

SKIA_SO_SRC="vendor/skiasharp/lib/${SKIA_SUBDIR}/libSkiaSharp.so"
if [[ ! -f "$SKIA_SO_SRC" ]]; then
    echo "Fetching Android SkiaSharp prebuilt libraries..."
    ./scripts/fetch_android_skiasharp.sh
fi

echo "==> Building portable WebAssembly editor plugins..."
zig build wasm-plugins

echo "==> Cross-compiling Lightning for Android (${ZIG_TARGET} / ${ABI_DIR})..."
zig build -Dtarget="${ZIG_TARGET}"

# Ensure jniLibs and assets directories exist in Android project
JNI_OUT_DIR="android/app/src/main/jniLibs/${ABI_DIR}"
mkdir -p "$JNI_OUT_DIR"
mkdir -p "android/app/src/main/assets"
mkdir -p "zig-out/android/apk"

# Deploy shared libraries
echo "==> Staging native libraries into ${JNI_OUT_DIR}..."
cp "zig-out/lib/liblightning.so" "${JNI_OUT_DIR}/liblightning.so"
cp "$SKIA_SO_SRC" "${JNI_OUT_DIR}/libSkiaSharp.so"

# Deploy assets
echo "==> Syncing assets into android/app/src/main/assets/assets..."
rm -rf "android/app/src/main/assets/assets"
mkdir -p "android/app/src/main/assets/assets"
if [[ -d "assets" ]]; then
    cp -R "assets/"* "android/app/src/main/assets/assets/"
fi
mkdir -p "android/app/src/main/assets/assets/wasm-plugins"
if compgen -G "zig-out/wasm-plugins/*.wasm" >/dev/null; then
    cp zig-out/wasm-plugins/*.wasm "android/app/src/main/assets/assets/wasm-plugins/"
fi
if [[ "${HOT_WASM:-0}" == "1" ]]; then
    echo "==> HOT_WASM=1: building and bundling lightning_guest.wasm..."
    zig build wasm-guest
    mkdir -p "android/app/src/main/assets/assets/wasm"
    cp "zig-out/wasm/lightning_guest.wasm" "android/app/src/main/assets/assets/wasm/lightning_guest.wasm"
fi

if [[ "$CMD" == "build" ]]; then
    echo "==> Successfully compiled and staged Android native libraries:"
    ls -lh "${JNI_OUT_DIR}/"
    exit 0
fi

# Package APK
echo "==> Packaging Android APK via Gradle wrapper..."
export JAVA_HOME="${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}"
if [[ -d "$JAVA_HOME" ]]; then
    export PATH="$JAVA_HOME/bin:$PATH"
fi

export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"

cd android
./gradlew assembleDebug --no-daemon
cd "$ROOT_DIR"

OUTPUT_APK="android/app/build/outputs/apk/debug/app-debug.apk"
FINAL_APK="zig-out/android/apk/Lightning-debug.apk"
if [[ -f "$OUTPUT_APK" ]]; then
    cp "$OUTPUT_APK" "$FINAL_APK"
    echo "==> Successfully packaged APK: ${ROOT_DIR}/${FINAL_APK}"
    ls -lh "$FINAL_APK"
else
    echo "Warning: APK not found at $OUTPUT_APK"
fi

if [[ "$CMD" == "run" ]]; then
    ADB="${ANDROID_HOME}/platform-tools/adb"
    if ! command -v "$ADB" >/dev/null 2>&1; then
        ADB="adb"
    fi

    echo "==> Checking for connected Android devices/emulators..."
    DEVICES=$("$ADB" devices | grep -v "List of devices" | grep "device$" || true)
    if [[ -z "$DEVICES" ]]; then
        echo "No online Android device or emulator detected via adb."
        echo "Please start an emulator (e.g. from Android Studio) or connect a device with USB debugging enabled."
        exit 0
    fi

    echo "==> Installing APK to connected device..."
    "$ADB" install -r "$FINAL_APK"

    echo "==> Launching LightningNativeActivity..."
    "$ADB" shell am start -n com.lightning.editor/.LightningNativeActivity
    echo "==> Application launched successfully!"
fi
