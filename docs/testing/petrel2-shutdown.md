# Petrel shutdown investigation

2026-09-09. The user reports `DISCONNECT` on the Petrel 2 after successful
downloads. A successful CLI exit and valid exported logs do not establish that
the device left Bluetooth transfer mode gracefully.

## Likely cause

The C Petrel driver already sends shutdown payload `2E 90 20 00` in
`shearwater_petrel_device_close`. Its call to `shearwater_common_transfer`
requests no response, so C returns after the write. Our CoreBluetooth stream
reports a write without response complete when `writeValue` queues it. The host
previously cancelled the connection immediately after C/stream close.

That ordering can discard the last queued command. Apple's
[cancelPeripheralConnection documentation](https://developer.apple.com/documentation/corebluetooth/cbcentralmanager/cancelperipheralconnection(_:))
states that pending peripheral commands may not complete. The local reference
`/Users/lucus/Projects/libdc-swift/Sources/LibDCSwift/BLEManager.swift` addresses
the same ordering with a 0.5 second delay after `dc_device_close`.

The race is inferred from the code, without a radio capture. The follow-up
physical run below validates the fix on this Petrel 2: the user confirmed that
it exited cleanly without `DISCONNECT`.

## Wrapper change

- After a successful `dc_device_close`, wait until 500 ms after the last actual
  CoreBluetooth write (or its write-with-response callback) before closing the
  stream, disabling notifications, or allowing the host to cancel the link.
- Wait on the existing serial C worker, leaving the Bluetooth callback queue and
  main actor free. Synchronous test streams need no delay.
- Skip the wait on failed/cancelled streams. Closing the peripheral session
  wakes an in-progress settling wait.
- A peer disconnect during orderly session close leaves the library detached.
  DivePlanner accepts that expected event without its link-loss error message;
  unexpected disconnects during an active session still report failure.

There is no protocol acknowledgement for this shutdown call. The bounded wait
is best effort and cannot prove delivery or the Petrel's resulting screen.
The C sources, build wiring, submodule pin, and app-owned central remain as-is.

## Offline evidence

- Added a scripted transport that queues the exact shutdown command and discards
  it if closed too early. It failed before the fix with `queued, discarded`, and
  passes with `queued, drained, closed`. This models the race without a radio.
- `swift build` and all 40 package tests pass, including the settling interval,
  interrupted wait, cancellation skipping the drain, and expected peer shutdown.
- DivePlanner passes 114 tests, including both host- and peer-initiated link
  closure after protocol close and a separate unexpected-disconnect check.
- The native iPad mini / iOS 26.5 run passes all three dive-computer workflows:
  simulated download/export, leaving during connection, and setup failure.
  Result: `/tmp/DivePlanner-Shutdown-UI.xcresult`; output:
  `/tmp/diveplanner-shutdown-ui.log`.

Temporary logs: `/tmp/libdc-shutdown-before.log`,
`/tmp/libdc-shutdown-build.log`, `/tmp/libdc-shutdown-test.log`, and
`/tmp/diveplanner-shutdown-test.log`.

## Physical full-history check

After the user confirmed Bluetooth mode, one full download with the fix and
upstream `2a3711b` completed with CLI exit status 0:

```sh
.build/debug/shearwater-cli download \
  --device 0393EB7D-0AD7-A675-F449-2A4787AA2DA3 \
  --timeout 10 --output /tmp/libdc-petrel2-shutdown-hardware
```

All 14 dives match the previous export exactly, including raw data and parsed
fields: 253,696 bytes, 5,816 samples, firmware 97/model 3, no limit reached.
Every raw file matches JSON, and every independent `dctool` summary agrees.
The newest fingerprint remains `6A9D3EDE`. This validates the updated upstream
model detection/framing through a complete transfer on this Petrel 2.

Evidence:

- Export: `/tmp/libdc-petrel2-shutdown-hardware/download-1788949551-34252475/download.json`
- CLI: `/tmp/libdc-petrel2-shutdown-full.log`
- Independent C decode: `/tmp/libdc-petrel2-shutdown-dctool.log`
- Verification: `/tmp/libdc-petrel2-shutdown-verification.json`
- Verification script: `/tmp/verify-libdc-petrel2-shutdown.py`

The user confirmed: **"Exited cleanly—no DISCONNECT"**. This establishes the
device-side result for this run separately from the successful CLI exit. The
shutdown fix is physically verified on this Petrel 2 / firmware 97.

An incremental check with the new C pin still needs another user-confirmed
Bluetooth-mode reset. Do not start another connection using the consumed session.
