#!/bin/bash
# Publish the notarized build to GitHub (repo jng011/freeflow) with a Sparkle appcast.
# Run after `FLOW_TIMESTAMP=1 FLOW_BUILD=<n> scripts/ship-freeflow.sh` installed it.
#   scripts/publish-freeflow.sh "<release notes>"
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
GH_REPO="${FREEFLOW_GH_REPO:-jng011/freeflow}"
APP="$HOME/Applications/Free Flow.app"
NOTES="${1:?release notes}"
VERSION=$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString)
BUILD=$(defaults read "$APP/Contents/Info.plist" CFBundleVersion)
DIST="$REPO/.local-build/dist/$VERSION"
DMG="$DIST/Free-Flow-$VERSION.dmg"
[ -f "$DMG" ] || { echo "No notarized DMG at $DMG"; exit 1; }
xcrun stapler validate "$APP" >/dev/null || { echo "Installed app is not stapled"; exit 1; }
SPARKLE_BIN="$REPO/.local-build/SourcePackages/artifacts/sparkle/Sparkle/bin"
TAG="v$VERSION"
ZIP="$DIST/Free-Flow-$VERSION.zip"
rm -f "$ZIP"; ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
# The EdDSA key that signs updates lives in the Keychain under this account. Installed copies
# only accept updates signed by the key matching SUPublicEDKey, so check before signing.
# If the key is still under an older account name, set SPARKLE_KEY_ACCOUNT to it, or move it:
#   generate_keys --account <old> -x key.txt && generate_keys --account freeflow-updates -f key.txt
# Never run generate_keys without -x/-f/-p: a new key would break updates for every installed copy.
SPARKLE_ACCOUNT="${SPARKLE_KEY_ACCOUNT:-freeflow-updates}"
EXPECTED_KEY=$(defaults read "$APP/Contents/Info.plist" SUPublicEDKey)
KEYCHAIN_KEY=$("$SPARKLE_BIN/generate_keys" --account "$SPARKLE_ACCOUNT" -p 2>/dev/null || true)
if [ "$KEYCHAIN_KEY" != "$EXPECTED_KEY" ]; then
  echo "Sparkle key for Keychain account '$SPARKLE_ACCOUNT' is missing or doesn't match SUPublicEDKey."
  echo "Set SPARKLE_KEY_ACCOUNT to the account that holds the key, or import it (see the comment above)."
  exit 1
fi
SIG_ATTRS=$("$SPARKLE_BIN/sign_update" --account "$SPARKLE_ACCOUNT" "$ZIP")
MIN_OS=$(defaults read "$APP/Contents/Info.plist" LSMinimumSystemVersion)
cat > "$DIST/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Free Flow</title>
    <item>
      <title>Free Flow $VERSION</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_OS</sparkle:minimumSystemVersion>
      <description><![CDATA[<p>$NOTES</p>]]></description>
      <enclosure url="https://github.com/$GH_REPO/releases/download/$TAG/Free-Flow-$VERSION.zip" type="application/octet-stream" $SIG_ATTRS />
    </item>
  </channel>
</rss>
XML
cd "${FREEFLOW_PUBLIC_DIR:-$REPO/../freeflow-public}"  # gh needs a checkout of the public repo
gh release create "$TAG" "$ZIP" "$DMG" "$DIST/appcast.xml" \
  --repo "$GH_REPO" --target main --title "Free Flow $VERSION" --notes "$NOTES" --latest
echo "Published Free Flow $VERSION ($BUILD) -> https://github.com/$GH_REPO/releases/tag/$TAG"
