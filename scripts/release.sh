#!/bin/zsh
# Release build of Clot shipped outside the App Store: a Developer ID signature with the hardened runtime,
# a notarized, stapled app inside a notarized, stapled DMG, its checksum and a manifest in .build/release.XXXXXX.
# Fails closed: it exits non-zero unless Apple accepts both submissions and Gatekeeper accepts the app and the DMG.
# Needs one "Developer ID Application" identity in the Keychain (DEVELOPER_ID picks one when there are several)
# and a notarytool keychain profile (NOTARY_PROFILE, default "notary").
# usage: scripts/release.sh [--dry-run]   --dry-run builds, signs and checks, and sends nothing to Apple
set -euo pipefail
umask 022
cd "$(dirname "$0")/.."

# --- project config ---
NAME=Clot
INPUTS=(audio.blood main.blood take.blood text.blood local.c mac.m show.m speech.swift icon.png Info.plist entitlements.plist package.blood sounds build.sh scripts)
ENTITLEMENTS=entitlements.plist
NEEDS=(com.apple.security.device.audio-input)
build() {
    BLOOD_TOOLCHAIN="${BLOOD_TOOLCHAIN:-0.0.22}" CLOT_SIGN="$DEVELOPER_ID" ./build.sh
    ditto build/Clot.app "$1"
}
# ---

PROFILE="${NOTARY_PROFILE:-notary}"
fail() { print -u2 -- "release: $1"; exit 1 }
DRY=0
if (( $# )); then
    [[ $# == 1 && "$1" == --dry-run ]] || fail "usage: scripts/release.sh [--dry-run]"
    DRY=1
fi

if [[ -z "${DEVELOPER_ID:-}" ]]; then
    IDS=("${(@f)$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)"$/\1/p' | sort -u)}")
    (( ${#IDS} == 1 )) && [[ -n "${IDS[1]}" ]] || fail "set DEVELOPER_ID: expected one Developer ID Application identity in the Keychain"
    DEVELOPER_ID="${IDS[1]}"
fi
TEAM="${${DEVELOPER_ID##*\(}%\)}"
if (( ! DRY )); then
    git diff --quiet HEAD -- || fail "commit the tracked changes first: a release is built from a commit"
    [[ -z "$(git status --porcelain -- $INPUTS)" ]] || fail "commit or remove the untracked build inputs first"
    CHECK="$(xcrun notarytool history --keychain-profile "$PROFILE" 2>&1)" || {
        print -u2 -r -- "$CHECK"
        fail "notarytool can't use the profile $PROFILE (its words are above); save one with: xcrun notarytool store-credentials $PROFILE"
    }
fi

mkdir -p .build
OUT="$(mktemp -d "$PWD/.build/release.XXXXXX")"
APP="$OUT/$NAME.app"
build "$APP"
PLIST="$APP/Contents/Info.plist"
EXEC="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$PLIST")"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
MINOS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST")" || fail "Info.plist has no LSMinimumSystemVersion"
SDK="$(xcrun --show-sdk-version)"

# Stamp the main executable's build version to match Info.plist's LSMinimumSystemVersion and active SDK.
vtool -set-build-version macos "$MINOS" "$SDK" -replace -output "$APP/Contents/MacOS/$EXEC" "$APP/Contents/MacOS/$EXEC"

STAMP="$(vtool -show-build "$APP/Contents/MacOS/$EXEC")"
print -r -- "$STAMP" | awk -v sdk="$SDK" -v minos="$MINOS" '
    $1 == "sdk" { n++; if ($2 != sdk) bad = 1 }
    $1 == "minos" && $2 != minos { bad = 1 }
    END { exit bad || !n }' \
    || fail "the app's binary should name minos $MINOS (LSMinimumSystemVersion) and sdk $SDK, and has: $(print -r -- "$STAMP" | awk '$1 == "minos" || $1 == "sdk" { printf "%s %s; ", $1, $2 }')"

# A bundled library built for a newer macOS than the app names would stop the app from opening on the older one.
autoload -Uz is-at-least
for f in "$APP"/Contents/**/*(.ND); do
    [[ "$(file -b "$f")" == Mach-O* ]] || continue
    for v in $(vtool -show-build "$f" | awk '$1 == "minos" { print $2 }'); do
        is-at-least "$v" "$MINOS" || fail "$f needs macOS $v, and the app says $MINOS"
    done
done

# Nested code first, deepest first, without --deep; then the app with its own entitlements.
for f in "$APP"/Contents/**/*(NDod); do
    [[ -h "$f" || "$f" == "$APP/Contents/MacOS/$EXEC" ]] && continue
    if [[ -d "$f" && "$f" == *.(framework|app|appex|xpc|bundle) ]] || [[ -f "$f" && "$(file -b "$f")" == Mach-O* ]]; then
        codesign -f -s "$DEVELOPER_ID" --options runtime --timestamp --preserve-metadata=entitlements "$f"
    fi
done
ENT=(); [[ -n "$ENTITLEMENTS" ]] && ENT=(--entitlements "$ENTITLEMENTS")
codesign -f -s "$DEVELOPER_ID" --options runtime --timestamp $ENT "$APP"
chmod -R a+rX "$APP"
readable() { [[ -z "$(find "$APP" ! -type l ! -perm -o+r)" ]] || fail "files in the app other accounts can't read: $(find "$APP" ! -type l ! -perm -o+r)" }
readable

codesign --verify --deep --strict --verbose=2 "$APP"
for f in "$APP" "$APP"/Contents/**/*(.ND); do
    [[ "$f" == "$APP" || "$(file -b "$f")" == Mach-O* ]] || continue
    INFO="$(codesign -dv "$f" 2>&1)"
    FLAGS="$(print -r -- "$INFO" | grep '^CodeDirectory')"
    [[ "$FLAGS" == *runtime* && "$INFO" == *"TeamIdentifier=$TEAM"* && "$INFO" == *Timestamp=* ]] \
        || fail "$f: signature lacks the hardened runtime, Team ID $TEAM or a secure timestamp"
    [[ "$(codesign -d --entitlements - --xml "$f" 2>/dev/null)" != *get-task-allow* ]] || fail "$f: has the debug entitlement get-task-allow"
done
APP_ENT="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)"
[[ "$APP_ENT" != *disable-library-validation* ]] || fail "the app disables library validation"
for e in $NEEDS; do [[ "$APP_ENT" == *"<key>$e</key>"* ]] || fail "the app's signature lacks $e"; done
if (( DRY )); then
    print -r -- "dry run: $APP $VERSION ($BUILD) is signed and checked; nothing was sent to Apple"
    exit 0
fi

NOTARY=()
notarize() {
    local name="${1:t}" id notary_status
    xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait --output-format json > "$OUT/$name.notary.json" || true
    id="$(plutil -extract id raw "$OUT/$name.notary.json")" || fail "no submission id; see $OUT/$name.notary.json"
    notary_status="$(plutil -extract status raw "$OUT/$name.notary.json")"
    xcrun notarytool log "$id" --keychain-profile "$PROFILE" "$OUT/$name.notary-log.json" || true
    print -r -- "notarization of $name: $notary_status ($id)"
    [[ "$notary_status" == Accepted ]] || fail "notarization of $name: $notary_status; the reasons are in $OUT/$name.notary-log.json"
    NOTARY+=("$name $id")
}
gatekeeper() {
    local verdict
    verdict="$(spctl --assess -vvv "$@" 2>&1)" || fail "Gatekeeper rejected: $verdict"
    print -r -- "$verdict"
    [[ "$verdict" == *"source=Notarized Developer ID"* ]] || fail "not accepted as notarized: $verdict"
}

ditto -c -k --keepParent "$APP" "$OUT/$NAME.zip"
notarize "$OUT/$NAME.zip"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
readable
gatekeeper --type execute "$APP"

DMG="$OUT/$NAME-$VERSION.dmg"
mkdir "$OUT/dmg"
ditto "$APP" "$OUT/dmg/$NAME.app"
ln -s /Applications "$OUT/dmg/Applications"
hdiutil create -volname "$NAME $VERSION" -srcfolder "$OUT/dmg" -format UDZO -o "$DMG"
codesign -s "$DEVELOPER_ID" --timestamp "$DMG"
notarize "$DMG"
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
gatekeeper --type open --context context:primary-signature "$DMG"

(cd "$OUT" && shasum -a 256 "${DMG:t}" > "${DMG:t}.sha256")
TOOLS="$(xcodebuild -version 2>/dev/null | tr '\n' ' ' || clang --version | awk 'NR == 1')"
{
    print -r -- "version: $VERSION ($BUILD)"
    print -r -- "commit: $(git rev-parse HEAD)"
    print -r -- "sha256: $(cut -d' ' -f1 "$DMG.sha256")  ${DMG:t}"
    print -r -- "minimum macOS: $MINOS, SDK $SDK"
    print -r -- "architectures: $(lipo -archs "$APP/Contents/MacOS/$EXEC")"
    print -r -- "identity: $DEVELOPER_ID"
    print -r -- "notary: ${(j:, :)NOTARY}"
    print -r -- "built on: macOS $(sw_vers -productVersion), $TOOLS"
} > "$OUT/manifest.txt"
cat "$OUT/manifest.txt"
print -r -- "Verified release: $DMG"
