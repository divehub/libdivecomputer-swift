# Current Slice

Repository setup commit: include the existing VS Code launch settings and the C source snapshot at upstream commit `9f114e9ac1afa5dc45b0b687ffcbe00bddf2ca55`, including its required generated version header. A fresh staged checkout built successfully and passed all 22 tests without the original local C checkout or ignored files.

# Status

COMPLETE

# Next Slices

1. After the user re-enters Bluetooth mode, run a full Petrel 2 download with no limit; do not use the limited run's fingerprint as a full-history checkpoint. Device UUID from the successful scan: `0393EB7D-0AD7-A675-F449-2A4787AA2DA3` (advertises as `Petrel`).
2. After another user-controlled Bluetooth-mode reset, verify an incremental download using the newest fingerprint from the complete download; test physical disconnect/cancellation in a separately prepared session as needed.
3. Integrate the shared `DiveComputerTransport`/`DiveComputerDevice` real/dummy APIs into the app; keep protocol and parser behavior in C.
