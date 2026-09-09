# Current Slice

Petrel 2 incremental hardware validation passed: checkpoint `6A9D3EDE` from the complete 14-log download returned zero new logs, no limit, and matching device information. Full-history and unchanged-history incremental transfers are verified through the refactored CLI; see [hardware evidence](testing/petrel2-hardware.md).

# Status

COMPLETE

# Next Slices

1. Test physical disconnect/cancellation in another separately prepared session as needed; record the hardware results.
2. Verify DivePlanner's physical host path and a nonempty incremental transfer when the user requests/prepares those checks.

# Handoff

- API/migration instructions: [README.md](../README.md); approved architecture: [plan](plans/two-layer-ble-api.md).
- The C vendor snapshot and Package.swift build wiring are unchanged. C imports are explicit; layer 2's bridge internals and former central-owning transport are retired.
- The CLI owns its central; DivePlanner owns the shared physical central/coordinator. Libraries expose discovery rules and attached protocol sessions.
- DivePlanner uses the sibling local package in SwiftPM/Xcode and supplies real/dummy scan/connect/download/export UI. Other registered families are recognized without claiming implemented transfers.
- Evidence: `/tmp/libdc-test.log`, `/tmp/libdc-ios15-build.log`, `/tmp/libdc-consumer-raw.log`, `/tmp/libdc-consumer-swift.log`, `/tmp/diveplanner-tests.log`, and DivePlanner `docs/testing/dive-computer-integration.md`.
- Two separately user-prepared physical connected runs completed after the refactor: full history and unchanged-history incremental. No automatic retry was attempted; any additional connection requires another Bluetooth-mode reset.
