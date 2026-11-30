#!/usr/bin/env bash
#
# make-dmg.sh — wrap a built .app in a drag-to-Applications installer image.
#
#   scripts/make-dmg.sh <path/to/wysiwyg.app> <out.dmg> [volume name]
#
# The result is a compressed (UDZO) disk image with:
#   • wysiwyg.app            the app, left where the arrow starts
#   • Applications -> /Applications   the drop target
#   • a 660x420 HiDPI background, dark indigo with an arrow between the two
#   • the app icon as the mounted volume's icon
#
# Finder owns the window layout, so the first run may ask for permission to
# control Finder (System Settings > Privacy & Security > Automation). If that
# prompt is dismissed the script fails rather than shipping a flat DMG — pass
# ALLOW_PLAIN_DMG=1 to accept a plain image instead.
#
# Everything here is stdlib: hdiutil, osascript, tiffutil, SetFile.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ASSETS="$ROOT/packaging/dmg"

APP="${1:-}"
OUT_DMG="${2:-}"
VOLNAME="${3:-wysiwyg}"

WINDOW_W=660
WINDOW_H=420          # art height; Finder adds ~28pt of title bar on top
ICON_SIZE=128
ICON_Y=196

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
note() { printf '  %s\n' "$*"; }

[[ -n "$APP" && -n "$OUT_DMG" ]] || die "usage: make-dmg.sh <app> <out.dmg> [volume name]"
[[ -d "$APP" ]] || die "no such app bundle: $APP"
[[ -f "$ASSETS/background.tiff" ]] || die "missing $ASSETS/background.tiff (run packaging/dmg/make-background.py)"
command -v hdiutil >/dev/null || die "hdiutil not found"
[[ -e "/Volumes/$VOLNAME" ]] && die "/Volumes/$VOLNAME is already mounted — run 'hdiutil detach /Volumes/$VOLNAME -force' and retry"

APP_NAME="$(basename "$APP")"
OUT_DMG="$(cd "$(dirname "$OUT_DMG")" 2>/dev/null && pwd)/$(basename "$OUT_DMG")" \
  || die "output directory does not exist"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wysiwyg-dmg.XXXXXX")"
# Mount under /Volumes: Finder only exposes volumes there, and the layout
# script talks to the volume by name.
MNT="/Volumes/$VOLNAME"
RW_DMG="$WORK/wysiwyg-rw.dmg"

cleanup() {
  if [[ -d "$MNT" ]]; then
    hdiutil detach "$MNT" -force -quiet >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------- volume icon
ICNS="$WORK/volume-icon.icns"
if [[ -f "$APP/Contents/Resources/AppIcon.icns" ]]; then
  cp "$APP/Contents/Resources/AppIcon.icns" "$ICNS"
elif [[ -d "$ROOT/wysiwyg/Assets.xcassets/AppIcon.appiconset" ]]; then
  mkdir -p "$WORK/AppIcon.iconset"
  cp "$ROOT/wysiwyg/Assets.xcassets/AppIcon.appiconset/"*.png "$WORK/AppIcon.iconset/" 2>/dev/null || true
  iconutil -c icns -o "$ICNS" "$WORK/AppIcon.iconset" 2>/dev/null || true
fi

# ------------------------------------------------------------------- staging
# Everything the image needs is staged before creation: an auto-sized image
# leaves little room for post-mount writes, and Finder only has to drop its
# .DS_Store in afterwards.
STAGE="$WORK/stage"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/$APP_NAME"
ln -s /Applications "$STAGE/Applications"

mkdir -p "$STAGE/.background"
cp "$ASSETS/background.tiff" "$STAGE/.background/background.tiff"

chflags hidden "$STAGE/.background" 2>/dev/null || true

# ------------------------------------------------------------- build the image
hdiutil create -quiet -volname "$VOLNAME" -srcfolder "$STAGE" -fs HFS+ \
  -format UDRW -ov "$RW_DMG"
hdiutil attach -quiet -readwrite -noverify -noautoopen -mountpoint "$MNT" "$RW_DMG"


# ------------------------------------------------------------ Finder the layout
LAYOUT=$(cat <<APPLESCRIPT
on run argv
  set volName to item 1 of argv
  set bgPath to item 2 of argv
  set appName to item 3 of argv
  tell application "Finder"
    tell disk volName
      open
      set current view of container window to icon view
      set toolbar visible of container window to false
      set statusbar visible of container window to false
      set the bounds of container window to {200, 120, 200 + $WINDOW_W, 120 + $WINDOW_H + 28}
      set opts to the icon view options of container window
      set arrangement of opts to not arranged
      set icon size of opts to $ICON_SIZE
      set text size of opts to 13
      try
        set background picture of opts to (POSIX file bgPath)
      end try
      set position of item appName of container window to {170, $ICON_Y}
      set position of item "Applications" of container window to {490, $ICON_Y}
      try
        update without registering applications
      end try
      delay 1
      close
    end tell
  end tell
end run
APPLESCRIPT
)

layout_ok=0
for attempt in 1 2 3 4 5; do
  if osascript - "$VOLNAME" "$MNT/.background/background.tiff" "$APP_NAME" <<<"$LAYOUT" 2>"$WORK/finder.log"; then
    layout_ok=1
    break
  fi
  if [[ $attempt -eq 1 ]]; then
    note "Finder layout failed — if macOS just asked to let your terminal control"
    note "Finder, click Allow; retrying while the prompt is answered."
  else
    note "Finder layout attempt $attempt failed; retrying"
  fi
  sleep 2
done

if [[ $layout_ok -eq 0 ]]; then
  if [[ "${ALLOW_PLAIN_DMG:-0}" == "1" ]]; then
    note "Finder refused the layout; continuing with a plain image"
  else
    cat "$WORK/finder.log" >&2 || true
    die "Finder refused the layout (see above). Grant Automation access to your terminal in System Settings > Privacy & Security, or set ALLOW_PLAIN_DMG=1."
  fi
fi

# The volume icon goes on last: Finder rewrites the volume's icon while it
# saves the window layout and will drop a .VolumeIcon.icns placed before that.
if [[ -f "$ICNS" ]]; then
  cp "$ICNS" "$MNT/.VolumeIcon.icns"
  SetFile -a C "$MNT" 2>/dev/null || true
fi

sync
hdiutil detach "$MNT" -quiet || hdiutil detach "$MNT" -force -quiet

# ------------------------------------------------------- compress, sign, report
rm -f "$OUT_DMG"
hdiutil convert "$RW_DMG" -quiet -format UDZO -imagekey zlib-level=9 -o "$OUT_DMG" >/dev/null

if [[ -n "${DMG_SIGN_IDENTITY:-}" && "${DMG_SIGN_IDENTITY}" != "-" ]]; then
  codesign --force --timestamp --sign "$DMG_SIGN_IDENTITY" "$OUT_DMG"
fi

note "$(du -h "$OUT_DMG" | cut -f1)  $(basename "$OUT_DMG")"
