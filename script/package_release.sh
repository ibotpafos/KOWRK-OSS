#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

version="${1:?version required}"
build="${2:?build number required}"
tools_dir="${SPARKLE_TOOLS_DIR:?path to the Sparkle release bin directory required}"
channel='https://github.com/ibotpafos/KOWRK-Releases'
account='ru.generaldigits.kowrk.swift'

umask 077
signing_dir="$(mktemp -d)"
key="$signing_dir/key"
cleanup() {
  if [[ -f "$key" ]]; then unlink "$key"; fi
  rmdir "$signing_dir"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

"$tools_dir/generate_keys" --account "$account" -x "$key"
configured_key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' desktop/Info.plist)"
if [[ "$("$tools_dir/generate_keys" --account "$account" -p)" != "$configured_key" ]]; then
  echo 'Sparkle signing key does not match desktop/Info.plist' >&2
  exit 1
fi
umask 022

app="$(./script/build_and_run.sh --swift-release "$version" "$build" | tail -n 1)"
destination="$(dirname "$app")"
archive="$destination/KOWRK-macOS-arm64.zip"
if [[ -f "$destination/appcast.xml" ]]; then
  echo "Release metadata already exists at $destination. Use a new version." >&2
  exit 1
fi
ditto -c -k --keepParent "$app" "$archive"
"$tools_dir/generate_appcast" --ed-key-file "$key" --maximum-deltas 0 \
  --download-url-prefix "$channel/releases/download/v$version/" "$destination"
"$tools_dir/sign_update" --ed-key-file "$key" --verify "$destination/appcast.xml"

signature="$(xmllint --xpath 'string(//*[local-name()="enclosure"]/@*[local-name()="edSignature"])' "$destination/appcast.xml")"
[[ -n "$signature" ]]
"$tools_dir/sign_update" --ed-key-file "$key" --verify "$archive" "$signature"
shasum -a 256 "$archive"
bash ./script/package_installer.sh "$app"
