#!/bin/zsh
set -eu
cd "${0:A:h}"
mkdir -p dist
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
OST_APP_DIR="$stage" ./build-app.sh
app="$stage/OmniStage spatial receiver.app"
codesign --verify --deep --strict "$app"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
ln -s /Applications "$stage/Applications"
image="dist/OmniStage-Mac-$version-$(uname -m).dmg"
hdiutil create -ov -volname "OmniStage $version" -srcfolder "$stage" -fs HFS+ -format UDZO "$image"
hdiutil verify "$image"
shasum -a 256 "$image"
