#!/usr/bin/env bash
set -euo pipefail

app="${1:?path to signed KOWRK.app required}"
info="$app/Contents/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info")"
minimum_os="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$info")"
output="$(dirname "$app")/KOWRK-macOS-arm64.pkg"
codesign --verify --deep --strict "$app"
[[ "$(lipo -archs "$app/Contents/MacOS/KOWRKDesktop")" == arm64 ]]

staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
mkdir "$staging/root"
ditto "$app" "$staging/root/KOWRK.app"
cat > "$staging/components.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><array><dict>
    <key>RootRelativeBundlePath</key><string>KOWRK.app</string>
    <key>BundleIsRelocatable</key><false/>
    <key>BundleIsVersionChecked</key><true/>
    <key>BundleHasStrictIdentifier</key><true/>
    <key>BundleOverwriteAction</key><string>upgrade</string>
</dict></array></plist>
PLIST
cat > "$staging/requirements.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
    <key>os</key><array><string>$minimum_os</string></array>
    <key>arch</key><array><string>arm64</string></array>
</dict></plist>
PLIST

pkgbuild --root "$staging/root" --component-plist "$staging/components.plist" \
  --identifier ru.generaldigits.kowrk.swift.installer --version "$version" \
  --install-location /Applications "$staging/KOWRK.pkg"
productbuild --synthesize --product "$staging/requirements.plist" \
  --package "$staging/KOWRK.pkg" "$staging/Distribution"
productbuild --distribution "$staging/Distribution" --package-path "$staging" "$output"
