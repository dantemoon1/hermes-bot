#!/bin/sh
# Builds "Hermie.app" into build/.
#
#   Tools/make-app.sh                     signed for this Mac only (ad hoc), updates off
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" Tools/make-app.sh
#                                         signed to give to other people
#   NOTARY_PROFILE=name                   with a Developer ID: also has Apple notarise
#                                         it, so it opens on other Macs without a warning,
#                                         and makes build/Hermie.dmg to hand out.
#                                         Make the profile once with
#                                         `xcrun notarytool store-credentials name`.
#   VERSION=1.2.3 BUILD=42                the version shown, and a build number that only
#                                         ever goes up from one release to the next.
#                                         Sparkle compares BUILD. Required with a
#                                         SIGN_IDENTITY; otherwise commits on this branch.
#   SPARKLE_PUBLIC_ED_KEY=...             the public half of the EdDSA key that signs
#                                         updates (`generate_keys -p`). Turns updates on;
#                                         required with a SIGN_IDENTITY.
#   SPARKLE_FEED_URL=https://...          where the app looks for updates (default: the
#                                         appcast.xml of the latest GitHub release)
#   PROVISIONING_PROFILE=path             a provisioning profile for this app's id, with
#                                         Keychain sharing: for a Developer ID, a Developer
#                                         ID one. It lets the app keep the gateway in the
#                                         person's iCloud Keychain, so their other devices
#                                         connect by themselves. Required with a
#                                         SIGN_IDENTITY; "none" makes a copy without it.
#   ARCHS="arm64"                         one architecture only (default: both)
#
# Needs Xcode 26 or later, whose actool compiles the app's icon.
set -eu
cd "$(dirname "$0")/.."

# The bundle is named Hermie.app (preserving existing machine identifiers such as
# BUNDLE_ID and CFBundleExecutable so Keychain, TCC permissions, and iCloud sync keep working).
NAME="Hermie"
SHOWN="Hermie"
BUNDLE_ID="${BUNDLE_ID:-com.dantemoon1.hermes-bot}"
VERSION="${VERSION:-0.2.0}"
IDENTITY="${SIGN_IDENTITY:--}"
ARCHS="${ARCHS:-arm64 x86_64}"
KEY="${SPARKLE_PUBLIC_ED_KEY:-}"
FEED="${SPARKLE_FEED_URL:-https://github.com/dantemoon1/hermes-bot/releases/latest/download/appcast.xml}"

fail() { echo "$1" >&2; exit 1; }
# Whether all of a value, one line, matches: grep alone passes a value whose first line does.
whole() { case "$2" in *"
"*) return 1 ;; esac; printf '%s' "$2" | grep -Eq "$1"; }

if [ -n "${NOTARY_PROFILE:-}" ] && [ "$IDENTITY" = "-" ]; then
    fail "NOTARY_PROFILE needs SIGN_IDENTITY set to a Developer ID Application identity."
fi
whole '^[A-Za-z0-9.-]+$' "$BUNDLE_ID" || fail "BUNDLE_ID must be letters, digits, dots and dashes."

# A build for other people needs a build number chosen for it: the commit count is
# different in every clone and repository, and Sparkle installs only a higher one.
if [ "$IDENTITY" != "-" ] && [ -z "${BUILD:-}" ]; then
    fail "SIGN_IDENTITY needs BUILD set: a whole number higher than the last release's."
fi
BUILD="${BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
whole '^[1-9][0-9]{0,8}$' "$BUILD" || fail "BUILD must be a whole number from 1, not \"$BUILD\"."
whole '^[0-9]{1,6}(\.[0-9]{1,6}){0,3}$' "$VERSION" || fail "VERSION must be numbers with dots between, such as 1.2.3."

# Without the key a copy for other people could never be updated, so it is refused.
if [ "$IDENTITY" != "-" ] && [ -z "$KEY" ]; then
    fail "SIGN_IDENTITY needs SPARKLE_PUBLIC_ED_KEY, the public EdDSA key for updates (generate_keys -p)."
fi
UPDATES=""
if [ -n "$KEY" ]; then
    case "$KEY" in *[!A-Za-z0-9+/=]*) fail "SPARKLE_PUBLIC_ED_KEY is not base64." ;; esac
    [ "$(printf '%s' "$KEY" | base64 -D 2>/dev/null | wc -c | tr -d ' ')" = 32 ] \
        || fail "SPARKLE_PUBLIC_ED_KEY is not a 32-byte EdDSA public key."
    # https only, and nothing that could end the plist's string.
    whole '^https://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._~/%+=,;:@-]*$' "$FEED" \
        || fail "SPARKLE_FEED_URL must be a plain https address."
    # The archive's signature is checked before it is unpacked, the feed itself must be
    # signed, always (Sparkle otherwise stops insisting after 20 days of feeds that fail
    # to check), and the app looks once a day (Sparkle's default) without asking first.
    UPDATES="
    <key>SUFeedURL</key><string>$FEED</string>
    <key>SUPublicEDKey</key><string>$KEY</string>
    <key>SUVerifyUpdateBeforeExtraction</key><true/>
    <key>SURequireSignedFeed</key><true/>
    <key>SUSignedFeedFailureExpirationInterval</key><integer>0</integer>
    <key>SUEnableAutomaticChecks</key><true/>"
fi

# What lets the app share the gateway with the person's other devices: the Keychain group it
# and the iPhone app both name (iOS/project.yml). macOS gives an app a Keychain group only
# where a provisioning profile inside the app allows it, and kills at launch one that claims
# a group without, so everything about the profile is looked at before anything is built.
PROFILE="${PROVISIONING_PROFILE:-}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SYNCING=""
if [ "$IDENTITY" != "-" ] && [ -z "$PROFILE" ]; then
    fail "SIGN_IDENTITY needs PROVISIONING_PROFILE, so the app can use iCloud Keychain (or PROVISIONING_PROFILE=none for a copy that can't)."
fi
if [ "$PROFILE" = none ]; then PROFILE=""; fi
if [ -n "$PROFILE" ]; then
    [ "$IDENTITY" != "-" ] || fail "PROVISIONING_PROFILE needs SIGN_IDENTITY: macOS won't open an ad hoc copy that has one."
    [ -f "$PROFILE" ] || fail "No provisioning profile at $PROFILE."
    security cms -D -i "$PROFILE" -o "$WORK/profile.plist" 2>/dev/null && plutil -lint -s "$WORK/profile.plist" >/dev/null 2>&1 \
        || fail "PROVISIONING_PROFILE is not a provisioning profile."
    of() { /usr/libexec/PlistBuddy -c "Print :$1" "$WORK/profile.plist" 2>/dev/null || true; }
    case "$IDENTITY" in "Developer ID"*)
        [ "$(of ProvisionsAllDevices)" = true ] || fail "PROVISIONING_PROFILE is not a Developer ID one: other people's Macs would not open the app." ;;
    esac
    # Once it has run out macOS no longer opens the app, so never one that is about to.
    ENDS="$(plutil -extract ExpirationDate raw "$WORK/profile.plist" 2>/dev/null || true)"
    [ -n "$ENDS" ] && [ "$(printf '%s\n%s\n' "$ENDS" "$(date -u -v+30d +%Y-%m-%dT%H:%M:%SZ)" | sort | head -1)" != "$ENDS" ] \
        || fail "PROVISIONING_PROFILE has run out, or is about to ($ENDS)."
    APP_ID="$(of Entitlements:com.apple.application-identifier)"
    PREFIX="${APP_ID%%.*}"
    whole '^[A-Z0-9]{10}$' "$PREFIX" && { [ "$APP_ID" = "$PREFIX.$BUNDLE_ID" ] || [ "$APP_ID" = "$PREFIX.*" ]; } \
        || fail "PROVISIONING_PROFILE is for another app ($APP_ID), not $BUNDLE_ID."
    GROUP="$PREFIX.com.dantemoon1.hermes-bot.gateway"
    of Entitlements:keychain-access-groups | sed 's/^ *//' | grep -Fxq -e "$PREFIX.*" -e "$GROUP" \
        || fail "PROVISIONING_PROFILE doesn't allow the Keychain group $GROUP: turn on Keychain Sharing for the app's id and make it again."
    TEAM="$(of Entitlements:com.apple.developer.team-identifier)"
    whole '^[A-Z0-9]{10}$' "$TEAM" || fail "PROVISIONING_PROFILE names no team."
    # The app's own group first, so nothing it keeps lands in the shared one unless it says so.
    cat > "$WORK/entitlements.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.automation.apple-events</key><true/><key>com.apple.security.personal-information.calendars</key><true/><key>com.apple.security.personal-information.reminders</key><true/><key>com.apple.security.personal-information.addressbook</key><true/>
    <key>com.apple.application-identifier</key><string>$PREFIX.$BUNDLE_ID</string>
    <key>com.apple.developer.team-identifier</key><string>$TEAM</string>
    <key>keychain-access-groups</key>
    <array>
        <string>$PREFIX.$BUNDLE_ID</string>
        <string>$GROUP</string>
    </array>
</dict>
</plist>
PLIST
    SYNCING="
    <!-- The Keychain group shared with the iPhone app, through iCloud. Not there in a copy
         whose signature could not use it. -->
    <key>GatewayKeychainGroup</key><string>$GROUP</string>"
fi

# The icon in today's macOS styles (light, dark, tinted) is an Icon Composer document that
# Xcode's actool compiles; one from before Xcode 26 doesn't know the format. Without it the
# app would have the light icon only, so it is refused rather than made.
ACTOOL="$(xcrun --find actool 2>/dev/null || true)"
[ -n "$ACTOOL" ] || fail "No actool: the app's icon needs Xcode 26 or later (xcode-select -s /Applications/Xcode.app)."
"$ACTOOL" --version >"$WORK/actool-version.plist" 2>/dev/null || true
ACTOOL_VERSION="$(/usr/libexec/PlistBuddy -c "Print :com.apple.actool.version:short-bundle-version" "$WORK/actool-version.plist" 2>/dev/null || true)"
[ "${ACTOOL_VERSION%%.*}" -ge 26 ] 2>/dev/null || fail "actool ${ACTOOL_VERSION:-of unknown version} can't make the app's icon: it needs Xcode 26 or later."

flags=""
for arch in $ARCHS; do flags="$flags --arch $arch"; done
# shellcheck disable=SC2086
swift build -c release --package-path App --product HermesBot $flags
# shellcheck disable=SC2086
PRODUCTS="$(swift build -c release --package-path App --product HermesBot $flags --show-bin-path)"
BIN="$PRODUCTS/HermesBot"

APP="build/$NAME.app"
# Only what this script makes is cleared: build/ holds other things too (design mock-ups).
rm -rf "$APP" "build/$NAME.dmg" "build/$NAME.dmg.sha256" "build/$NAME.zip" build/appcast.xml build/AppIcon.iconset
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/HermesBot"

# Sparkle, beside the app's code. Its XPC services are for sandboxed apps, which this
# is not, so they are left out (Sparkle's sandboxing guide allows it); symlinks are kept.
FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
ditto "$PRODUCTS/Sparkle.framework" "$FRAMEWORK"
rm -rf "$FRAMEWORK/XPCServices" "$FRAMEWORK/Versions/B/XPCServices"
# Sparkle is found in Contents/Frameworks. The linker also leaves the build machine's
# own toolchain folders as places to look, ahead of that; they are taken out, so the
# framework is looked for only in the system's Swift and beside the app.
EXE="$APP/Contents/MacOS/HermesBot"
otool -l "$EXE" | sed -n 's/^ *path \(.*\) (offset [0-9]*)$/\1/p' | sort -u | while IFS= read -r path; do
    case "$path" in /usr/lib/*|@*) ;; *) install_name_tool -delete_rpath "$path" "$EXE" ;; esac
done
install_name_tool -add_rpath "@executable_path/../Frameworks" "$EXE"

# The app draws its own icons; see App/Sources/HermesBot/AppIcon.swift. macOS 26 and later
# show the layered one, compiled into Assets.car (CFBundleIconName) with its light, dark
# and tinted forms. macOS 15 may show the flat light icon actool also puts in Assets.car
# rather than AppIcon.icns (CFBundleIconFile), the classic tile, which stays for whatever
# reads that key. actool writes an .icns of its own from the layered icon, which ours replaces.
"$BIN" --write-layered-icon "$WORK/AppIcon.icon"
mkdir "$WORK/icons"
"$ACTOOL" "$WORK/AppIcon.icon" --compile "$WORK/icons" --platform macosx --minimum-deployment-target 15.0 \
    --app-icon AppIcon --output-partial-info-plist "$WORK/icons.plist" --errors --warnings >"$WORK/actool.log" 2>&1 \
    || { cat "$WORK/actool.log" >&2; fail "actool couldn't compile the app's icon."; }
# actool can finish having written nothing, so what it made is looked at.
xcrun assetutil --info "$WORK/icons/Assets.car" >"$WORK/icons.json" 2>/dev/null || { cat "$WORK/actool.log" >&2; fail "actool made no asset catalog for the app's icon."; }
# Each form must be there and drawn apart: a document that lost its dark and tinted forms
# still compiles to all three, each the light one.
python3 -I - "$WORK/icons.json" <<'PY' || fail "The app's compiled icon doesn't have its own light, dark and tinted forms."
import json, sys
forms = {}
for entry in json.load(open(sys.argv[1]))[1:]:
    if entry.get("AssetType") == "IconGroup":
        forms.setdefault(entry.get("Appearance"), []).append(entry.get("SHA1Digest") or "")
each = [tuple(sorted(forms.get(a, []))) for a in ("NSAppearanceNameAqua", "NSAppearanceNameDarkAqua", "ISAppearanceTintable")]
sys.exit(0 if all(each) and len(set(each)) == 3 else 1)
PY
cp "$WORK/icons/Assets.car" "$APP/Contents/Resources/Assets.car"
"$BIN" --write-icon "$WORK/AppIcon.iconset"
iconutil -c icns "$WORK/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$SHOWN</string>
    <key>CFBundleDisplayName</key><string>$SHOWN</string>
    <key>CFBundleExecutable</key><string>HermesBot</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <!-- A Hermes gateway is the person's own server, most often plain http on their
         network or over a private one such as Tailscale, by address or by name. -->
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key><true/>
    </dict>
    <key>NSBonjourServices</key>
    <array><string>_hermie._tcp</string></array>
    <key>NSDesktopFolderUsageDescription</key>
    <string>Hermie uses your Desktop folder for file searches and commands you allow.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>Hermie uses your Documents folder for file searches and commands you allow.</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>Hermie uses your Downloads folder for file searches and commands you allow.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Hermie searches your private notes when you ask a bot.</string>
    <key>NSContactsUsageDescription</key>
    <string>Hermie looks up names, numbers and email addresses in your contacts when you ask a bot.</string>
    <key>NSCalendarsFullAccessUsageDescription</key>
    <string>Hermie reads and creates calendar events when you ask a bot.</string>
    <key>NSRemindersFullAccessUsageDescription</key>
    <string>Hermie reads, creates and completes reminders when you ask a bot.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Hermie connects to your Hermes server and can help nearby devices find it when you choose.</string>$UPDATES$SYNCING
</dict>
</plist>
PLIST
plutil -lint -s "$APP/Contents/Info.plist"

# Signed from the inside out, never with --deep: Sparkle's helpers, then Sparkle, then
# the app. The hardened runtime is what notarising asks for, and notarising also wants a
# secure timestamp on every one of them, so any Developer ID copy has both. An ad hoc
# copy goes without the hardened runtime: under it, macOS loads only frameworks from the
# app's own team, and an ad hoc signature has none.
if [ "$IDENTITY" = "-" ]; then RUNTIME=""; STAMP="--timestamp=none"; else RUNTIME="--options=runtime"; STAMP="--timestamp"; fi
sign() { codesign --force $RUNTIME "$STAMP" --sign "$IDENTITY" "$1"; }
sign "$FRAMEWORK/Versions/B/Autoupdate"
sign "$FRAMEWORK/Versions/B/Updater.app"
sign "$FRAMEWORK"
if [ -n "$PROFILE" ]; then
    cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
    codesign --force $RUNTIME "$STAMP" --entitlements "$WORK/entitlements.plist" --sign "$IDENTITY" "$APP"
else
    echo '<plist version="1.0"><dict><key>com.apple.security.automation.apple-events</key><true/><key>com.apple.security.personal-information.calendars</key><true/><key>com.apple.security.personal-information.reminders</key><true/><key>com.apple.security.personal-information.addressbook</key><true/></dict></plist>' > "$WORK/entitlements.plist"
    codesign --force $RUNTIME "$STAMP" --entitlements "$WORK/entitlements.plist" --sign "$IDENTITY" "$APP"
fi
codesign --verify --deep --strict "$APP"
# Run once before it goes anywhere: macOS kills an app whose profile does not match its
# signature (another certificate, another team), which nothing above can tell. It says
# whether the shared group is its to use, reads nothing else and opens no window.
if [ -n "$PROFILE" ]; then
    "$EXE" --check-sync || fail "The app can't use iCloud Keychain with this profile (or macOS won't open it). Was the profile made for the certificate in SIGN_IDENTITY?"
fi

if [ -n "${NOTARY_PROFILE:-}" ]; then
    ditto -c -k --keepParent "$APP" "build/$NAME.zip"
    xcrun notarytool submit "build/$NAME.zip" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
    rm "build/$NAME.zip"
    # A disk image with the app and a way to Applications beside it, signed and
    # notarised itself, so it opens without a warning wherever it is downloaded. It is
    # also what Sparkle downloads: Tools/make-appcast.sh signs it for the feed.
    DMG="build/$NAME.dmg"
    STAGE="$(mktemp -d)"
    ditto "$APP" "$STAGE/$NAME.app"
    ln -s /Applications "$STAGE/Applications"
    hdiutil create -quiet -volname "$SHOWN" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
    rm -rf "$STAGE"
    codesign --force --timestamp --sign "$IDENTITY" "$DMG"
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
    # Named as GitHub names the upload (a dot for the space), so `shasum -c` works on
    # the two files downloaded side by side.
    printf '%s  %s\n' "$(shasum -a 256 < "$DMG" | cut -d ' ' -f 1)" "$(printf '%s' "$NAME.dmg" | tr ' ' '.')" | tee "$DMG.sha256"
    echo "Notarised: $DMG is ready to give to other people."
fi

if [ -n "$KEY" ]; then UPDATING="updates from $FEED"; else UPDATING="updates off"; fi
if [ -n "$PROFILE" ]; then SYNC="iCloud Keychain on"; else SYNC="iCloud Keychain off"; fi
echo "Made $APP ($VERSION, build $BUILD, signed as: $IDENTITY, $UPDATING, $SYNC)"
