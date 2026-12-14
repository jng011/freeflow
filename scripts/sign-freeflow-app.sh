#!/bin/bash
# Re-sign Free Flow.app for notarization: Sparkle's helpers first (inside out), then
# the app. A plain xcodebuild build leaves them with Sparkle's own signature,
# which Apple rejects ("not signed with a valid Developer ID certificate").
set -euo pipefail
# Signing identity, team and notary profile live in scripts/local.env (not published).
[ -f "$(dirname "$0")/local.env" ] && . "$(dirname "$0")/local.env"
APP="${1:?usage: sign-freeflow-app.sh /path/to/Free Flow.app}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
IDENTITY="${FLOW_SIGN_IDENTITY:?set FLOW_SIGN_IDENTITY in scripts/local.env}"
ENTITLEMENTS="${FLOW_ENTITLEMENTS:-$REPO/FreeFlow/FreeFlow.local.entitlements}"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
if [ -n "${FLOW_TIMESTAMP:-}" ]; then TS="--timestamp"; else TS="--timestamp=none"; fi
sign() { codesign --force --options runtime "$TS" --sign "$IDENTITY" "$@"; }

if [ -d "$SPARKLE" ]; then
    sign "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
    sign --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
    sign "$SPARKLE/Versions/B/Autoupdate"
    sign "$SPARKLE/Versions/B/Updater.app"
    sign "$SPARKLE"
fi
# iCloud (CloudKit stats sync) is a restricted entitlement: a Developer ID app needs the Developer ID
# provisioning profile embedded and its application/team identifiers in the signature.
# Fetch the profile with: vault run appstore-api-key -- python3 scripts/mac-cloudkit-profile.py
PROFILE="${FLOW_PROVISIONING_PROFILE:-$REPO/scripts/signing/FreeFlow_DeveloperID.provisionprofile}"
SIGN_ENTITLEMENTS="$ENTITLEMENTS"
if /usr/libexec/PlistBuddy -c "Print :com.apple.developer.icloud-container-identifiers" "$ENTITLEMENTS" >/dev/null 2>&1; then
    [ -f "$PROFILE" ] || { echo "Missing $PROFILE (iCloud entitlement needs it). Run scripts/mac-cloudkit-profile.py"; exit 1; }
    cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
    PROFILE_PLIST=$(mktemp)
    security cms -D -i "$PROFILE" > "$PROFILE_PLIST"
    APPID=$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" "$PROFILE_PLIST")
    TEAMID=$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.team-identifier" "$PROFILE_PLIST")
    BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
    [ "$APPID" = "$TEAMID.$BUNDLE_ID" ] || { echo "Profile is for $APPID, app is $TEAMID.$BUNDLE_ID"; exit 1; }
    SIGN_ENTITLEMENTS="$(mktemp -d)/entitlements.plist"
    cp "$ENTITLEMENTS" "$SIGN_ENTITLEMENTS"
    /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $APPID" "$SIGN_ENTITLEMENTS"
    /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $TEAMID" "$SIGN_ENTITLEMENTS"
    # A profile whose certificate or entitlements don't match makes macOS kill the app at launch (and Sparkle
    # would ship that). Stop here instead.
    if ! python3 -I "$REPO/scripts/check-mac-profile.py" "$PROFILE_PLIST" "$SIGN_ENTITLEMENTS" "$IDENTITY"; then
        rm -f "$PROFILE_PLIST" "$SIGN_ENTITLEMENTS"
        echo "Provisioning profile doesn't fit this signature; not signing. Re-run scripts/mac-cloudkit-profile.py"
        exit 1
    fi
    rm -f "$PROFILE_PLIST"
fi
sign --entitlements "$SIGN_ENTITLEMENTS" "$APP"
[ "$SIGN_ENTITLEMENTS" = "$ENTITLEMENTS" ] || rm -f "$SIGN_ENTITLEMENTS"
codesign --verify --deep --strict "$APP"
