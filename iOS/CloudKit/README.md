# Free Flow stats sync (CloudKit)

Daily stats only, never transcripts. Container `iCloud.com.app.FreeFlow`, private database, custom zone
`FreeFlowStats`, one `DailyStats` record per device per day (record name `<deviceID>_<yyyy-MM-dd>`).
Code: `iOS/App/Sync/FFCloudSync.swift` (shared engine, also compiled by the Mac app),
`iOS/Shared/Core/FFStatsCore.swift` (math), `iOS/Shared/Core/FFStatsStore.swift` (iPhone App Group file),
`FreeFlow/Flow/Insights/FlowCloudStatsSync.swift` (Mac).

Both apps use the **Production** environment: a Developer ID Mac app can only use Production, and the
iPhone has to read the same records. Production refuses record types that were never deployed, so until
the schema below is deployed both apps show "iCloud stats not set up yet (schema not deployed)" and keep
working locally.

## One time: deploy the schema (needs the Apple Developer account that owns the container, 1 minute)

The `DailyStats` record type already exists in the **Development** environment (created 2026-12-12 by a
Development-signed probe that ran a full two-device sync against the real container: upload, fetch, merge,
clean-up; all passed). What is left is one click that only the account holder can do:

1. CloudKit Console (icloud.developer.apple.com) > container `iCloud.com.app.FreeFlow` > Schema >
   **Deploy Schema Changes...** > Deploy to Production.

That's it: both apps start syncing on their next launch / 15-min timer. If Development was ever reset, import
the schema first (needs a management token from Settings > Tokens & Keys, saved with
`xcrun cktool save-token --type management`):
`xcrun cktool import-schema --team-id <YOUR_TEAM_ID> --container-id iCloud.com.app.FreeFlow --environment development --file iOS/CloudKit/FreeFlowStats.ckdb`

No index is needed: the apps read with zone changes, not queries.
