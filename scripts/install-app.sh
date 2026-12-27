#!/usr/bin/env bash
# Builds the app with the command line tool inside, and installs it as
# AlpineSimPool.app.
#
#   scripts/install-app.sh            # into ~/Applications
#   scripts/install-app.sh <folder>
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
target=${1:-"$HOME/Applications"}
app="$target/AlpineSimPool.app"
build=(--package-path "$root" -c release)
if [[ -n "${SCRATCH_PATH:-}" ]]; then build+=(--scratch-path "$SCRATCH_PATH"); fi

swift build "${build[@]}"
bin=$(swift build "${build[@]}" --show-bin-path)
version=$("$bin/alpinesimpool" version)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
new="$work/AlpineSimPool.app"
mkdir -p "$new/Contents/MacOS" "$new/Contents/Helpers" "$new/Contents/Resources"
cp "$bin/AlpineSimPoolApp" "$new/Contents/MacOS/AlpineSimPool"
# Not in MacOS: there it would differ from the app only in upper and lower case.
cp "$bin/alpinesimpool" "$new/Contents/Helpers/alpinesimpool"
cp -R "$bin/AlpineSimPool_AlpineSimPoolApp.bundle" "$new/Contents/Resources/"
cp "$root/scripts/AppIcon.icns" "$root/NOTICE" "$root/LICENSE" "$root/docs/agent-instructions.md" "$new/Contents/Resources/"
cat >"$new/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>AlpineSimPool</string>
  <key>CFBundleIdentifier</key><string>local.alpinesimpool.dashboard</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleName</key><string>AlpineSimPool</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${version##* }</string>
  <key>CFBundleVersion</key><string>${version##* }</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
PLIST
plutil -lint -s "$new/Contents/Info.plist"
# From the inside out: the signature of the app covers the tool.
codesign --force --sign - --identifier local.alpinesimpool.cli "$new/Contents/Helpers/alpinesimpool"
codesign --force --sign - "$new"

mkdir -p "$target"
if [[ -e "$app" ]]; then
  id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null || true)
  if [[ "$id" != local.alpinesimpool.dashboard ]]; then
    echo "$app is another app (${id:-no identifier}); it was left alone" >&2
    exit 1
  fi
fi
# Copied next to it first: the old app stays until the new one is complete.
stage=$(mktemp -d "$target/.alpinesimpool.XXXXXX")
trap 'rm -rf "$work" "$stage"' EXIT
ditto "$new" "$stage/new.app"
if [[ -e "$app" ]]; then mv "$app" "$stage/old.app"; fi
if ! mv "$stage/new.app" "$app"; then
  if [[ -e "$stage/old.app" ]]; then mv "$stage/old.app" "$app"; fi
  exit 1
fi
echo "installed $app"
