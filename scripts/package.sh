#!/usr/bin/env bash
# Builds the application for distribution: build/dist/SpiceMac-<version>-arm64.dmg
# Usage: scripts/package.sh 1.2.3
#
# Spotlight ignores folders named .noindex: only the installed application shows up there.
# There is no Developer ID, so the signature is ad hoc and the application is not notarized.
set -euo pipefail
cd "$(dirname "$0")/.."
[ $# -eq 1 ] || { sed -n '2,3s/^# \{0,1\}//p' "$0" >&2; exit 64; }
version=$1
app=build/ReleaseData.noindex/Build/Products/Release/SpiceMac.app
dmg=build/dist/SpiceMac-$version-arm64.dmg

fail() { echo "$1" >&2; exit 1; }

# Without the base entitlements: they let any process debug the application.
rm -rf "$app"
xcodebuild -quiet -project SpiceMac.xcodeproj -scheme SpiceMac -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath build/ReleaseData.noindex \
    ARCHS=arm64 MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$(git rev-list --count HEAD)" \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO build

codesign --verify --deep --strict "$app"
entitlements=$(codesign -d --entitlements - --xml "$app" 2>/dev/null)
case $entitlements in *get-task-allow*) fail "The application can be debugged by any process." ;; esac
[ "$(lipo -archs "$app/Contents/MacOS/SpiceMac")" = arm64 ] || fail "The application is not for arm64 only."
[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$version" ] ||
    fail "The application does not have version $version."

folder=$(mktemp -d)
trap 'rm -rf "$folder"' EXIT
ditto "$app" "$folder/SpiceMac.app"
ln -s /Applications "$folder/Applications"
cp LICENSE THIRD_PARTY_NOTICES.md "$folder/"
mkdir -p build/dist
hdiutil create -quiet -volname SpiceMac -srcfolder "$folder" -fs HFS+ -format UDZO -ov "$dmg"
echo "$dmg"
