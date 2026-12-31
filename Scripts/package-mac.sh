#!/bin/zsh
# Package an existing SwiftPM release build as a disk image.
# Use an unsynced folder. Finder metadata from cloud storage can invalidate signing.
# out="$(mktemp -d "${TMPDIR%/}/Wingsuit-Package.XXXXXXXX")"
# WINGSUIT_BUILD=/absolute/scratch Scripts/package-mac.sh --adhoc "$out"
# WINGSUIT_BUILD=/absolute/scratch Scripts/package-mac.sh --identity "Developer ID Application: …" /absolute/empty-directory
# Set WINGSUIT_NOTARY_PROFILE to a saved notarytool profile to notarize and staple the image.
# This never installs, launches or publishes the app.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL=C
umask 022

fail() { print -ru2 -- "$*"; exit 1; }
usage() { fail "Usage: WINGSUIT_BUILD=/absolute/scratch $0 (--adhoc | --identity 'Developer ID Application: …') /absolute/empty-directory"; }

case "${1:-}" in
  --adhoc)
    (( $# == 2 )) || usage
    identity=-
    timestamp=--timestamp=none
    # Hardened library validation requires a Team ID for the embedded Sparkle framework.
    runtime=()
    ;;
  --identity)
    (( $# == 3 )) || usage
    identity=$2
    [[ "$identity" == "Developer ID Application: "?* || "$identity" =~ '^[[:xdigit:]]{40}$' ]] || usage
    timestamp=--timestamp
    runtime=(--options runtime)
    ;;
  *) usage ;;
esac

root="${0:A:h:h}"
out="${argv[-1]}"
[[ "${WINGSUIT_BUILD:-}" == /* ]] || fail "Set WINGSUIT_BUILD to an absolute SwiftPM scratch path."
release="$WINGSUIT_BUILD/release"
[[ -x "$release/Wingsuit" && -d "$release/Sparkle.framework" ]] || fail "Missing release executable or Sparkle.framework."
[[ "$out" == /* && -d "$out" && ! -L "$out" ]] || fail "Provide an existing, empty output directory by absolute path."
existing=("$out"/*(DN))
(( ${#existing} == 0 )) || fail "The output directory must be empty, including hidden files."
plutil -lint -s "$root/Scripts/Release.entitlements" "$root/Scripts/Info.plist"
version=$(plutil -extract CFBundleShortVersionString raw -expect string "$root/Scripts/Info.plist")
lipo "$release/Wingsuit" -verify_arch arm64

# A unique staging directory prevents a failed run from producing a finished-looking package.
stage=$(mktemp -d "$out/.package.XXXXXXXX")
image="$stage/image"
app="$image/Wingsuit.app"
contents="$app/Contents"
exe="$contents/MacOS/Wingsuit"
framework="$contents/Frameworks/Sparkle.framework"
plist="$contents/Info.plist"
dmg="$stage/Wingsuit-$version.dmg"
mkdir -p "$contents/MacOS" "$contents/Frameworks" "$contents/Resources"
cp -X "$release/Wingsuit" "$exe"
for item in AppIcon.icns AppIconEmpty.png wing-left.png wing-right.png wings.json wordmark.png ProviderMarks.json; do
  cp -X "$root/Resources/$item" "$contents/Resources/"
done
notices="$contents/Resources/Licenses"
mkdir -p "$notices"
"$root/Scripts/stage-voice.sh" "$WINGSUIT_BUILD" "$contents/Resources"
cp -X "$root/Resources/ProviderIcons-LICENSE.txt" "$notices/LobeIcons.txt"
cp -X "$root/LICENSE" "$notices/Wingsuit.txt"
for library in Sparkle TranscribeKit; do
  cp -X "$WINGSUIT_BUILD/checkouts/$library/LICENSE" "$notices/$library.txt"
done
cp -X "$WINGSUIT_BUILD/checkouts/TranscribeKit/NOTICE" "$notices/TranscribeKit-Notice.txt"
ditto --norsrc "$release/Sparkle.framework" "$framework"
for link in "$framework"/**/*(ND@); do
  [[ -e "$link" && "${link:A}" == "${framework:A}/"* ]] || fail "Invalid Sparkle framework symlink."
done
cp -X "$root/Scripts/Info.plist" "$plist"

# Updates.start() checks both WingsuitDevelopmentBuild and the feed/key pair. Leave the
# development template untouched.
plutil -replace WingsuitDevelopmentBuild -bool true "$plist"
plutil -replace WingsuitReleaseChannel -string "Preview" "$plist"
# This script accepts a prebuilt binary. The current checkout cannot prove its revision.
# Leave the optional revision unset rather than attributing a stale executable to HEAD.
plutil -replace SUAutomaticallyUpdate -bool false "$plist"
plutil -replace SUEnableAutomaticChecks -bool false "$plist"
for key in SUFeedURL SUPublicEDKey SUScheduledCheckInterval; do
  if plutil -type "$key" "$plist" >/dev/null 2>&1; then plutil -remove "$key" "$plist"; fi
done
plutil -lint -s "$plist"
[[ $(plutil -extract WingsuitDevelopmentBuild raw -expect bool "$plist") == true ]] || fail "Updates must remain disabled."
if plutil -type SUFeedURL "$plist" >/dev/null 2>&1; then fail "The package still has an update feed."; fi

# Only modify the staged executable. Drop debug paths and any SwiftPM build search paths.
strip -S -x "$exe"
rpaths=$(otool -l "$exe" | awk '$1 == "cmd" && $2 == "LC_RPATH" { readpath=1; next }
  readpath && $1 == "path" { sub(/^[[:space:]]*path /, ""); sub(/ \(offset [0-9]+\)$/, ""); print; readpath=0 }')
bundle_rpath='@executable_path/../Frameworks'
add_rpath=true
for entry in "${(@f)rpaths}"; do
  case "$entry" in
    "$bundle_rpath") add_rpath=false ;;
    /*) [[ "$entry" == /usr/lib/* || "$entry" == /System/Library/* ]] || install_name_tool -delete_rpath "$entry" "$exe" ;;
  esac
done
if [[ $add_rpath == true ]]; then install_name_tool -add_rpath "$bundle_rpath" "$exe"; fi
if grep -aFq -e "$root/" -e "$WINGSUIT_BUILD/" -e "$HOME/" "$exe"; then
  fail "The binary contains a local path. Rebuild with Swift file and debug prefix maps."
fi

# Sign nested code from the inside out. Keep Sparkle's sandbox entitlements on its downloader.
sign_code() {
  codesign --force --sign "$identity" "$timestamp" "${runtime[@]}" "$@"
}
sparkle="$framework/Versions/B"
sign_code "$sparkle/XPCServices/Installer.xpc"
sign_code --preserve-metadata=entitlements "$sparkle/XPCServices/Downloader.xpc"
sign_code "$sparkle/Autoupdate"
sign_code "$sparkle/Updater.app"
sign_code "$framework"
sign_code --entitlements "$root/Scripts/Release.entitlements" "$app"
codesign --verify --deep --strict "$app"
if [[ "$identity" != - ]]; then
  details=$(codesign --display --verbose=4 "$app" 2>&1)
  [[ "$details" == *'Authority=Developer ID Application: '* && "$details" == *'Timestamp='* && "$details" == *'runtime)'* ]] ||
    fail "Expected a timestamped Developer ID Application signature with hardened runtime."
fi

# The disk image contains just the app and a drag target, laid out without opening Finder.
/usr/bin/python3 -m venv "$stage/tools"
"$stage/tools/bin/python" -m pip install --quiet --disable-pip-version-check -r "$root/Scripts/installer/requirements.txt"
# One TIFF holds the picture at 1x and 2x, so it is sharp on every display.
mkdir "$stage/art"
sips -s format tiff -s dpiWidth 144 -s dpiHeight 144 "$root/assets/source/installer.png" --out "$stage/art/2x.tiff" >/dev/null
sips -z 500 720 -s format tiff -s dpiWidth 72 -s dpiHeight 72 "$root/assets/source/installer.png" --out "$stage/art/1x.tiff" >/dev/null
tiffutil -cat "$stage/art/1x.tiff" "$stage/art/2x.tiff" -out "$stage/art/background.tiff"
"$stage/tools/bin/python" -m dmgbuild -s "$root/Scripts/installer/layout.py" \
  -D "app=$app" -D "background=$stage/art/background.tiff" "Wingsuit $version" "$dmg"
hdiutil verify "$dmg"
bundle_id=$(plutil -extract CFBundleIdentifier raw "$plist")
codesign --sign "$identity" "$timestamp" --identifier "$bundle_id.dmg" "$dmg"
codesign --verify --strict "$dmg"
hdiutil verify "$dmg"

mv -n "$app" "$out/"
mv -n "$dmg" "$out/"
rm -r "$stage/tools" "$stage/art"
rmdir "$image" "$stage"
if [[ -n "${WINGSUIT_NOTARY_PROFILE:-}" ]]; then
  xcrun notarytool submit "$out/${dmg:t}" --keychain-profile "$WINGSUIT_NOTARY_PROFILE" --wait
  xcrun stapler staple "$out/${dmg:t}"
  spctl --assess --type open --context context:primary-signature --verbose "$out/${dmg:t}"
fi
print -r -- "Packaged with automatic updates off."
print -r -- "$out/Wingsuit.app" "$out/${dmg:t}"
