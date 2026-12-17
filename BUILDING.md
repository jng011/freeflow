# Building Free Flow

Requirements: macOS 26, Apple Silicon, Xcode 26.

1. Build whisper.cpp as an xcframework and place it at `Vendor/whisper.xcframework`.
2. Create `scripts/local.env` with your Developer ID signing identity:
   ```sh
   export FLOW_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
   export FLOW_TEAM=TEAMID
   export FLOW_NOTARY_PROFILE=your-notarytool-profile
   ```
3. Build:
   - `scripts/build-freeflow.sh`: Release build to `~/Applications`.
   - `scripts/ship-freeflow.sh`: build, smoke test, swap in, relaunch (rolls back on crash).
   - `FLOW_TIMESTAMP=1 FLOW_BUILD=<n> scripts/ship-freeflow.sh`: same, plus a notarized DMG in `.local-build/dist/<version>/`.
     Notarizes with the notarytool keychain profile, or with an App Store Connect API key when `FLOW_NOTARY_KEY_PATH`, `FLOW_NOTARY_KEY_ID` and `FLOW_NOTARY_ISSUER` are set.

Swift packages built from source live in `Packages/`.
