#!/bin/zsh
# Builds Wingsuit as an app. Build products stay outside this project's iCloud folder.
#
#   Scripts/make-art.sh              only to regenerate the bundled artwork
#   Scripts/build-app.sh             the working copy, "Wingsuit Dev", rebuilt freely
#   Scripts/build-app.sh --install   the owner's copy, /Applications/Wingsuit.app
#
# The two are separate apps to macOS (different identifiers), so rebuilding the working copy
# never touches the owner's copy, its permissions or its settings. The owner's copy is only
# replaced when this is run with --install. Both are development builds: they never update
# themselves. Scripts/package-mac.sh makes the download.
#
# Each working copy of the project (the owner's checkout, an agent's worktree) builds and stages
# in its own folder, so two copies never build over each other. The app records which commit it
# was built from, and Settings shows it.
set -euo pipefail

ROOT="${0:A:h:h}"
OUT="${WINGSUIT_OUT:-$HOME/Library/Developer/Wingsuit}"
# The copy's folder name and a hash of its full path: readable, and different for every copy.
COPY="$(basename "$ROOT")-$(print -rn -- "$ROOT" | shasum | cut -c1-8)"
BUILD="$HOME/Library/Developer/Wingsuit/builds/$COPY"

if [[ "${1:-}" == "--install" ]]; then
  NAME="Wingsuit"; ID="com.zlichtman.wingsuit"; APP="/Applications/Wingsuit.app"
else
  NAME="Wingsuit Dev"; ID="com.zlichtman.wingsuit.dev"; APP="$OUT/Wingsuit Dev.app"
fi

[[ -f "$ROOT/Resources/wings.json" ]] || { echo "Run Scripts/make-art.sh first." >&2; exit 1; }

swift build -c release --package-path "$ROOT" --build-path "$BUILD" --product Wingsuit

# Put the app together in a staging folder, sign it there, then swap it in.
STAGING="$OUT/stage/$COPY"
STAGE="$STAGING/$NAME.app"
/bin/rm -rf "$STAGING"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources" "$STAGE/Contents/Frameworks"
command cp "$BUILD/release/Wingsuit" "$STAGE/Contents/MacOS/Wingsuit"
command cp "$ROOT/Resources/"* "$STAGE/Contents/Resources/"
"$ROOT/Scripts/stage-voice.sh" "$BUILD" "$STAGE/Contents/Resources"
ditto "$BUILD/release/Sparkle.framework" "$STAGE/Contents/Frameworks/Sparkle.framework"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$STAGE/Contents/MacOS/Wingsuit" 2>/dev/null

# The commit it is built from, and whether the copy had changes not yet committed (tracked
# files only), for Settings to show.
COMMIT="$(git -C "$ROOT" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"
UNCOMMITTED=false
if [[ -n "$(git -C "$ROOT" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then UNCOMMITTED=true; fi
PLIST="$STAGE/Contents/Info.plist"
command cp "$ROOT/Scripts/Info.plist" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $ID" -c "Set :CFBundleName $NAME" \
  -c "Set :CFBundleDisplayName $NAME" -c "Add :WingsuitDevelopmentBuild bool true" \
  -c "Add :WingsuitCommit string $COMMIT" -c "Add :WingsuitUncommitted bool $UNCOMMITTED" \
  -c "Add :WingsuitBuiltAt string $(date '+%Y-%m-%d %H:%M')" "$PLIST"

# Signed with this Mac's Apple Development identity when there is one, so macOS remembers the
# permissions it grants (seeing the screen) from one build to the next. The identity is looked up
# in the keychain at build time; nothing about it is written into the project.
IDENTITY="${WINGSUIT_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development[^"]*\)".*/\1/p' | head -1)}"
[[ -n "$IDENTITY" ]] || IDENTITY="-"
sign() {
  local output
  output=$(codesign --force --sign "$IDENTITY" "$@" 2>&1) || { echo "$output" >&2; return 1; }
}
# Sparkle's helpers first, from the inside out, then the framework, then the app.
SPARKLE="$STAGE/Contents/Frameworks/Sparkle.framework"
sign "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
sign "$SPARKLE/Versions/B/Autoupdate"
sign "$SPARKLE/Versions/B/Updater.app"
sign "$SPARKLE"
sign "$STAGE"
codesign --verify --deep --strict "$STAGE"

# Preserve the exact legacy pack once, outside the app signature. A later
# update must never reinstall a pack that the owner has removed in Settings.
LEGACY="$APP/Contents/Resources/Kokoro"
SUPPORT="$HOME/Library/Application Support/Wingsuit"
if [[ "$ID" == com.zlichtman.wingsuit && -d "$LEGACY" && ! -e "$SUPPORT/Kokoro" ]]; then
  [[ ! -L "$LEGACY" && ! -L "$SUPPORT" && ! -L "$SUPPORT/Kokoro" ]] || exit 1
  codesign --verify --deep --strict -R='identifier "com.zlichtman.wingsuit"' "$APP"
  mkdir -p -m 700 "$SUPPORT"
  PACK="$(mktemp -d "$SUPPORT/.kokoro.XXXXXXXX")"
  while read -r digest file; do
    [[ -f "$LEGACY/$file" && ! -L "$LEGACY/$file" ]] || exit 1
    mkdir -p "$PACK/${file:h}"
    command cp -X "$LEGACY/$file" "$PACK/$file"
  done < "$ROOT/Scripts/Kokoro.sha256"
  (cd "$PACK" && shasum -a 256 -c --quiet "$ROOT/Scripts/Kokoro.sha256")
  mv -n "$PACK" "$SUPPORT/Kokoro"
fi

# macOS can refuse changes to an installed app (App Management). Find out before touching any of
# it: a copy cut short leaves a broken app.
if [[ -d "$APP/Contents" ]]; then
  PROBE="$APP/Contents/.wingsuit-install"
  if ! touch "$PROBE" 2>/dev/null; then
    echo "macOS does not let this terminal change $APP. Nothing was changed. In Finder, drag $STAGE to Applications and choose Replace." >&2
    exit 1
  fi
  /bin/rm -f "$PROBE"
fi

# If that copy is running, ask it to quit (its wings fly home first), and start it again after.
RUNNING="^$APP/Contents/MacOS/Wingsuit"
WAS_RUNNING=0
if pgrep -f "$RUNNING" >/dev/null; then
  WAS_RUNNING=1
  pkill -TERM -f "$RUNNING" || true
  for _ in {1..60}; do pgrep -f "$RUNNING" >/dev/null || break; sleep 0.1; done
  # Still there after six seconds: it is stuck, so stop it outright. Nothing of the owner's is lost:
  # settings are saved as they change.
  if pgrep -f "$RUNNING" >/dev/null; then
    pkill -KILL -f "$RUNNING" || true
    sleep 0.5
  fi
fi
# Copied into the existing bundle folder, so a Dock icon kept for it stays valid.
mkdir -p "$APP"
rsync -a --delete "$STAGE/" "$APP/"
/bin/rm -rf "$STAGING"
(( WAS_RUNNING )) && open -g "$APP"
echo "$APP"
