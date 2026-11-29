#!/usr/bin/env bash
set -euo pipefail

# Cross-compiles Lightning for iOS Simulator (`sim`) or physical iOS device (`device`)
# and packages a self-contained `Lightning.app` bundle with Info.plist, libSkiaSharp.framework, and assets.

MODE="${1:-sim}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

if [[ "$MODE" == "sim" ]]; then
    ZIG_TARGET="aarch64-ios-simulator"
    OUT_SUBDIR="ios-sim"
    SKIA_FW_SRC="vendor/skiasharp/lib/ios-sim/libSkiaSharp.framework"
    DT_PLATFORM="iphonesimulator"
else
    ZIG_TARGET="aarch64-ios"
    OUT_SUBDIR="ios-device"
    SKIA_FW_SRC="vendor/skiasharp/lib/ios-device/libSkiaSharp.framework"
    DT_PLATFORM="iphoneos"
fi

if [[ ! -d "$SKIA_FW_SRC" ]]; then
    echo "Fetching iOS SkiaSharp frameworks..."
    ./scripts/fetch_ios_skiasharp.sh
fi

echo "Building portable WebAssembly editor plugins..."
zig build wasm-plugins

echo "Building lightning for ${ZIG_TARGET}..."
zig build -Dtarget="${ZIG_TARGET}" --prefix "zig-out/${OUT_SUBDIR}"

APP_BUNDLE="zig-out/${OUT_SUBDIR}/Lightning.app"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Frameworks"

cp "zig-out/${OUT_SUBDIR}/bin/lightning" "$APP_BUNDLE/Lightning"
cp -R "$SKIA_FW_SRC" "$APP_BUNDLE/Frameworks/libSkiaSharp.framework"

if [[ -d "assets" ]]; then
    cp -R "assets" "$APP_BUNDLE/assets"
    if [[ -f "assets/icons/lightning_1024.png" ]]; then
        cp "assets/icons/lightning_1024.png" "$APP_BUNDLE/AppIcon60x60@2x.png"
    fi
fi

mkdir -p "$APP_BUNDLE/assets/wasm-plugins"
if compgen -G "zig-out/wasm-plugins/*.wasm" >/dev/null; then
    cp zig-out/wasm-plugins/*.wasm "$APP_BUNDLE/assets/wasm-plugins/"
fi

if [[ "${HOT_WASM:-0}" == "1" ]]; then
    echo "HOT_WASM=1: building and bundling lightning_guest.wasm..."
    zig build wasm-guest
    mkdir -p "$APP_BUNDLE/assets/wasm"
    cp "zig-out/wasm/lightning_guest.wasm" "$APP_BUNDLE/assets/wasm/lightning_guest.wasm"
fi

cat > "$APP_BUNDLE/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Lightning</string>
    <key>CFBundleExecutable</key>
    <string>Lightning</string>
    <key>CFBundleIdentifier</key>
    <string>com.lightning.editor</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Lightning</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSRequiresIPhoneOS</key>
    <true/>
    <key>MinimumOSVersion</key>
    <string>16.0</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Lightning uses your local network to hot-reload WebAssembly app and plugin modules during development.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_lightning-wasm._tcp</string>
    </array>
    <key>UIApplicationSceneManifest</key>
    <dict>
        <key>UIApplicationSupportsMultipleScenes</key>
        <false/>
        <key>UISceneConfigurations</key>
        <dict>
            <key>UIWindowSceneSessionRoleApplication</key>
            <array>
                <dict>
                    <key>UISceneConfigurationName</key>
                    <string>Default Configuration</string>
                    <key>UISceneDelegateClassName</key>
                    <string>SkoreSceneDelegate</string>
                </dict>
            </array>
        </dict>
    </dict>
    <key>UIDeviceFamily</key>
    <array>
        <integer>1</integer>
        <integer>2</integer>
    </array>
    <key>UILaunchScreen</key>
    <dict/>
    <key>UIRequiredDeviceCapabilities</key>
    <array>
        <string>arm64</string>
        <string>metal</string>
    </array>
    <key>UIRequiresFullScreen</key>
    <true/>
    <key>UIFileSharingEnabled</key>
    <true/>
    <key>LSSupportsOpeningDocumentsInPlace</key>
    <true/>
    <key>UIStatusBarHidden</key>
    <true/>
    <key>UISupportedInterfaceOrientations</key>
    <array>
        <string>UIInterfaceOrientationLandscapeLeft</string>
        <string>UIInterfaceOrientationLandscapeRight</string>
    </array>
    <key>UISupportedInterfaceOrientations~ipad</key>
    <array>
        <string>UIInterfaceOrientationPortrait</string>
        <string>UIInterfaceOrientationPortraitUpsideDown</string>
        <string>UIInterfaceOrientationLandscapeLeft</string>
        <string>UIInterfaceOrientationLandscapeRight</string>
    </array>
</dict>
</plist>
EOF

codesign --force --sign - "$APP_BUNDLE/Frameworks/libSkiaSharp.framework" >/dev/null 2>&1 || true
codesign --force --sign - --entitlements "ios/Lightning/Lightning.entitlements" "$APP_BUNDLE" >/dev/null 2>&1 || \
    codesign --force --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "Packaged iOS app bundle (${DT_PLATFORM}): ${ROOT_DIR}/${APP_BUNDLE}"
