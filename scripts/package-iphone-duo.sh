#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if ! command -v xcodebuild >/dev/null || ! command -v xcrun >/dev/null; then
    echo "需要 macOS 和 Xcode 27.1 或更高版本。" >&2
    exit 1
fi
sdk=$(xcrun --sdk iphoneos --show-sdk-version)
if ! awk -F. '$1 > 27 || ($1 == 27 && $2 >= 1) {ok=1} END {exit !ok}' <<< "$sdk"; then
    echo "当前 iOS SDK $sdk 不支持 iPhone Duo，需要 27.1 或更高版本。" >&2
    exit 1
fi
mkdir -p artifacts
work=$(mktemp -d "$PWD/artifacts/duo.XXXXXX")
trap 'rm -rf "$work"' EXIT
xcodebuild archive -project Legado.xcodeproj -scheme Legado -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$work/Legado.xcarchive" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM= \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) LEGADO_REQUIRE_DUO'
app="$work/Legado.xcarchive/Products/Applications/Legado.app"
test -x "$app/Legado"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Info.plist")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Info.plist")
name="legado-ios-v$version-build$build-iphone-duo-unsigned.ipa"
mkdir "$work/Payload"
ditto "$app" "$work/Payload/Legado.app"
(cd "$work" && zip -qry "$name" Payload && unzip -tq "$name")
mv "$work/$name" artifacts/
(cd artifacts && shasum -a 256 "$name" | tee "$name.sha256")
