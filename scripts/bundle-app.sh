#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT_DIR/build/Binder.app"
MACOS_DIR="$APP_DIR/Contents/MacOS"
RESOURCES_DIR="$APP_DIR/Contents/Resources"

echo "Building BinderApp and binder-mcp..."
cd "$ROOT_DIR"
VERSION=$(cat VERSION)
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Expected a numeric major.minor.patch in VERSION" >&2
    exit 1
fi

CHANNEL=Development
BUILD=1
COMMIT=""
BRANCH=""
if [[ -e .git ]] && COMMIT=$(git rev-parse --verify HEAD); then
    BUILD=$(git rev-list --count HEAD)
    BRANCH=$(git symbolic-ref --quiet --short HEAD || echo "Detached HEAD")
    # Branch names may contain XML metacharacters.
    BRANCH=$(printf '%s' "$BRANCH" | sed 's/\&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')
    if [[ -n "$(git status --porcelain)" ]]; then
        CHANNEL="Modified"
    elif git tag --points-at HEAD -l "v$VERSION" | grep -q .; then
        CHANNEL=Stable
    else
        CHANNEL=Beta
    fi
fi
BUILT_AT=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

swift build -c release --product BinderApp
swift build -c release --product binder-mcp

BIN_DIR="$(swift build -c release --show-bin-path)"

# Preserve the previous bundle if SwiftPM did not produce both executables.
for product in BinderApp binder-mcp; do
    if [[ ! -f "$BIN_DIR/$product" || ! -x "$BIN_DIR/$product" ]]; then
        echo "Missing release executable: $BIN_DIR/$product" >&2
        exit 1
    fi
done

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_DIR/BinderApp" "$MACOS_DIR/Binder"
cp "$BIN_DIR/binder-mcp" "$MACOS_DIR/binder-mcp"

cat > "$APP_DIR/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>Binder</string>
    <key>CFBundleIdentifier</key>
    <string>com.jgreeninfotech.binder</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Binder</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD</string>
    <key>BinderChannel</key>
    <string>$CHANNEL</string>
    <key>BinderCommit</key>
    <string>$COMMIT</string>
    <key>BinderBranch</key>
    <string>$BRANCH</string>
    <key>BinderBuiltAt</key>
    <string>$BUILT_AT</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSServices</key>
    <array>
        <dict>
            <key>NSMenuItem</key>
            <dict>
                <key>default</key>
                <string>Add File to Binder</string>
            </dict>
            <key>NSMessage</key>
            <string>addToBinder</string>
            <key>NSPortName</key>
            <string>Binder</string>
            <key>NSSendFileTypes</key>
            <array>
                <string>public.item</string>
            </array>
            <key>NSSendTypes</key>
            <array>
                <string>NSFilenamesPboardType</string>
                <string>public.file-url</string>
            </array>
        </dict>
        <dict>
            <key>NSMenuItem</key>
            <dict>
                <key>default</key>
                <string>Add Text to Binder</string>
            </dict>
            <key>NSMessage</key>
            <string>addToBinder</string>
            <key>NSPortName</key>
            <string>Binder</string>
            <key>NSSendTypes</key>
            <array>
                <string>NSStringPboardType</string>
                <string>public.plain-text</string>
                <string>public.utf8-plain-text</string>
            </array>
        </dict>
        <dict>
            <key>NSMenuItem</key>
            <dict>
                <key>default</key>
                <string>Add Image to Binder</string>
            </dict>
            <key>NSMessage</key>
            <string>addToBinder</string>
            <key>NSPortName</key>
            <string>Binder</string>
            <key>NSSendTypes</key>
            <array>
                <string>NSPNGPboardType</string>
                <string>NSTIFFPboardType</string>
                <string>public.image</string>
                <string>public.png</string>
                <string>public.tiff</string>
            </array>
        </dict>
    </array>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Any File</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.item</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

# Ad-hoc sign the app bundle so macOS Accessibility permissions remain stable across rebuilds.
if command -v codesign >/dev/null 2>&1; then
    codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true
fi

echo "Bundled Binder $VERSION $CHANNEL (build $BUILD, ${COMMIT:0:7}) at $APP_DIR"
echo "Run with: open \"$APP_DIR\""
