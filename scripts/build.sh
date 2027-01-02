#!/bin/bash
set -e

# Change to project root directory
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_DIR="$( cd "$SCRIPT_DIR/.." && pwd )"
cd "$PROJECT_DIR"

echo "========================================"
echo " Building MyDAW (Mac / Apple Silicon)   "
echo "========================================"

APP_NAME="MyDAW"
BASE_VERSION="6.2"
BUILD_VERSION="${BASE_VERSION}.$(date +%Y%m%d.%H%M)"
BUILD_DIR="$PROJECT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
CACHE_DIR="$PROJECT_DIR/.build_cache"

mkdir -p "$MACOS_DIR"
mkdir -p "$RESOURCES_DIR"
rm -rf "$CACHE_DIR"
mkdir -p "$CACHE_DIR"
mkdir -p "$PROJECT_DIR/Recordings"

# Discover Toolchain & SDK
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

if [ -f "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc" ]; then
    SWIFTC_CMD="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
else
    SWIFTC_CMD=$(which swiftc)
fi

if [ -d "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk" ]; then
    SDK_PATH="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
else
    SDK_PATH=$(xcrun --show-sdk-path --sdk macosx 2>/dev/null || echo "")
fi

echo "Developer Dir: $DEVELOPER_DIR"
echo "SDK Path: $SDK_PATH"
echo "Compiler: $SWIFTC_CMD"

# Build the isolated VST3 bridge. The AU path remains Swift/AVAudioEngine-only.
# Keep the CMake build outside Google Drive: CMakeCache.txt stores absolute
# paths, so a cache synced from another Mac (different home directory) breaks.
# One cache per checkout: a cache made for another folder makes CMake stop.
VST3_BUILD_DIR="$HOME/Library/Caches/MyDAW/vst3-build-$(printf '%s' "$PROJECT_DIR" | shasum | cut -c1-8)"
echo "Building VST3 bridge..."
cmake -S "$PROJECT_DIR/VST3Host" -B "$VST3_BUILD_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 \
    -DCMAKE_OSX_ARCHITECTURES=arm64
cmake --build "$VST3_BUILD_DIR" --target MyDAWVST3Bridge -j2
VST3_BRIDGE_LIBRARY_DIR="$VST3_BUILD_DIR"
VST3_SDK_LIBRARY_DIR="$VST3_BUILD_DIR/lib/Release"

# Build the MP3 encoder (LAME); it is installed in the bundle below.
"$SCRIPT_DIR/build-lame.sh"

# Copy sources to local cache directory to prevent Google Drive timestamp modification error during compilation
TEMP_SRC_DIR="$CACHE_DIR/Sources"
rm -rf "$TEMP_SRC_DIR"
mkdir -p "$TEMP_SRC_DIR"
cp -R Sources/* "$TEMP_SRC_DIR/"

# Gather all swift files from temp dir
SWIFT_FILES=$(find "$TEMP_SRC_DIR" -name "*.swift")

echo "Compiling Swift sources..."
"$SWIFTC_CMD" \
    -module-cache-path "$CACHE_DIR" \
    -sdk "$SDK_PATH" \
    -target arm64-apple-macosx13.0 \
    -O \
    -parse-as-library \
    $SWIFT_FILES \
    -L "$VST3_BRIDGE_LIBRARY_DIR" \
    -L "$VST3_SDK_LIBRARY_DIR" \
    -lMyDAWVST3Bridge \
    -lsdk_hosting \
    -lsdk_common \
    -lbase \
    -lpluginterfaces \
    -lc++ \
    -framework CoreFoundation \
    -framework Foundation \
    -o "$MACOS_DIR/$APP_NAME"

# The external-control relay (MCP server and mydawctl CLI), outside Sources
# because everything in Sources is compiled into the app.
echo "Compiling mydaw-mcp..."
HELPERS_DIR="$CONTENTS_DIR/Helpers"
mkdir -p "$HELPERS_DIR"
rm -rf "$CACHE_DIR/Tools"
mkdir -p "$CACHE_DIR/Tools"
cp -R Tools/mydaw-mcp "$CACHE_DIR/Tools/"
"$SWIFTC_CMD" \
    -module-cache-path "$CACHE_DIR" \
    -sdk "$SDK_PATH" \
    -target arm64-apple-macosx13.0 \
    -O \
    $(find "$CACHE_DIR/Tools/mydaw-mcp" -name "*.swift") \
    -o "$HELPERS_DIR/mydaw-mcp"

echo "Copying Info.plist and app icon..."
cp "Info.plist" "$CONTENTS_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $BUILD_VERSION" "$CONTENTS_DIR/Info.plist"
# macOS opens .mydaw files with the newest copy of MyDAW on the Mac, told by
# this number: date and time of the build, e.g. 20270102.953.
BUILD_TIME="${BUILD_VERSION##*.}"
BUILD_DATE="${BUILD_VERSION%.*}"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_DATE##*.}.$((10#$BUILD_TIME))" "$CONTENTS_DIR/Info.plist"
echo "Build version: $BUILD_VERSION"
# GUI translations (en.lproj / ja.lproj)
rm -rf "$RESOURCES_DIR"/*.lproj
cp -R Resources/*.lproj "$RESOURCES_DIR/"
if [ -f "AppIcon.icns" ]; then
    cp "AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
    echo "Installed AppIcon.icns"
else
    echo "Warning: AppIcon.icns not found in project root"
fi
# The .mydaw document icon (made by scripts/make-document-icon.swift).
if [ -f "DocumentIcon.icns" ]; then
    cp "DocumentIcon.icns" "$RESOURCES_DIR/DocumentIcon.icns"
else
    echo "Warning: DocumentIcon.icns not found in project root"
fi

# The operation manuals, which Help > MyDAW Help opens.
for lang in jp en; do
    cp "OperationManual_$lang.pdf" "$RESOURCES_DIR/OperationManual_$lang.pdf"
done

# MP3 encoder library (Contents/Frameworks) and its license.
rm -rf "$CONTENTS_DIR/Frameworks"
"$SCRIPT_DIR/build-lame.sh" "$APP_BUNDLE"

# Code signing with entitlements for audio input
echo "Signing application bundle with entitlements..."
# Google Drive attaches extended attributes that codesign rejects.
xattr -cr "$APP_BUNDLE"
codesign --force --deep --sign - --entitlements "MyDAW.entitlements" "$APP_BUNDLE"

# Register the .mydaw document type, so a double-click in the Finder opens
# the project in this build.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_BUNDLE" || true

# build/MyDAW.zip (the copy committed for GitHub) is not made here: the git
# pre-commit hook makes it on main with scripts/make-zip.sh, so everyday
# builds leave the committed zip alone.

echo "========================================"
echo " Build Succeeded!                       "
echo " App location: $APP_BUNDLE              "
echo " To run: open $APP_BUNDLE               "
echo "========================================"
