#!/bin/bash
set -e

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )/.." && pwd )"
cd "$DIR"

CONFIGURATION="${1:-debug}"
APP_BUNDLE_IDENTIFIER="${AMORA_BUNDLE_IDENTIFIER:-com.amora.app}"
APP_DISPLAY_NAME="${AMORA_DISPLAY_NAME:-AMORA}"
APP_EXECUTABLE_NAME="${AMORA_EXECUTABLE_NAME:-AMORA}"
DIAGNOSTIC_MODE="${AMORA_DIAGNOSTIC_MODE:-0}"

echo "🔨 Building AMORA ($CONFIGURATION)..."
if [ "$CONFIGURATION" = "release" ]; then
    swift build -c release
    swift build -c release --product AMORA-BrowserHost
    BINARY_PATH=".build/release/AMORA"
    BROWSER_HOST_PATH=".build/release/AMORA-BrowserHost"
else
    swift build
    swift build --product AMORA-BrowserHost
    BINARY_PATH=".build/debug/AMORA"
    BROWSER_HOST_PATH=".build/debug/AMORA-BrowserHost"
fi

APP_BUNDLE="${AMORA_APP_BUNDLE_PATH:-AMORA.app}"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "📦 Creating $APP_BUNDLE bundle..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR"
mkdir -p "$RESOURCES_DIR"

cp "$BINARY_PATH" "$MACOS_DIR/$APP_EXECUTABLE_NAME"
chmod +x "$MACOS_DIR/$APP_EXECUTABLE_NAME"
cp "$BROWSER_HOST_PATH" "$RESOURCES_DIR/AMORA-BrowserHost"
chmod +x "$RESOURCES_DIR/AMORA-BrowserHost"
cp -R "BrowserExtensions" "$RESOURCES_DIR/BrowserExtensions"

PRODUCT_CONFIGURATION="Debug"
if [ "$CONFIGURATION" = "release" ]; then PRODUCT_CONFIGURATION="Release"; fi
SWIFTPM_RESOURCES=".build/out/Products/$PRODUCT_CONFIGURATION/AMORA_AMORA.bundle"
if [ ! -d "$SWIFTPM_RESOURCES" ]; then
    echo "SwiftPM resource bundle is missing: $SWIFTPM_RESOURCES" >&2
    exit 3
fi
cp -R "$SWIFTPM_RESOURCES" "$RESOURCES_DIR/AMORA_AMORA.bundle"

FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"
mkdir -p "$FRAMEWORKS_DIR"

LLAMA_FRAMEWORK_PATH="$(find .build -name "llama.framework" | grep "macos" | head -1)"
if [ -n "$LLAMA_FRAMEWORK_PATH" ] && [ -d "$LLAMA_FRAMEWORK_PATH" ]; then
    echo "📦 Bundling llama.framework into $FRAMEWORKS_DIR..."
    cp -R "$LLAMA_FRAMEWORK_PATH" "$FRAMEWORKS_DIR/"
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$MACOS_DIR/$APP_EXECUTABLE_NAME" 2>/dev/null || true
    if [ -d ".build/index-build/arm64-apple-macosx/debug" ]; then
        ln -sf "$DIR/$LLAMA_FRAMEWORK_PATH" ".build/index-build/arm64-apple-macosx/debug/llama.framework" 2>/dev/null || true
    fi
fi

if [ "${SKIP_CHROME_NATIVE_HOST_INSTALL:-0}" != "1" ]; then
    echo "🔌 Registering Chrome native messaging host..."
    "$DIR/Scripts/install-chrome-native-host.sh" "$DIR/$RESOURCES_DIR/AMORA-BrowserHost"
fi

VERSION_FILE="$DIR/VERSION"
APP_VERSION="1.0.0"
BUILD_NUMBER="1"

if [ -f "$VERSION_FILE" ]; then
    FILE_VERSION="$(grep '^VERSION=' "$VERSION_FILE" | cut -d '=' -f2 | tr -d '[:space:]')"
    FILE_BUILD="$(grep '^BUILD=' "$VERSION_FILE" | cut -d '=' -f2 | tr -d '[:space:]')"
    if [ -n "$FILE_VERSION" ]; then
        APP_VERSION="$FILE_VERSION"
    fi
    if [ -n "$FILE_BUILD" ]; then
        BUILD_NUMBER="$FILE_BUILD"
    fi
    cp "$VERSION_FILE" "$RESOURCES_DIR/VERSION"
fi

echo "🏷️  Packaging AMORA v$APP_VERSION (Build $BUILD_NUMBER)..."

cat <<EOF > "$CONTENTS_DIR/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>$APP_EXECUTABLE_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$APP_BUNDLE_IDENTIFIER</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_DISPLAY_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_DISPLAY_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$APP_VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    $(if [ "$DIAGNOSTIC_MODE" = "1" ]; then echo '<false/>'; else echo '<true/>'; fi)
    <key>AMORAExperimentalDiagnosticMode</key>
    $(if [ "$DIAGNOSTIC_MODE" = "1" ]; then echo '<true/>'; else echo '<false/>'; fi)
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrefersDisplaySafeAreaCompatibilityMode</key>
    <false/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>AMORA uses Apple Events to control playback in Apple Music and Spotify.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>AMORA requires microphone access to listen to your voice commands.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>AMORA uses speech recognition to convert your voice commands into actions and messages.</string>
</dict>
</plist>
EOF
printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

DEVELOPER_ID="${DEVELOPER_ID:-}"
if [ -n "$DEVELOPER_ID" ] && [ "$DEVELOPER_ID" != "-" ]; then
    echo "🔏 Code signing with Developer ID: $DEVELOPER_ID..."
    SIGN_FLAGS=(--force --timestamp --options runtime --sign "$DEVELOPER_ID")
else
    echo "🔏 Ad-hoc code signing $APP_BUNDLE with a stable bundle-identifier requirement..."
    SIGN_FLAGS=(--force --sign "-" --requirements "=designated => identifier \"$APP_BUNDLE_IDENTIFIER\"")
fi

ENTITLEMENTS="${ENTITLEMENTS:-}"
APP_SIGN_FLAGS=("${SIGN_FLAGS[@]}")
if [ -n "$ENTITLEMENTS" ] && [ -f "$ENTITLEMENTS" ]; then
    echo "📄 Applying entitlements: $ENTITLEMENTS..."
    APP_SIGN_FLAGS+=(--entitlements "$ENTITLEMENTS")
fi

# Sign nested components inside-out before signing the main bundle
if [ -d "$FRAMEWORKS_DIR/llama.framework" ]; then
    echo "  Signing $FRAMEWORKS_DIR/llama.framework..."
    if [ -z "$DEVELOPER_ID" ] || [ "$DEVELOPER_ID" = "-" ]; then
        FRAMEWORK_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$FRAMEWORKS_DIR/llama.framework/Resources/Info.plist")"
        codesign --force --sign "-" --requirements "=designated => identifier \"$FRAMEWORK_ID\"" "$FRAMEWORKS_DIR/llama.framework"
    else
        codesign "${SIGN_FLAGS[@]}" "$FRAMEWORKS_DIR/llama.framework"
    fi
fi

if [ -d "$RESOURCES_DIR/AMORA_AMORA.bundle" ]; then
    echo "  Signing SwiftPM resources bundle..."
    if [ -z "$DEVELOPER_ID" ] || [ "$DEVELOPER_ID" = "-" ]; then
        RESOURCE_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$RESOURCES_DIR/AMORA_AMORA.bundle/Contents/Info.plist")"
        codesign --force --sign "-" --requirements "=designated => identifier \"$RESOURCE_BUNDLE_ID\"" "$RESOURCES_DIR/AMORA_AMORA.bundle"
    else
        codesign "${SIGN_FLAGS[@]}" "$RESOURCES_DIR/AMORA_AMORA.bundle"
    fi
fi

if [ -f "$RESOURCES_DIR/AMORA-BrowserHost" ]; then
    echo "  Signing $RESOURCES_DIR/AMORA-BrowserHost..."
    codesign "${SIGN_FLAGS[@]}" "$RESOURCES_DIR/AMORA-BrowserHost"
fi

echo "  Signing $APP_BUNDLE..."
codesign "${APP_SIGN_FLAGS[@]}" "$APP_BUNDLE"

echo "🔍 Validating bundle signature..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

echo "✅ AMORA.app built successfully at $DIR/$APP_BUNDLE"

if [ -d "/Applications" ]; then
    echo "📲 Installing to /Applications/AMORA.app..."
    rm -rf "/Applications/AMORA.app"
    cp -R "$APP_BUNDLE" "/Applications/AMORA.app"
    echo "✅ Installed to /Applications/AMORA.app"
fi

mkdir -p "$DIR/build"
rm -rf "$DIR/build/AMORA.app"
cp -R "$APP_BUNDLE" "$DIR/build/AMORA.app"
echo "📦 Copied to $DIR/build/AMORA.app"
