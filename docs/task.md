# Current Slice

Petrel 2 one-dive hardware validation: successfully scanned, connected, downloaded, parsed, exported, and closed a session with the user's Shearwater Petrel 2 (firmware 97); the 26,368-byte log has 627 samples, 3 gas mixes, duration 6197 seconds, max depth 44.8 m, and fingerprint `6A9D3EDE`, matching independent `dctool` decoding and byte-for-byte JSON verification. Capture: `/tmp/libdivecomputer-petrel2-hardware/download-1788918293-C10584AC/`; the user must manually re-enter Bluetooth mode before another connected run, so no reconnect was attempted.

# Status

COMPLETE

# Next Slices

1. After the user re-enters Bluetooth mode, run a full Petrel 2 download with no limit; do not use the limited run's fingerprint as a full-history checkpoint. Device UUID from the successful scan: `0393EB7D-0AD7-A675-F449-2A4787AA2DA3` (advertises as `Petrel`).
2. After another user-controlled Bluetooth-mode reset, verify an incremental download using the newest fingerprint from the complete download; test physical disconnect/cancellation in a separately prepared session as needed.
3. Integrate the shared `DiveComputerTransport`/`DiveComputerDevice` real/dummy APIs into the app; keep protocol and parser behavior in C.
