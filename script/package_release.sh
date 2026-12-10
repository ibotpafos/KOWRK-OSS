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
  rm -rf -- "$signing_dir"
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

feed_dir="$signing_dir/feed"
mkdir "$feed_dir"
cp "$archive" "$feed_dir/"
previous_feed="$signing_dir/previous-appcast.xml"
previous_archive="$signing_dir/previous.zip"
update_url="$channel/releases/download/v$version/"
item='/rss/channel/item'
enclosure="$item/enclosure"
delta_enclosure="$item/*[local-name()='deltas']/enclosure"

if curl -fsSL --retry 2 --max-time 30 "$channel/releases/latest/download/appcast.xml" -o "$previous_feed"; then
  "$tools_dir/sign_update" --ed-key-file "$key" --verify "$previous_feed"
  previous_build="$(xmllint --nonet --xpath "string($item[1]/*[local-name()='version'])" "$previous_feed")"
  previous_url="$(xmllint --nonet --xpath "string($enclosure/@url)" "$previous_feed")"
  previous_signature="$(xmllint --nonet --xpath "string($enclosure/@*[local-name()='edSignature'])" "$previous_feed")"
  previous_path="${previous_url#"$channel/releases/download/"}"
  if [[ "$previous_build" =~ ^[1-9][0-9]*$ && "$previous_build" -lt "$build" &&
        "$previous_path" =~ ^v[0-9]+\.[0-9]+\.[0-9]+/KOWRK-macOS-arm64\.zip$ && -n "$previous_signature" ]]; then
    if curl -fsSL --retry 2 --max-time 120 "$previous_url" -o "$previous_archive"; then
      "$tools_dir/sign_update" --ed-key-file "$key" --verify "$previous_archive" "$previous_signature"
      mv "$previous_archive" "$feed_dir/"
    else
      echo 'Previous update archive unavailable. Packaging a full update.' >&2
    fi
  else
    echo 'No eligible previous build. Packaging a full update.' >&2
  fi
else
  echo 'Previous appcast unavailable. Packaging a full update.' >&2
fi

"$tools_dir/generate_appcast" --ed-key-file "$key" --versions "$build" \
  --maximum-versions 1 --maximum-deltas 1 --download-url-prefix "$update_url" "$feed_dir"
feed="$feed_dir/appcast.xml"
"$tools_dir/sign_update" --ed-key-file "$key" --verify "$feed"

verify_asset() {
  local file="$1" xpath="$2" url signature length
  url="$(xmllint --nonet --xpath "string($xpath/@url)" "$feed")"
  signature="$(xmllint --nonet --xpath "string($xpath/@*[local-name()='edSignature'])" "$feed")"
  length="$(xmllint --nonet --xpath "string($xpath/@length)" "$feed")"
  [[ "$url" == "$update_url$(basename "$file")" && -n "$signature" && "$length" == "$(stat -f %z "$file")" ]]
  "$tools_dir/sign_update" --ed-key-file "$key" --verify "$file" "$signature"
  shasum -a 256 "$file"
}

verify_asset "$archive" "$enclosure"
delta_url="$(xmllint --nonet --xpath "string($delta_enclosure/@url)" "$feed")"
if [[ -n "$delta_url" ]]; then
  delta="${delta_url#"$update_url"}"
  [[ "$delta" =~ ^[A-Za-z0-9._-]+\.delta$ && -f "$feed_dir/$delta" ]]
  [[ "$(xmllint --nonet --xpath "string($delta_enclosure/@*[local-name()='deltaFrom'])" "$feed")" == "$previous_build" ]]
  verify_asset "$feed_dir/$delta" "$delta_enclosure"
  cp "$feed_dir/$delta" "$destination/"
fi
bash ./script/package_installer.sh "$app"
cp "$feed" "$destination/appcast.xml"
