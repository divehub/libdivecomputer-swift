# Current Slice

Exposed the C parser's optional dive mode for DivePlanner's persistent logbook and statistics, with real/dummy parser parity and backward-compatible JSON. Build and all 41 tests pass; the C submodule and verified Petrel shutdown path are unchanged. See [verification](testing/dive-mode.md).

# Status

COMPLETE

# Next Slices

1. When requested, use another user-confirmed Bluetooth-mode reset to check incremental transfer with fingerprint `6A9D3EDE` on the new C pin.
2. Test physical disconnect/cancellation in another separately prepared session as needed.
3. Verify DivePlanner's physical host path and a nonempty incremental transfer when the user requests/prepares those checks.

# Handoff

- Submodule/header maintenance and validation: [upstream.md](upstream.md); API ownership: [README.md](../README.md).
- Prior shutdown verification: 40 package tests, 114 app tests, and three native iOS simulator dive-computer tests passed. One user-prepared physical full download with `2a3711b` also passed; the consumed Bluetooth session must not be reused.
- The user confirmed "Exited cleanly—no DISCONNECT" after this run. The app's own physical central path and other devices remain outside this check.
- The C sources are unmodified upstream. Wrapper-owned header links/version header keep both public products usable without Autoconf or build-time generation.
- Latest upstream reads Shearwater model ID directly and changes BLE framing/limits. The scripted test follows the new request; Perdix 3 remains outside the supported V1 transfer profile.
- Fresh recursive clone and SwiftPM Git-dependency C/Swift consumers passed; `/tmp/libdc-submodule-check-path.txt` locates temporary evidence. No validation commit was added to the working branch.
- All 14 saved Petrel logs still decode identically. Earlier physical full/incremental results used `9f114e9`; their successful CLI exits did not prove graceful device-side shutdown.
- Petrel UUID: `0393EB7D-0AD7-A675-F449-2A4787AA2DA3`. Any additional connected run requires a user-confirmed Bluetooth-mode reset.
