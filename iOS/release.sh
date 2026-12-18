#!/bin/sh
# Archives the iPhone and iPad app for App Store Connect and exports it, signed by Xcode's
# automatic signing with the team in Local.xcconfig and the account Xcode is signed in with.
#
#   BUILD=7 iOS/release.sh            archive, and export an .ipa to look at
#   BUILD=7 UPLOAD=1 iOS/release.sh   the same, then upload it to App Store Connect
#
# BUILD is the build number (CFBundleVersion) of the app and its extensions alike, and must be
# higher than any build of this version already uploaded. The version is MARKETING_VERSION in
# project.yml. Everything is written under iOS/.build/release/<version>-<build>, which git
# ignores, and begun afresh there unless that build was uploaded; the team id is never printed.
set -eu
cd "$(dirname "$0")"

fail() { echo "release.sh: $*" >&2; exit 1; }

BUILD="${BUILD:-}"
case "$BUILD" in
    '' | *[!0-9]* | 0*) fail "BUILD must be a whole number above zero, without leading zeros (BUILD=7 iOS/release.sh)." ;;
esac
UPLOAD="${UPLOAD:-0}"
case "$UPLOAD" in 0 | 1) ;; *) fail "UPLOAD is 1 to upload, or 0 (the default) to export an .ipa only." ;; esac

command -v xcodegen >/dev/null || fail "xcodegen is not installed (brew install xcodegen)."
[ -f Local.xcconfig ] || fail "iOS/Local.xcconfig is missing: it names the team to sign with (DEVELOPMENT_TEAM = <team id>)."
TEAM="$(sed -n 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*\([A-Z0-9]\{10\}\)[[:space:]]*$/\1/p' Local.xcconfig | tail -n 1)"
[ -n "$TEAM" ] || fail "iOS/Local.xcconfig has no DEVELOPMENT_TEAM of ten letters and digits."

# What is archived is a commit, and only a commit: XcodeGen would take an untracked file too.
CHANGES="$(git status --porcelain --untracked-files=all)" || fail "git could not say whether the working tree has changes."
[ -z "$CHANGES" ] || fail "the working tree has changes; commit or set them aside first."
COMMIT="$(git rev-parse HEAD)"
BRANCH="$(git rev-parse --abbrev-ref HEAD)"

# One run at a time: two would write the same project and folders.
mkdir -p .build
LOCK="$PWD/.build/release.lock"
mkdir "$LOCK" 2>/dev/null || fail "another release.sh is running (or one was killed: then remove $LOCK)."
trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT
trap 'exit 1' INT TERM HUP

xcodegen generate >/dev/null
VERSION="$(xcodebuild -project HermesBot.xcodeproj -target HermesBot -configuration Release -showBuildSettings \
    | sed -n 's/^[[:space:]]*MARKETING_VERSION = //p' | head -n 1)"
[ -n "$VERSION" ] || fail "could not read MARKETING_VERSION from the project."

OUT="$PWD/.build/release/$VERSION-$BUILD"
# A build number goes to App Store Connect once; anything else left there is begun again.
[ ! -e "$OUT/uploaded" ] || fail "$VERSION ($BUILD) was uploaded already: give another BUILD."
rm -rf "$OUT"
mkdir -p "$OUT"
ARCHIVE="$OUT/Hermie.xcarchive"

echo "Archiving Hermie $VERSION ($BUILD) from $COMMIT ($BRANCH)"
if [ "$UPLOAD" = 1 ]; then echo "It will be uploaded to App Store Connect."; else echo "It will be exported as an .ipa only."; fi

# The full logs go to files: they name the team and the signing identity.
run() { # <log name> <command…>
    log="$OUT/$1.log"; shift
    if ! "$@" >"$log" 2>&1; then
        grep -E "error:|\*\* .* FAILED \*\*" "$log" | sed -E "s/$TEAM/<team>/g; s/(Apple|iOS|iPhone) (Development|Distribution|Developer): [^(\"]*/\\1 \\2: <name> /g; s|/Users/[^/ ]*|/Users/<user>|g" \
            | tail -n 20 >&2
        fail "failed; the whole log is $log"
    fi
}

run archive xcodebuild -project HermesBot.xcodeproj -scheme HermesBot -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath .build/release-dd -archivePath "$ARCHIVE" \
    -allowProvisioningUpdates CURRENT_PROJECT_VERSION="$BUILD" archive
echo "Archived: $ARCHIVE"

options() { # <destination: export or upload>
    cat >"$OUT/ExportOptions-$1.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>app-store-connect</string>
    <key>destination</key><string>$1</string>
    <key>teamID</key><string>$TEAM</string>
    <key>signingStyle</key><string>automatic</string>
    <key>uploadSymbols</key><true/>
    <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
EOF
    echo "$OUT/ExportOptions-$1.plist"
}

# Exported first in any case, so what App Store Connect gets can be looked at: the archive is
# signed for development, and only this signing makes aps-environment "production".
run export xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/export" \
    -exportOptionsPlist "$(options export)" -allowProvisioningUpdates
IPA="$(ls "$OUT"/export/*.ipa 2>/dev/null | head -n 1)"
[ -n "$IPA" ] || fail "the export made no .ipa; see $OUT/export.log"

CHECK="$OUT/check"
rm -rf "$CHECK"
mkdir -p "$CHECK"
(cd "$CHECK" && unzip -q "$IPA") || fail "could not open the exported .ipa: $IPA"
APP="$(ls -d "$CHECK"/Payload/*.app 2>/dev/null | head -n 1)"
[ -n "$APP" ] || fail "the exported .ipa holds no app."
EXT="$APP/PlugIns/HermesBotNotifications.appex"
[ -d "$EXT" ] || fail "the exported app has no notification extension."
plistValue() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }
entitlement() { # <bundle> <key>
    codesign -d --entitlements - --xml "$1" 2>/dev/null >"$CHECK/entitlements.plist" || true
    plistValue "$CHECK/entitlements.plist" "$2"
}
WIDGET="$APP/PlugIns/HermieActivityWidget.appex"
[ -d "$WIDGET" ] || fail "the exported app has no Live Activity extension."
[ "$(plistValue "$APP/Info.plist" NSSupportsLiveActivities)" = true ] || fail "Live Activities are disabled."
for bundle in "$APP" "$WIDGET"; do
    entitlement "$bundle" com.apple.security.application-groups | grep -Fqw group.com.dantemoon1.hermes-bot.ios.controls \
        || fail "missing Controls App Group."
done
SHARE="$APP/PlugIns/HermieShare.appex"
[ -d "$SHARE" ] || fail "the exported app has no Share extension."
plistValue "$APP/Info.plist" NSUserActivityTypes | grep -Fqw INSendMessageIntent || fail "missing messaging activity type."
plistValue "$SHARE/Info.plist" NSExtension:NSExtensionAttributes:IntentsSupported | grep -Fqw INSendMessageIntent || fail "missing Share intent."
SHARE_KEY="$(plistValue "$APP/Info.plist" ShareKeychainGroup)"
case "$SHARE_KEY" in *.com.dantemoon1.hermes-bot.ios.share) ;; *) fail "missing Share Keychain group." ;; esac
for bundle in "$APP" "$SHARE"; do
    [ "$(plistValue "$bundle/Info.plist" ShareKeychainGroup)" = "$SHARE_KEY" ] || fail "Share Keychain groups disagree."
    entitlement "$bundle" keychain-access-groups | grep -Fqw "$SHARE_KEY" || fail "missing Share Keychain access."
    entitlement "$bundle" com.apple.security.application-groups | grep -Fqw group.com.dantemoon1.hermes-bot.ios.share \
        || fail "missing Share App Group."
done
for bundle in "$APP" "$EXT" "$WIDGET" "$SHARE"; do
    name="$(basename "$bundle")"
    [ "$(plistValue "$bundle/Info.plist" CFBundleShortVersionString)" = "$VERSION" ] || fail "$name is not version $VERSION."
    [ "$(plistValue "$bundle/Info.plist" CFBundleVersion)" = "$BUILD" ] || fail "$name is not build $BUILD."
    [ "$(plutil -extract NSPrivacyTracking raw -expect bool "$bundle/PrivacyInfo.xcprivacy" 2>/dev/null)" = false ] \
        || fail "$name has no privacy manifest that says it does not track."
done
[ "$(entitlement "$APP" aps-environment)" = production ] || fail "the exported app's aps-environment is not production; nothing was uploaded."
[ "$(plutil -extract ITSAppUsesNonExemptEncryption raw -expect bool "$APP/Info.plist" 2>/dev/null)" = false ] \
    || fail "ITSAppUsesNonExemptEncryption is not false."
echo "Exported: $IPA (aps-environment production, $VERSION ($BUILD) in the app and its extensions)"

if [ "$UPLOAD" = 1 ]; then
    run upload xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/upload" \
        -exportOptionsPlist "$(options upload)" -allowProvisioningUpdates
    echo "$COMMIT" >"$OUT/uploaded"
    echo "Uploaded Hermie $VERSION ($BUILD) from $COMMIT. App Store Connect processes it before TestFlight offers it."
fi
