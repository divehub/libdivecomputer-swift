# LibDiveComputer

A Swift interface to the upstream C libdivecomputer for iOS 15+ and macOS 12+.
Device protocols, downloads, decompression, and dive parsing stay in C. The host
app owns its Bluetooth central, scanning, and connections; this package owns
discovery rules, attached protocol sessions, Swift results, and simulation. This replaces
the protocol/parser rewrite in `../divehub.ai/libdivecomputer-swift`.

The initial connection path supports **Shearwater BLE** using its serial service.
Other C descriptors remain available for parsing. Raw custom-stream APIs are
available through the C library product.
USB integration is outside this package's current scope.

## Library products

- **`Clibdivecomputer`** exposes the C headers and APIs through SwiftPM. `dctool`
  uses this layer directly; upstream C sources are compiled without local patches.
- **`LibDiveComputer`** exposes Swift discovery rules, attached real/dummy sessions,
  downloads, and parsed data. It neither creates a `CBCentralManager` nor owns
  scanning or link connections. It does not re-export the C module.

The CLI owns its central in the executable target. An app can share its existing
central/scanner between this library and other BLE protocols, such as LibDNA.

## Build and test

`libdivecomputer/` is a Git submodule pinned to upstream commit
`2a3711b2d113b92827de55515e4e46b34214df60` (2026-09-03), the latest default-branch
commit checked on 2026-09-09. Its development version is `0.10.0-devel`.

Clone with `git clone --recurse-submodules`, or initialize an existing checkout
as shown below. SwiftPM initializes submodules for Git package dependencies;
local path dependencies require the developer's checkout to be initialized.
The wrapper tracks public header links and generated `version.h` under
`Sources/Clibdivecomputer/include/`, leaving the submodule clean. See
[upstream maintenance](docs/upstream.md) for updates and header generation.

```sh
git submodule update --init --recursive
python3 scripts/update-c-headers.py --check
swift build
swift test
swift run dctool list-shearwater
swift run dctool decode-shearwater --product Teric examples/divelogs/teric.bin
```

`dctool` remains the direct-C descriptor/parser smoke test. SwiftPM builds the
submodule's C sources and exports the wrapper's public include directory.
The existing C debug build can report `DEBUG` macro-redefinition warnings.

## CLI

```sh
# No Bluetooth hardware or authorization required.
swift run shearwater-cli scan --dummy
swift run shearwater-cli download --dummy --output /tmp/dummy-dives
swift run shearwater-cli decode --product Teric examples/divelogs/teric.bin

# Real device: enable its Bluetooth transfer mode first.
swift run shearwater-cli scan --timeout 10
swift run shearwater-cli download --limit 1 --output /tmp/test-dives

# Select a device explicitly if several are found.
swift run shearwater-cli download --device <UUID-from-scan>

# After a complete download, reuse the newest fingerprint for incremental sync.
swift run shearwater-cli download --device <UUID-from-scan> --fingerprint <hex-from-previous-download>
```

The CLI identifies the BLE profile automatically; `--product` is an optional
Shearwater opening-descriptor override (`dctool list-shearwater` lists names).
Advertisements can identify a family without proving an exact model. The
Shearwater C driver obtains the actual device model during download and the C
parser uses that information. A `Petrel` advertisement uses the BLE-capable
Petrel 2 opening descriptor; it does not imply a distinct exact-model detection.

`scan` waits for its timeout and prints recognized devices with their support
state. Other registered families can be recognized but currently report an
unsupported transfer profile. `download` scans again and chooses the sole device,
or the one selected by `--device`. Unsupported/ambiguous profiles fail before a
connection is attempted. A renamed device exposing the distinct Shearwater
service can use an explicit valid `--product` override; an override cannot bypass
a conflicting or shared-service identity. Ctrl-C cancels and closes.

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

Add the `LibDiveComputer` product to your app. The host central remains the sole
owner of `CBCentralManagerDelegate`, scanning, connection timeouts, and link
cancellation. After connecting a selected peripheral, attach its library session:

```swift
import CoreBluetooth
import Foundation
import LibDiveComputer

@MainActor
func downloadDives(
    from peripheral: CBPeripheral,
    advertisement: DiveComputerAdvertisement,
    callbackQueue: DispatchQueue
) async throws -> DiveDownload {
    let identification = try DiveComputerDiscoveryRules.identify(advertisement: advertisement)
    let session = DiveComputerSession()
    do {
        try await session.attach(to: peripheral, identification: identification,
                                 callbackQueue: callbackQueue)
        let result = try await session.download()
        await session.close()
        return result
    } catch {
        await session.close()
        throw error
    }
}
```

The caller connects before this function and cancels the BLE link after it
returns or throws. `callbackQueue` must be the queue used by that central's
callbacks; it defaults to `.main` only for hosts that actually use that queue.
The session owns the peripheral delegate and GATT protocol, not the central.
Keep the session alive throughout the operation. For a longer-lived app session:

- Subscribe to `events` (each subscriber gets its own stream and current state).
- Wait for attachment to finish before downloading; link connection and protocol
  readiness are separate states.
- Forward physical link loss immediately with `session.linkDidDisconnect()`.
- Use `detach()` for immediate teardown/cancellation; call `await close()` to
  await resource cleanup. Idle `close()` lets C send its shutdown command before
  closing the stream, with up to 500 ms of settling time after the final BLE
  write. The host must await this before cancelling the physical link. This
  delay is best effort; it is not a device acknowledgement.

### Setting the device clock

Call `try await session.syncTime()` while the session is `ready` to write the
host's current time and time zone (or `syncTime(to:timeZone:)` for explicit
values). The state is `syncingTime` meanwhile and returns to `ready`. The C driver
chooses the register: Shearwater Teric stores UTC plus the UTC offset; other
Shearwater models store local wall time. A device that rejects the write throws
`DiveComputerError` with code `.unsupported` and stays ready; other failures end
the session like a failed download. The CLI equivalent is
`shearwater-cli sync-time [--device <UUID>]` (`--dummy` for offline testing).

C work runs on a serial worker queue. Concurrent downloads are rejected. Cancel
the Swift task to interrupt a transfer; the resulting session must be closed and
reattached before further work. No automatic reconnect policy lives in the library.

### Discovery and shared app scanning

`DiveComputerDiscoveryRules.serviceUUIDs` provides CoreBluetooth scan filters;
`serviceUUIDStrings` is the Foundation-only equivalent. The host's generic scanner
preserves advertisement names, advertised/overflow service UUIDs, RSSI, service
data, and manufacturer data, then calls `identify(advertisement:)` or
`discovery(advertisement:)`. Repeated advertisements update the same identifier.
These helpers never scan or connect.

Identification returns profile IDs, C descriptor candidates, a safe opening
descriptor when available, and `supported`, `unsupported`, `ambiguous`, or
`unrecognized`. UUIDs are normalized, vendor services take precedence over generic
UART, and firmware-update services are not scan targets. Recognition covers the
registry in [DiveComputerDiscovery.swift](Sources/LibDiveComputer/DiveComputerDiscovery.swift);
working transfers currently remain Shearwater only. Additional profiles need
characteristic/framing/authentication support and their own validation.

**UUID matching alone is not device identification:** DNA analyzers and Divesoft
Freedom share FCEF. The classifier also uses C name filters and protocol-service
evidence, keeping unresolved shared services ambiguous. Apps should use small
profile adapters around each library's filters/helpers and share their actual
scanner and connection implementation. App snapshots, favorites, UI state,
persistence, and sync checkpoint policy remain in the app.

For progress, call `download(options:progress:)`. The callback is `@Sendable` and
may run off the main actor; hop to `MainActor` before updating UI. `current` and
`maximum` are C progress units, not a promised byte or dive count; C can revise the
maximum as it reads the manifest. `downloadedDives` counts completed logs.

Add `NSBluetoothAlwaysUsageDescription` to the **host app's** Info.plist. Sandboxed
macOS apps also need the Bluetooth hardware entitlement
`com.apple.security.device.bluetooth`. The CLI embeds its own usage description;
allow the CLI/terminal host in macOS Bluetooth privacy settings if prompted.
The library and dummy sessions never create a CoreBluetooth central.

## Garmin FIT logs

Upstream libdivecomputer has no Garmin driver. `GarminFITParser.parse(data:)` or
`parse(fileURL:)` decodes a Garmin Descent activity `.fit` file into the same
`DiveLog` model, using Garmin's FIT SDK (Apple platforms only), with source
`.garminFIT`. A bailout shows as each sample's `mode`. Transfer from the watch is
not part of this package; hosts import files the user exports. The default fingerprint is the FIT file ID (creation time,
then serial number). Unused paired tank transmitters are omitted.

## Dummy devices and fixtures

`DummyDiveComputer()` is directly usable as `any DiveComputerDevice`, including
outside a UI. Its default single dive is the bundled Teric fixture, decoded with
the real C parser. It supports progress, cancellation, closed-state errors,
limits, and incremental fingerprints. The app simulator labels its default device `Dummy Teric`.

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
an empty computer.

`DummyDiveComputerConfiguration` supplies simulated advertisement/RSSI values,
initial Bluetooth availability, setup delay/error, download delay/failure, and
optional fixtures. Hosts feed those values into their normal scanner/link
interface. `DummyDiveComputerSession.attach(configuration:)` uses the same
`DiveComputerSessionProviding` operations and state stream as the real session,
without a fabricated `CBPeripheral`:

```swift
let configuration = DummyDiveComputerConfiguration()
let discovery = try configuration.discovery()
let session = DummyDiveComputerSession()
try await session.attach(configuration: configuration)
let result = try await session.download()
await session.close()
```

The session APIs are main-actor isolated; use these examples in a main-actor async
context. Host simulators control scan timing and link events, including forwarding
simulated disconnections with `linkDidDisconnect()`.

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

`DiveLog` ([DiveLog.swift](Sources/LibDiveComputer/DiveLog.swift)) is a Swift
type with no C values in it. Units: time **seconds**, depth **meters**, pressure
**bar**, temperature **°C**, gas fractions and CNS **0...1**. Anything a computer
may not record is optional, including tank pressures. It carries:

- `source`: `.libdivecomputer(descriptor)` or `.garminFIT`, the format of
  `rawData`. `DiveLog.decode(rawData:source:fingerprint:)` parses stored bytes
  again, and `source.fileExtension` (`bin`/`fit`) names a file for them. A download
  records the descriptor of the model the device reported, not the opening
  descriptor, so a re-parse matches the download's; for logs stored without a
  source, use `descriptor.resolved(model: deviceInfo.model)`.
- Dive fields: date/time, duration, depths, dive mode, deco model and gradient
  factors, start location, salinity, surface pressure, temperatures, gases
  (`GasUsage`) and tanks.
- Samples: depth, temperature, tank pressures, gas, circuit `mode`, setpoint,
  PPO2 per sensor, CNS, `deco` status (`DecoKind`), time to surface, remaining
  bottom time, heart rate, bearing, location and events.

Dates keep wall-clock components and an optional UTC offset; unknown time zones
are not converted to UTC. `GasUsage` and `DecoKind` encode as names and also
decode the integer codes earlier versions wrote, so apps' stored JSON stays
readable. Earlier `DiveLog` JSON itself (CLI `download.json`) does not decode;
parse its raw files again instead.

## API migration

The previous `CoreBluetoothDiveComputerTransport`, `DiveComputerTransport`, and
`DummyDiveComputerTransport` APIs have been retired. Use host-owned scanning and
connections plus `DiveComputerSession` / `DummyDiveComputerSession` instead.
`BLECustomStream`, `CoreBluetoothPeripheralSession`, and `CBackedDiveComputer` are
now implementation details. Raw C clients explicitly import `Clibdivecomputer`;
Swift apps import only `LibDiveComputer`. Authentication IOCTLs and USB integration
are outside the current high-level transport support.

## Repository layout

- `libdivecomputer/`: pinned, unmodified upstream C submodule.
- `Sources/Clibdivecomputer/include/`: public header links and generated version header.
- `scripts/update-c-headers.py`: refresh/check the public header integration after upstream updates.
- `Sources/LibDiveComputer/`: Swift stream, C device/parser wrappers, Bluetooth, and dummy device.
- `Sources/dctool/`: original direct-C parser diagnostic.
- `Sources/ShearwaterCLI/`: scan/download/decode CLI.
- `Tests/`: parser, stream, C protocol integration, dummy lifecycle, and CLI argument tests.
- `examples/divelogs/teric.bin`: source fixture. An identical 36 KB copy is bundled
  under `Sources/LibDiveComputer/Resources` so dummy devices work in consuming apps.
- `docs/task.md`: current work handoff and hardware-validation next steps.

## Validation status

The submodule conversion and update to `2a3711b` are tracked in
[upstream maintenance](docs/upstream.md). The physical results below used the
earlier `9f114e9` snapshot; the new upstream Shearwater protocol changes require
a separately prepared physical regression check.

The two-layer implementation passed 34 package tests, dummy CLI full/limited/
incremental exports, independent C and Swift 6 consumers, and an iOS 15 simulator
library build. DivePlanner passed 112 app tests plus focused native simulator
workflows. Current results and remaining hardware checks are recorded in
[docs/task.md](docs/task.md).

Physical validation of the refactored CLI/attached-session path on a
**Shearwater Petrel 2 (firmware 97)** passed on 2026-09-09: automatic discovery,
connection, notification setup, a complete C-backed download, parsing, export,
and CLI completion. The user subsequently reported a `DISCONNECT` error on the
Petrel's screen; graceful device-side shutdown was not verified. The
[shutdown fix](docs/testing/petrel2-shutdown.md) subsequently passed a full
download with the updated C library, and the user confirmed clean exit without
`DISCONNECT`.
All 14 logs (253,696 raw bytes; 5,816 samples) matched their
JSON bytes and independent `dctool` summaries. A separately prepared incremental
run using checkpoint `6A9D3EDE` returned zero new logs as expected. No C or
build-wiring changes were needed. See [hardware evidence](docs/testing/petrel2-hardware.md).

Incremental transfers containing new logs, interruption behavior, and
DivePlanner's physical host path still need hardware validation. Other Shearwater BLE models remain unverified on physical devices.
On unexpected characteristic layouts, the transport reports discovered
UUIDs/properties and fails instead of choosing an ambiguous role.
