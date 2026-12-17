#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
stage="$build_dir/payload/Power Bridge.app"
installer="Power Bridge Installer.pkg"

mkdir -p "$stage/Contents/MacOS" dist
cp -X Info.plist "$stage/Contents/Info.plist"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
for arch in arm64 x86_64; do
    xcrun swiftc -sdk "$sdk" -target "$arch-apple-macosx14.0" \
        -module-cache-path "$build_dir/module-cache" -O \
        Sources/*.swift -o "$build_dir/MacBridge-$arch"
done
lipo -create "$build_dir/MacBridge-arm64" "$build_dir/MacBridge-x86_64" \
    -output "$stage/Contents/MacOS/MacBridge"
codesign --force --sign - "$stage"
codesign --verify --strict "$stage"

bundle_id="$(plutil -extract CFBundleIdentifier raw Info.plist)"
version="$(plutil -extract CFBundleShortVersionString raw Info.plist)"
pkgbuild --root "$build_dir/payload" --identifier "$bundle_id" --version "$version" \
    --install-location /Applications --component-plist Installer/Components.plist \
    "$build_dir/$bundle_id.pkg"
productbuild --distribution Installer/Distribution.xml --package-path "$build_dir" "$build_dir/$installer"

if [[ "${1:-}" == "--include-standalone" ]]; then
    mkdir -p "$build_dir/archive"
    ditto -c -k --keepParent "$stage" "$build_dir/archive/PowerBridge.zip"
    ditto "$stage" 'dist/Power Bridge.app'
    mv -f "$build_dir/archive/PowerBridge.zip" dist/PowerBridge.zip
fi
mv -f "$build_dir/$installer" "dist/$installer"
