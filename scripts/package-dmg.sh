#!/bin/bash
# Keep the Xcode-exported app and its stapled ticket intact.
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/dist/QuotaBar for AI.app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
file="QuotaBar-for-AI-$version.dmg"
work=$(mktemp -d "$PWD/dist/dmg.XXXXXX")
mount="$work/mount"
cleanup() {
  if mount | grep -Fq " on $mount ("; then hdiutil detach "$mount" || return; fi
  rm -rf "$work"
}
trap cleanup EXIT

verify_app() {
  local bundle="$1"
  test "$(plutil -extract CFBundleIdentifier raw "$bundle/Contents/Info.plist")" = com.srizon.quotabar
  test "$(plutil -extract CFBundleShortVersionString raw "$bundle/Contents/Info.plist")" = "$version"
  local archs
  archs=$(lipo -archs "$bundle/Contents/MacOS/AIMonitor")
  [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]]
  codesign --verify --all-architectures --deep --strict "$bundle"
  codesign -dvv "$bundle" 2>&1 | grep -Fx 'TeamIdentifier=8TWJM99T9H'
  xcrun stapler validate "$bundle"
  spctl --assess --type execute -vv "$bundle"
}

verify_app "$app"
dmg="$work/$file"
uvx dmgbuild@2.0.0 -D "app=$app" -s scripts/dmg.py "QuotaBar for AI" "$dmg"
xcrun codesign --timestamp --sign "${DMG_SIGNING_IDENTITY:-Developer ID Application: Md Afzal Hossain (8TWJM99T9H)}" "$dmg"
codesign --verify --strict "$dmg"
signature=$(codesign -dvv "$dmg" 2>&1)
[[ "$signature" == *"Authority=Developer ID Application:"* && "$signature" == *"TeamIdentifier=8TWJM99T9H"* ]]
xcrun notarytool submit "$dmg" --keychain-profile "${NOTARY_PROFILE:-vBoard-Notary}" --wait
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
codesign --verify --strict "$dmg"
spctl --assess --type open --context context:primary-signature -vv "$dmg"
hdiutil verify "$dmg"
mkdir "$mount"
hdiutil attach -nobrowse -readonly -mountpoint "$mount" "$dmg"
test "$(readlink "$mount/Applications")" = /Applications
verify_app "$mount/QuotaBar for AI.app"
hdiutil detach "$mount"
mv "$dmg" dist/
(cd dist && shasum -a 256 "$file" > "$file.sha256")
