# LibDiveComputer

A Swift interface to the vendored C libdivecomputer for iOS 15+ and macOS 12+.
Device protocols, downloads, decompression, and dive parsing stay in C. Swift owns
CoreBluetooth, async device lifetime, app models, and simulation. This replaces
the protocol/parser rewrite in `../divehub.ai/libdivecomputer-swift`.

The initial connection path supports **Shearwater BLE** using its serial service.
Other C descriptors remain available for parsing and caller-supplied custom streams.
USB integration is outside this package's current scope.

## Build and test

The C sources are committed as a vendored snapshot of upstream
`libdivecomputer/libdivecomputer` at commit
`9f114e9ac1afa5dc45b0b687ffcbe00bddf2ca55`. A normal clone includes them.
The generated `libdivecomputer/include/libdivecomputer/version.h` is also
tracked because SwiftPM does not run upstream Autoconf. It matches the
`0.10.0-devel` values in the pinned `configure.ac`; regenerate it from
`version.h.in` when updating the vendor snapshot.

```sh
swift build
swift test
swift run dctool list-shearwater
swift run dctool decode-shearwater --product Teric examples/divelogs/teric.bin
```

`dctool` remains the existing direct-C descriptor/parser smoke test. The C target,
module map, shim, and vendored sources have not been changed by the BLE integration.
The existing C debug build can report `DEBUG` macro-redefinition warnings.

## CLI

```sh
# No Bluetooth hardware or authorization required.
swift run shearwater-cli scan --dummy
swift run shearwater-cli download --dummy --output /tmp/dummy-dives
swift run shearwater-cli decode --product Teric examples/divelogs/teric.bin

# Real device: enable its Bluetooth transfer mode first.
swift run shearwater-cli scan --timeout 10
swift run shearwater-cli download --product Teric --limit 1 --output /tmp/teric-dives

# Select a device explicitly if several are found.
swift run shearwater-cli download --product "Perdix AI" --device <UUID-from-scan>

# After a complete download, reuse the newest fingerprint for incremental sync.
swift run shearwater-cli download --product Teric --fingerprint <hex-from-previous-download>
```

The product must match the dive computer; `dctool list-shearwater` lists C product
names. Advertisements identify the Shearwater service, not a reliable exact model.
Only descriptors advertising BLE support can be connected by this transport.
`scan` waits for its timeout and returns all matches. `download` scans again and
chooses the sole device, or the one selected by `--device`. Ctrl-C cancels and closes.

For the Petrel 2, manually re-enter Bluetooth transfer mode before the next CLI
connection after a connected download session. Do not assume it will remain
available for another run after `close()`. Scanning alone does not open a session.

Each run creates a new directory beneath `--output` (default `dives`) with raw
`dive-NNN-<fingerprint>.bin` files and `download.json`. JSON includes the descriptor,
device information, parsed dives, and raw bytes/fingerprints encoded as base64.
CLI fingerprints are hexadecimal. Empty incremental downloads also produce JSON.
Existing run directories are not overwritten.

`--limit` is intended for bounded testing. A result with `limitReached == true`
may omit older dives. Do not save its latest fingerprint as a complete-history
sync checkpoint; finish a full download first. A fingerprint absent from the
computer's manifest causes C to download all available dives.

## App integration

Add the `LibDiveComputer` library product to your app target, then inject either
transport through the same interface:

```swift
import LibDiveComputer

@MainActor
func downloadDives(simulated: Bool) async throws -> DiveDownload {
    let transport: any DiveComputerTransport = simulated
        ? DummyDiveComputerTransport()
        : CoreBluetoothDiveComputerTransport()

    let descriptor = try DiveComputerDescriptor.shearwater(product: "Teric")
    let devices = try await transport.scan(timeout: 10)
    guard let discovery = devices.first else {
        throw DiveComputerError("No dive computer found")
    }
    // In a multi-device app, let the user select a discovery here.
    let device = try await transport.connect(discovery, descriptor: descriptor)
    do {
        let result = try await device.download(options: .init())
        await device.close()
        return result
    } catch {
        await device.close()
        throw error
    }
}
```

Keep the transport while scanning and the device until `close()` completes. One
transport manages one active connection. C work runs on a serial worker queue so
it cannot block Bluetooth delegates or the app's main actor. Concurrent downloads
on a device are rejected. Cancel the Swift task to interrupt a transfer; reconnect
after cancellation. Always close after success or failure.

For progress, call `download(options:progress:)`. The callback is `@Sendable` and
may run off the main actor; hop to `MainActor` before updating UI. `current` and
`maximum` are C progress units, not a promised byte or dive count; C can revise the
maximum as it reads the manifest. `downloadedDives` counts completed logs.

Add `NSBluetoothAlwaysUsageDescription` to the **host app's** Info.plist. Sandboxed
macOS apps also need the Bluetooth hardware entitlement
`com.apple.security.device.bluetooth`. The CLI embeds its own usage description;
allow the CLI/terminal host in macOS Bluetooth privacy settings if prompted.
The dummy transport never creates a CoreBluetooth central.

## Dummy devices and fixtures

`DummyDiveComputer()` is directly usable as `any DiveComputerDevice`, including
outside a UI. Its default single dive is the bundled Teric fixture, decoded with
the real C parser. It supports progress, cancellation, closed-state errors,
limits, and incremental fingerprints. The default device is explicitly named
`Dummy Teric` during simulated discovery.

For more logs or another supported model, supply matching raw fixtures in
newest-to-oldest order:

```swift
let fixture = try DummyDiveFixture.bundledTeric()
let dummy = try DummyDiveComputer(
    descriptor: .shearwater(product: "Teric"),
    fixtures: [fixture],
    delayMilliseconds: 250,
    failureAfterDives: nil
)
let result = try await dummy.download()
await dummy.close()
```

Use `DummyDiveFixture(rawData:fingerprint:)` for your own captures. Set
`failureAfterDives: 0` to simulate an immediate transfer failure, or a higher
number to fail after that many completed dives. An empty fixture array simulates
an empty computer. `DummyDiveComputerTransport(makeDevice:)` injects custom dummy
configurations into the same discovery/connection UI.

The simulator exercises app behavior and C parsing. A separate scripted BLE
session in the tests exercises the real C driver, including SLIP/BLE packets,
manifest filtering, decompression, device events, cancellation, and parsing. It
is a test fixture, not a second production protocol implementation.

## API scope and data

The public C API enumerates and downloads dives in one operation. This wrapper
therefore exposes `download`, rather than recreating the previous Swift driver's
separate manifest/selected-log protocol. Device information arrives during the
C download and is included in its result. No live telemetry or device settings
API is implemented.

Models expose raw data, opaque fingerprints, date/time, duration, depth, gases,
tanks, and time-series depth/temperature/pressure/decompression values. Sample
timestamps are **milliseconds**, depths **meters**, pressures **bar**, and gas
fractions are **0...1**. Tank indices match the parser's tank array. Dates retain
wall-clock components and an optional UTC offset; unknown time zones are not
silently converted to UTC. Unexposed C fields remain recoverable from `rawData`.

If an app already owns BLE discovery, it can use `BLECustomStream` and
`CBackedDiveComputer.open(descriptor:stream:)` directly. Use `.notificationPackets`
for Shearwater; `.byteStream` preserves the original exact-length stream behavior.
Deliver one `receive` call per notification and call `finish` on disconnect.
The C device owns and closes the stream. A `BLEStreamSession` implementation must
serialize its protocol operations and allow `close` to wake pending operations
from another thread. Authentication IOCTLs remain unsupported.

## Repository layout

- `libdivecomputer/`: vendored C implementation and existing shim/module map.
- `Sources/LibDiveComputer/`: Swift stream, C device/parser wrappers, Bluetooth, and dummy device.
- `Sources/dctool/`: original direct-C parser diagnostic.
- `Sources/ShearwaterCLI/`: scan/download/decode CLI.
- `Tests/`: parser, stream, C protocol integration, dummy lifecycle, and CLI argument tests.
- `examples/divelogs/teric.bin`: source fixture. An identical 36 KB copy is bundled
  under `Sources/LibDiveComputer/Resources` so dummy devices work in consuming apps.
- `docs/task.md`: current work handoff and hardware-validation next steps.

## Validation status

The macOS build, 22 offline tests, dummy CLI scan/download/incremental sync,
byte-identical exports, a Swift 6 consuming package, and the iOS Simulator library
build pass.

Physical validation on a **Shearwater Petrel 2 (firmware 97)** passed on
2026-09-09: BLE discovery, connection, notification setup, a one-dive C-backed
download, parsing, export, and session closure. The 26,368-byte downloaded log
contained 627 samples and three gas mixes; independent `dctool` decoding matched
the Swift summary. Raw file and JSON bytes were identical. No C or Swift binding
changes were needed during this hardware check.

Full-history/incremental transfers and interruption behavior still need hardware
validation. Other Shearwater BLE models remain unverified on physical devices.
On unexpected characteristic layouts, the transport reports discovered
UUIDs/properties and fails instead of choosing an ambiguous role.
