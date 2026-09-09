# Current Slice

Converted to a clean upstream submodule at latest master `2a3711b2d113b92827de55515e4e46b34214df60`; header integration, fresh-clone/consumer builds, 35 package tests, 112 app tests, and iOS builds passed. Physical regression of the changed Shearwater protocol is blocked until the user re-enters Petrel 2 Bluetooth mode; next run is a full download with no limit.

# Status

BLOCKED

# Next Slices

1. After the new full download, ask for another Bluetooth-mode reset and check incremental transfer with its newest fingerprint.
2. Test physical disconnect/cancellation in another separately prepared session as needed.
3. Verify DivePlanner's physical host path and a nonempty incremental transfer when the user requests/prepares those checks.

# Handoff

- Submodule/header maintenance and validation: [upstream.md](upstream.md); API ownership: [README.md](../README.md).
- The C sources are unmodified upstream. Wrapper-owned header links/version header keep both public products usable without Autoconf or build-time generation.
- Latest upstream reads Shearwater model ID directly and changes BLE framing/limits. The scripted test follows the new request; Perdix 3 remains outside the supported V1 transfer profile.
- Fresh recursive clone and SwiftPM Git-dependency C/Swift consumers passed; `/tmp/libdc-submodule-check-path.txt` locates temporary evidence. No validation commit was added to the working branch.
- All 14 saved Petrel logs still decode identically. Earlier physical full/incremental results used `9f114e9`; no radio connection was attempted during this update.
- Petrel UUID: `0393EB7D-0AD7-A675-F449-2A4787AA2DA3`. Any additional connected run requires a user-confirmed Bluetooth-mode reset.
