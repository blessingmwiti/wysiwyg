#!/usr/bin/env bash
#
# release.sh — build, sign, notarize and package a GitHub release artifact.
#
#   scripts/release.sh                 # build/Release/wysiwyg-<version>.dmg
#   scripts/release.sh --no-notarize   # skip notarytool (ad-hoc / offline builds)
#
# Signing identity: the first "Developer ID Application" certificate in the
# keychain, unless DEVELOPER_ID_APP is set. With no such certificate the build
# falls back to ad-hoc signing and notarization is skipped — the DMG still
# works, Gatekeeper just won't trust it.
#
# Notarization uses the notarytool keychain profile named by NOTARY_PROFILE
# (default: "wysiwyg"). Create it once with:
#
#   xcrun notarytool store-credentials wysiwyg \
#     --apple-id <your Apple ID> --team-id Y5A7RP428X \
#     --password <app-specific password>
#
# Optional env:
#   DEVELOPER_ID_APP   exact signing identity to use
#   NOTARY_PROFILE     keychain profile name (default: wysiwyg)
#   BUILD_DIR          derived data path (default: build/DerivedData)
#   SKIP_NOTARIZE=1    same as --no-notarize

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

PROJECT="wysiwyg.xcodeproj"
SCHEME="wysiwyg"
TEAM="${DEVELOPMENT_TEAM:-Y5A7RP428X}"
BUILD_DIR="${BUILD_DIR:-build/DerivedData}"
NOTARY_PROFILE="${NOTARY_PROFILE:-wysiwyg}"
ENTITLEMENTS="$ROOT/wysiwyg/wysiwyg.entitlements"

SKIP_NOTARIZE="${SKIP_NOTARIZE:-0}"
for arg in "$@"; do
  case "$arg" in
    --no-notarize) SKIP_NOTARIZE=1 ;;
    -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

say()  { printf '\n\033[1m▸ %s\033[0m\n' "$*"; }
note() { printf '  %s\n' "$*"; }
warn() { printf '\033[33m  ! %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31merror: %s\033[0m\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------- identity
IDENTITY="${DEVELOPER_ID_APP:-}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)"
fi
if [[ -z "$IDENTITY" ]]; then
  warn "no Developer ID Application certificate found — signing ad-hoc."
  warn "Gatekeeper will still warn on other Macs; notarization is skipped."
  IDENTITY="-"
  SKIP_NOTARIZE=1
fi

# ---------------------------------------------------------------------- build
say "Building $SCHEME (Release, Developer ID)"
xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
  -derivedDataPath "$BUILD_DIR" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$IDENTITY" \
  DEVELOPMENT_TEAM="$TEAM" \
  PROVISIONING_PROFILE_SPECIFIER="" \
  build | tail -3

APP="$BUILD_DIR/Build/Products/Release/wysiwyg.app"
[[ -d "$APP" ]] || die "build produced no app at $APP"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
note "wysiwyg $VERSION ($BUILD_NUMBER)"

# ----------------------------------------------------------------------- sign
say "Signing"
xattr -cr "$APP"

# Inside out: the bundled root helper first, so the app's seal covers it.
codesign --force --timestamp --options runtime --sign "$IDENTITY" \
  "$APP/Contents/Resources/fanhelper"
codesign --force --timestamp --options runtime --entitlements "$ENTITLEMENTS" \
  --sign "$IDENTITY" "$APP"

codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | sed 's/^/  /'
note "identity: $(codesign -dv --verbose=4 "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)"

# ---------------------------------------------------------------- notarize app
RELEASE_DIR="$ROOT/build/release"
mkdir -p "$RELEASE_DIR"
ZIP="$RELEASE_DIR/wysiwyg-$VERSION.zip"

notarize() {
  local path="$1"
  xcrun notarytool submit "$path" --keychain-profile "$NOTARY_PROFILE" --wait
}

if [[ "$SKIP_NOTARIZE" == "0" ]]; then
  if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    warn "no notarytool credentials in profile '$NOTARY_PROFILE' — skipping notarization"
    warn "create them with: xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id ... --team-id $TEAM --password ..."
    SKIP_NOTARIZE=1
  fi
fi

if [[ "$SKIP_NOTARIZE" == "0" ]]; then
  say "Notarizing app (this takes a few minutes)"
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  notarize "$ZIP" | sed 's/^/  /'
  xcrun stapler staple "$APP" 2>&1 | sed 's/^/  /'
  rm -f "$ZIP"
else
  note "skipping notarization"
fi

# ------------------------------------------------------------------------ dmg
say "Packaging disk image"
DMG="$RELEASE_DIR/wysiwyg-$VERSION.dmg"
DMG_SIGN_IDENTITY="$IDENTITY" "$ROOT/scripts/make-dmg.sh" "$APP" "$DMG" "wysiwyg"

if [[ "$SKIP_NOTARIZE" == "0" ]]; then
  say "Notarizing disk image"
  codesign --force --timestamp --sign "$IDENTITY" "$DMG"
  notarize "$DMG" | sed 's/^/  /'
  xcrun stapler staple "$DMG" 2>&1 | sed 's/^/  /'
  xcrun stapler validate "$DMG" 2>&1 | sed 's/^/  /'
else
  [[ "$IDENTITY" != "-" ]] && codesign --force --timestamp --sign "$IDENTITY" "$DMG"
fi

# --------------------------------------------------------------------- verify
say "Verifying"
if ! spctl -a -vvv -t exec "$APP" 2>&1 | sed 's/^/  /'; then
  warn "spctl rejected the app (expected without notarization)"
fi
spctl -a -vvv -t open --context context:primary-signature "$DMG" 2>&1 | sed 's/^/  /' || true

printf '\n'
shasum -a 256 "$DMG" | sed 's/^/  sha256  /'
note "$(du -h "$DMG" | cut -f1)  ${DMG#$ROOT/}"

cat <<EOF

  Next:
    gh release create v$VERSION ${DMG#$ROOT/} \\
      --title "v$VERSION" --generate-notes

EOF
