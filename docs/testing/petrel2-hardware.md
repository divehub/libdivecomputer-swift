# Petrel 2 hardware verification

The original physical results below used upstream `9f114e9`. A later full
download with `2a3711b` and the shutdown fix reproduced all 14 dives exactly;
see the [new physical run](petrel2-shutdown.md#physical-full-history-check).
The user confirmed that this later run exited cleanly without `DISCONNECT`.
The updated incremental path remains pending.

Correction: although both CLI runs exited successfully, the user subsequently
reported a `DISCONNECT` error on the Petrel after download. These results prove
transfer/parsing and host cleanup, not graceful device-side shutdown. See the
[shutdown investigation and next check](petrel2-shutdown.md).

2026-09-09. Physical Shearwater Petrel 2, firmware 97, reported C model 3.
These runs exercise the refactored host-owned central and attached library
session through the macOS CLI. The user manually re-entered Bluetooth transfer
mode before each connected run.

## Complete history

```sh
.build/debug/shearwater-cli scan --timeout 10
.build/debug/shearwater-cli download \
  --device 0393EB7D-0AD7-A675-F449-2A4787AA2DA3 \
  --timeout 10 --output /tmp/libdc-petrel2-refactored-hardware
```

The scan returned `Petrel` as supported. Automatic identification selected the
Petrel 2 opening descriptor without a product override. Connection, notification
setup, C-backed enumeration/parsing, export, and host cleanup succeeded; the
CLI exited with status 0. No limit or fingerprint was supplied.

| Check | Result |
| --- | --- |
| Downloaded logs | 14 |
| Limit reached | false |
| Raw bytes | 253,696 |
| Profile samples | 5,816 |
| Fingerprints | Unique; logs ordered newest to oldest |
| Latest fingerprint | `6A9D3EDE` |
| Raw exports | Every `.bin` exactly matches decoded JSON `rawData` |
| Direct C parser check | All 14 `dctool` summaries match JSON |

The direct C diagnostic checked byte/sample counts, duration, maximum depth,
date/time, gas mix/tank counts, and pressure sample counts. Profile timestamps
were also checked for nondecreasing order in each log.

Local evidence (temporary, not committed):

- Export: `/tmp/libdc-petrel2-refactored-hardware/download-1788947060-4259CD54/download.json`
- Transfer output: `/tmp/libdc-petrel2-refactored-full.log`
- Direct parser output: `/tmp/libdc-petrel2-refactored-dctool.log`
- Verification results: `/tmp/libdc-petrel2-refactored-verification.json`
- Verification script: `/tmp/verify-libdc-petrel2-full.py`

No C/vendor/build-wiring changes were needed.

## Incremental download

After another user-confirmed Bluetooth-mode reset, the full transfer's checkpoint
was used in a separately connected run:

```sh
.build/debug/shearwater-cli download \
  --device 0393EB7D-0AD7-A675-F449-2A4787AA2DA3 \
  --fingerprint 6A9D3EDE --timeout 10 \
  --output /tmp/libdc-petrel2-refactored-incremental
```

Passed: the manifest reached its checkpoint and returned zero new logs, with
`limitReached` false. Device information and the selected descriptor matched the
full run. The export contains an empty dive array and no raw files; the original
14-log history remains intact. The CLI closed its session and exited with status
0. Retain `6A9D3EDE` as the checkpoint when an incremental result has no new logs.

Local evidence:

- Export: `/tmp/libdc-petrel2-refactored-incremental/download-1788947179-7C17F512/download.json`
- Transfer output: `/tmp/libdc-petrel2-refactored-incremental.log`
- Verification results: `/tmp/libdc-petrel2-refactored-incremental-verification.json`

## Remaining hardware coverage

The updated C protocol passed a full-history transfer, and the user confirmed
clean device-side shutdown with the new settling period. A separately prepared
incremental transfer with the new C pin remains to be checked.

Physical interruption and DivePlanner's physical UI/central path remain
unverified; its simulated UI coverage and the CLI hardware results cover
different host paths. This incremental check covers an unchanged history; a
nonempty incremental transfer has only been covered offline. Any further
connected run requires another user-confirmed Bluetooth-mode reset.
