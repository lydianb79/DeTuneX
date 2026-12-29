#!/bin/bash
# Builds De-TuneX.app (release) into ./build using SwiftPM — no Xcode project needed.
#
# Usage: bash scripts/build_app.sh [--both | --release | --dmg | --x86_64 | --arm64 | --universal]
#   (no option)   native architecture of this Mac        → build/DeTuneX.app
#   --both        two separate apps, labelled            → build/DeTuneX-arm64.app  ("De-TuneX (Apple Silicon)")
#                                                           build/DeTuneX-x86_64.app ("De-TuneX (Intel)")
#                 plus a zip of each for sharing
#   --release     like --both, but signed with your Developer ID, notarized by Apple
#                 and stapled, so they open without Gatekeeper warnings; makes a zip
#                 and a notarized disk image (.dmg) of each
#   --dmg         only the disk images, from the notarized apps already in ./build
#   --arm64       Apple Silicon only                     → build/DeTuneX-arm64.app
#   --x86_64      Intel only                             → build/DeTuneX-x86_64.app
#   --universal   one app containing both                → build/DeTuneX-universal.app
#
# --release and --dmg read two optional environment variables:
#   SIGN_IDENTITY    codesign identity        (default: "Developer ID Application")
#   NOTARY_PROFILE   notarytool keychain profile, made once with
#                    `xcrun notarytool store-credentials notary`  (default: "notary")
set -eo pipefail
cd "$(dirname "$0")/.."

MIN_MACOS="13.0"
PLIST_BUDDY=/usr/libexec/PlistBuddy
NOTARY_PROFILE="${NOTARY_PROFILE:-notary}"
RELEASE_ID="${SIGN_IDENTITY:-Developer ID Application}"
CODESIGN_ID="-"   # ad-hoc, unless --release

# build_one <swift-build-args> <app-file-name> <display-label or empty>
build_one() {
    local args="$1" name="$2" label="$3"
    echo ""
    echo "▸ Building $name (release)…"
    # shellcheck disable=SC2086
    swift build -c release $args
    # shellcheck disable=SC2086
    local bin_dir; bin_dir="$(swift build -c release $args --show-bin-path)"

    local app="build/$name.app"
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp "$bin_dir/DeTuneX" "$app/Contents/MacOS/DeTuneX"
    cp Support/Info.plist "$app/Contents/Info.plist"
    cp Support/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"

    if [ -n "$label" ]; then
        # Label what Finder, the Dock and the menu bar show.
        "$PLIST_BUDDY" -c "Set :CFBundleDisplayName De-TuneX ($label)" "$app/Contents/Info.plist"
        "$PLIST_BUDDY" -c "Set :CFBundleName De-TuneX ($label)" "$app/Contents/Info.plist"
    fi

    # Sign with the hardened runtime + audio-input entitlement so macOS shows
    # the microphone permission prompt for De-TuneX itself.
    local timestamp="--timestamp=none"
    [ "$CODESIGN_ID" = "-" ] || timestamp="--timestamp"   # notarization needs a secure timestamp
    codesign --force --options runtime "$timestamp" \
        --entitlements Support/DeTuneX.entitlements \
        --sign "$CODESIGN_ID" "$app"
    touch "$app"   # refresh Finder/Dock icon caches

    echo "✓ $app  —  architecture(s): $(lipo -archs "$app/Contents/MacOS/DeTuneX")"
}

zip_app() {
    local name="$1"
    rm -f "build/$name.zip"
    ditto -c -k --keepParent "build/$name.app" "build/$name.zip"
    echo "  zipped → build/$name.zip"
}

# notarize <file in ./build>: submits an .app or .dmg to Apple, waits for the
# verdict and staples the ticket to it. Zip or package an app only afterwards,
# so that the download contains the ticket.
notarize() {
    local file="$1" tmp upload result id status
    tmp="$(mktemp -d)"
    upload="build/$file"
    echo "▸ Notarizing $file (usually takes a few minutes)…"
    if [ "${file##*.}" = "app" ]; then   # Apple takes apps only inside an archive
        upload="$tmp/$file.zip"
        ditto -c -k --keepParent "build/$file" "$upload"
    fi
    result="$(xcrun notarytool submit "$upload" --keychain-profile "$NOTARY_PROFILE" \
        --wait --output-format plist)" || true
    rm -rf "$tmp"
    id="$(plutil -extract id raw -o - - <<<"$result" 2>/dev/null)" || id=""
    status="$(plutil -extract status raw -o - - <<<"$result" 2>/dev/null)" || status=""
    if [ "$status" != "Accepted" ]; then
        echo "✗ Notarization of $file failed (status: ${status:-none})" >&2
        echo "$result" >&2
        [ -z "$id" ] || xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
        exit 1
    fi
    xcrun stapler staple "build/$file"
    if [ "${file##*.}" = "app" ]; then
        spctl --assess --type execute --verbose "build/$file"
    else
        spctl --assess --type open --context context:primary-signature --verbose "build/$file"
    fi
    echo "✓ $file notarized (submission $id)"
}

# Apple checks files independently, so submit two at once.
notarize_both() {
    local pid1 pid2 failed=0
    notarize "$1" & pid1=$!
    notarize "$2" & pid2=$!
    wait "$pid1" || failed=1
    wait "$pid2" || failed=1
    [ "$failed" = 0 ] || { echo "✗ Stopped: notarization failed" >&2; exit 1; }
}

# make_dmg <app-file-name> <label>: a signed disk image with the app and an
# Applications shortcut. The app must already be notarized and stapled.
make_dmg() {
    local name="$1" label="$2" stage
    xcrun stapler validate -q "build/$name.app" || {
        echo "✗ build/$name.app is not notarized; run --release first" >&2; exit 1; }
    stage="$(mktemp -d)"
    ditto "build/$name.app" "$stage/$name.app"
    ln -s /Applications "$stage/Applications"
    rm -f "build/$name.dmg"
    hdiutil create -quiet -volname "De-TuneX ($label)" -srcfolder "$stage" \
        -fs HFS+ -format UDZO "build/$name.dmg"
    rm -rf "$stage"
    codesign --force --timestamp --sign "$RELEASE_ID" "build/$name.dmg"
    echo "  packaged → build/$name.dmg"
}

make_dmgs() {
    make_dmg "DeTuneX-arm64"  "Apple Silicon"
    make_dmg "DeTuneX-x86_64" "Intel"
    notarize_both "DeTuneX-arm64.dmg" "DeTuneX-x86_64.dmg"
}

ARM="--triple arm64-apple-macosx${MIN_MACOS}"
X86="--triple x86_64-apple-macosx${MIN_MACOS}"

case "${1:-}" in
    --both|--all)
        build_one "$ARM" "DeTuneX-arm64"  "Apple Silicon"; zip_app "DeTuneX-arm64"
        build_one "$X86" "DeTuneX-x86_64" "Intel";         zip_app "DeTuneX-x86_64"
        ;;
    --release)
        CODESIGN_ID="$RELEASE_ID"
        build_one "$ARM" "DeTuneX-arm64"  "Apple Silicon"
        build_one "$X86" "DeTuneX-x86_64" "Intel"
        rm -f build/DeTuneX-{arm64,x86_64}.{zip,dmg}
        notarize_both "DeTuneX-arm64.app" "DeTuneX-x86_64.app"
        zip_app "DeTuneX-arm64"; zip_app "DeTuneX-x86_64"
        make_dmgs
        ;;
    --dmg)            make_dmgs ;;
    --arm64)          build_one "$ARM" "DeTuneX-arm64"  "Apple Silicon" ;;
    --x86_64|--intel) build_one "$X86" "DeTuneX-x86_64" "Intel" ;;
    --universal)      build_one "--arch arm64 --arch x86_64" "DeTuneX-universal" "" ;;
    "")               build_one "" "DeTuneX" "" ;;
    *) echo "Unknown option: $1"
       echo "Usage: bash scripts/build_app.sh [--both | --release | --dmg | --x86_64 | --arm64 | --universal]"; exit 1 ;;
esac

echo ""
echo "Done. Apps are in ./build"
