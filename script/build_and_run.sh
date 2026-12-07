#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mode="${1:---swift}"
case "$mode" in
  --swift|--swift-build-only|--swift-test|--swift-release) ;;
  *) echo "Usage: $0 [--swift|--swift-build-only|--swift-test|--swift-release VERSION BUILD]" >&2; exit 2 ;;
esac

target="$PWD/native/target"
if [[ "$mode" == --swift* ]]; then
  bundle="$PWD/dist/KOWRK Swift.app"
  signing_identity="${KOWRK_SIGN_IDENTITY:--}"
  signing_flags=(--timestamp=none --sign "$signing_identity")
  if [[ -n "${KOWRK_SIGN_KEYCHAIN:-}" ]]; then
    signing_flags+=(--keychain "$KOWRK_SIGN_KEYCHAIN")
  fi
  sign() {
    codesign --force "${signing_flags[@]}" "$@"
  }
  if [[ "$mode" == --swift-release ]]; then
    version="${2:-}"
    build="${3:-}"
    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$build" =~ ^[1-9][0-9]*$ || "$signing_identity" == - ]]; then
      echo 'Provide VERSION, a positive BUILD and KOWRK_SIGN_IDENTITY' >&2
      exit 2
    fi
    bundle="$PWD/dist/releases/$version/KOWRK.app"
  fi
  if [[ "$mode" == --swift-test ]]; then
    bundle="$PWD/dist/KOWRK Test.app"
    if pgrep -fx "$bundle/Contents/MacOS/KOWRKDesktop" >/dev/null; then
      open "$bundle"
      exit 0
    fi
  fi
  core_target="$target/swift-core"
  MACOSX_DEPLOYMENT_TARGET=15.0 cargo +1.95.0 build --locked --release --lib --no-default-features --manifest-path native/Cargo.toml --target-dir "$core_target"
  swift_bin="$(swift build --package-path desktop -c release --show-bin-path)"
  # SwiftPM doesn't track external archive contents; invalidate only the product that links Rust.
  core_hash="$(shasum -a 256 "$core_target/release/libkowrk_native.a" | cut -d ' ' -f 1)"
  stamp="$PWD/desktop/.build/kowrk-core.sha256"
  if [[ ! -f "$stamp" || "$(<"$stamp")" != "$core_hash" ]]; then
    if [[ -f "$swift_bin/KOWRKDesktop" ]]; then
      unlink "$swift_bin/KOWRKDesktop"
    fi
  fi
  swift build --package-path desktop -c release
  printf '%s\n' "$core_hash" > "$stamp"
  if [[ "$signing_identity" != - && "${KOWRK_SIGN_KEYCHAIN:-}" == "$HOME/Library/Keychains/kowrk-release.keychain-db" ]]; then
    (
      set +x
      if password="$(security find-generic-password -w -a ru.generaldigits.kowrk.swift \
        -s 'KOWRK Release Signing Keychain' "$HOME/Library/Keychains/login.keychain-db" 2>/dev/null)"; then
        security unlock-keychain -p "$password" "$KOWRK_SIGN_KEYCHAIN"
      fi
    )
  fi
  mkdir -p "$bundle/Contents/MacOS"
  install -m 755 "$swift_bin/KOWRKDesktop" "$bundle/Contents/MacOS/KOWRKDesktop"
  install -m 644 desktop/Info.plist "$bundle/Contents/Info.plist"
  mkdir -p "$bundle/Contents/Frameworks" "$bundle/Contents/Resources"
  install -m 644 desktop/Resources/KOWRK.icns "$bundle/Contents/Resources/KOWRK.icns"
  for framework in LiveKitWebRTC.framework RustLiveKitFFI.framework Sparkle.framework; do
    source_framework="$swift_bin/$framework"
    if [[ ! -d "$source_framework" ]]; then
      source_framework="$(find desktop/.build/artifacts -path "*/macos-*/$framework" -type d -print -quit)"
    fi
    destination="$bundle/Contents/Frameworks/$framework"
    ditto "$source_framework" "$destination"
    if [[ "$framework" == Sparkle.framework ]]; then
      sparkle="$destination/Versions/Current"
      sign "$sparkle/Autoupdate"
      sign "$sparkle/Updater.app"
      for service in "$sparkle"/XPCServices/*.xpc; do
        sign "$service"
      done
    fi
    sign "$destination"
  done
  ditto "$swift_bin/LiveKit_LiveKit.bundle" "$bundle/Contents/Resources/LiveKit_LiveKit.bundle"
  ditto "$PWD/desktop/Resources/CallSounds" "$bundle/Contents/Resources/CallSounds"
  if [[ "$mode" == --swift-test ]]; then
    # API requests use absolute paths. A distinct base URL scopes the test client’s outbox.
    /usr/libexec/PlistBuddy \
      -c 'Set :CFBundleIdentifier ru.generaldigits.kowrk.swift.test' \
      -c 'Set :CFBundleName KOWRK Test' \
      -c 'Add :LSEnvironment dict' \
      -c 'Add :LSEnvironment:KOWRK_API_URL string https://meet.gdmuz.com/test-client/' \
      "$bundle/Contents/Info.plist"
  fi
  if [[ "$mode" == --swift-release ]]; then
    agents="$bundle/Contents/Library/LaunchAgents"
    helper="$bundle/Contents/Helpers/KOWRK Updates.app"
    mkdir -p "$agents" "$helper/Contents/MacOS"
    install -m 644 desktop/Resources/LaunchAgents/ru.generaldigits.kowrk.updates.plist "$agents/"
    install -m 644 desktop/Resources/UpdateAgent-Info.plist "$helper/Contents/Info.plist"
    install -m 755 "$swift_bin/KOWRKUpdateAgent" "$helper/Contents/MacOS/KOWRKUpdateAgent"
    sign "$helper"
    /usr/libexec/PlistBuddy \
      -c 'Set :CFBundleName KOWRK' \
      -c "Set :CFBundleShortVersionString $version" \
      -c "Set :CFBundleVersion $build" \
      -c 'Add :SUFeedURL string https://github.com/ibotpafos/KOWRK-Releases/releases/latest/download/appcast.xml' \
      "$bundle/Contents/Info.plist"
  fi
  sign "$bundle"
  codesign --verify --deep --strict "$bundle"
  if [[ "$mode" == --swift-build-only || "$mode" == --swift-release ]]; then echo "$bundle"; else open "$bundle"; fi
  exit 0
fi
