#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/load-env.sh

# Keep the same Keychain identity across rebuilds. Preserve Developer ID for
# release builders and use Apple Development on Macs without a distribution key.
identity="${CODESIGN_IDENTITY:-}"
timestamp=--timestamp
if [[ -z "$identity" ]]; then
  identities="$(security find-identity -v -p codesigning)"
  for kind in "Developer ID Application" "Apple Development"; do
    identity="$(awk -v kind="$kind" 'index($0, "\"" kind ": ") {print $2}' <<< "$identities")"
    if [[ "$identity" == *$'\n'* ]]; then
      echo "Multiple $kind certificates found. Set CODESIGN_IDENTITY to the desired certificate SHA-1." >&2
      exit 1
    fi
    if [[ -n "$identity" ]]; then
      if [[ "$kind" == "Apple Development" ]]; then
        timestamp=--timestamp=none
      fi
      echo "Signing with $kind"
      break
    fi
  done
  if [[ -z "$identity" ]]; then
    echo "No Developer ID Application or Apple Development identity found. Create an Apple Development certificate in Xcode for persistent Keychain access." >&2
    exit 1
  fi
fi

read -r -a architectures <<< "${AI_MONITOR_ARCHS:-arm64 x86_64}"
export MACOSX_DEPLOYMENT_TARGET=14.0
binaries=()
for arch in "${architectures[@]}"; do
  swift build -c release --arch "$arch"
  binary_dir="$(swift build -c release --arch "$arch" --show-bin-path)"
  staged="$PWD/.build/AIMonitor-$arch"
  cp "$binary_dir/AIMonitor" "$staged"
  binaries+=("$staged")
done
app_path="$PWD/dist/QuotaBar for AI.app"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
# Package the same artwork used by the App Store build for Finder and Launchpad.
iconset="$PWD/.build/QuotaBar.iconset"
mkdir -p "$iconset"
cp AppStore/Assets.xcassets/AppIcon.appiconset/*.png "$iconset/"
iconutil -c icns "$iconset" -o "$app_path/Contents/Resources/AppIcon.icns"
if [[ ${#binaries[@]} -eq 1 ]]; then
  cp "${binaries[0]}" "$app_path/Contents/MacOS/AIMonitor"
else
  lipo -create "${binaries[@]}" -output "$app_path/Contents/MacOS/AIMonitor"
fi
cat > "$app_path/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>AIMonitor</string>
<key>CFBundleIdentifier</key><string>com.srizon.quotabar</string>
<key>CFBundleName</key><string>QuotaBar for AI</string>
<key>CFBundleDisplayName</key><string>QuotaBar for AI</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleVersion</key><string>28</string>
<key>CFBundleShortVersionString</key><string>0.1.27</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
if [[ -n "${ANTIGRAVITY_CLIENT_SECRET:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Add :QBAntigravityClientSecret string $ANTIGRAVITY_CLIENT_SECRET" "$app_path/Contents/Info.plist"
else
  echo "ANTIGRAVITY_CLIENT_SECRET is not set; building without Antigravity." >&2
fi
if [[ "$identity" == "-" ]]; then
  echo "Warning: ad-hoc signing can repeat Keychain prompts after each rebuild." >&2
  codesign --force --sign - "$app_path"
else
  codesign --force --options runtime "$timestamp" --sign "$identity" "$app_path"
fi
codesign --verify --deep --strict "$app_path"
lipo -info "$app_path/Contents/MacOS/AIMonitor"
printf 'Built %s\n' "$app_path"
