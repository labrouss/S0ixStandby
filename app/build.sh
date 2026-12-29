#!/bin/bash
# Build S0ixStandby.app and the installer package. Runs in GitHub CI on a
# macOS runner (all builds happen there).
#   app/build.sh        -> app/build/S0ixStandby.app,
#                          app/build/S0ixStandby-app-<ver>.zip, app/build/S0ixStandby-<ver>.pkg
# The package installs the app in /Applications and the scripts in
# /Library/Application Support/S0ixStandby. It does not touch the kext or the
# EFI: those stay in OpenCore, installed by hand.
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(cat ../VERSION)
GITREV=$(git describe --tags --always --dirty 2>/dev/null || echo unknown)
# A release tag's own build has no suffix; anything else names its commit.
SUFFIX=""
[ "$GITREV" = "v$VERSION" ] || SUFFIX="-$GITREV"

OUT=build
APP=$OUT/S0ixStandby.app
rm -rf "$OUT"

# Universal: Intel for the hackintoshes, arm64 so the runner can run it.
swift build -c release --arch x86_64 --arch arm64
BIN="$(swift build -c release --arch x86_64 --arch arm64 --show-bin-path)/S0ixStandbyApp"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/scripts"
cp "$BIN" "$APP/Contents/MacOS/S0ixStandbyApp"
sed "s/__VERSION__/$VERSION/g" Info.plist > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
# The scripts the app runs (s0ix-suggest.sh --json, s0ix-status.sh); they read
# ../VERSION, so it goes next to the scripts folder.
cp ../macos/*.sh ../macos/*.py "$APP/Contents/Resources/scripts/"
cp ../VERSION "$APP/Contents/Resources/VERSION"
# The Help pane reads the boot-args table from the docs (one source).
cp ../docs/BOOT-ARGS.md "$APP/Contents/Resources/BOOT-ARGS.md"
plutil -lint "$APP/Contents/Info.plist"

# App icon: every size from the 1024 px master, then the .icns.
ICONSET=$OUT/AppIcon.iconset
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
	sips -z "$s" "$s" Resources/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
	d=$((s * 2))
	sips -z "$d" "$d" Resources/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
# Menu bar glyphs (template images, @1x/@2x/@3x).
cp Resources/Menu*.png "$APP/Contents/Resources/"

# Ad-hoc signature (no Developer ID): Gatekeeper asks on first open.
codesign --force --sign - --timestamp=none "$APP/Contents/MacOS/S0ixStandbyApp"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --verbose "$APP"

(cd "$OUT" && ditto -c -k --keepParent S0ixStandby.app "S0ixStandby-app-$VERSION$SUFFIX.zip")

# Package: app + scripts. Not relocatable, so an update always lands in
# /Applications rather than wherever a copy of the app was found.
ROOT=$OUT/pkgroot
SUPPORT="$ROOT/Library/Application Support/S0ixStandby"
mkdir -p "$ROOT/Applications" "$SUPPORT/scripts"
ditto "$APP" "$ROOT/Applications/S0ixStandby.app"
cp ../macos/*.sh ../macos/*.py "$SUPPORT/scripts/"
cp ../VERSION "$SUPPORT/VERSION"
pkgbuild --analyze --root "$ROOT" "$OUT/component.plist"
plutil -replace 0.BundleIsRelocatable -bool false "$OUT/component.plist"
pkgbuild --root "$ROOT" --component-plist "$OUT/component.plist" \
	--identifier com.labrouss.S0ixStandbyApp --version "$VERSION" \
	--install-location / "$OUT/S0ixStandby-$VERSION$SUFFIX.pkg"

ls -la "$OUT"
