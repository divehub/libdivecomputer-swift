# Two-layer library and BLE integration plan

Approved, 2026-09-09. Implementation follows the slices below; current progress
and the hardware gate are tracked in `docs/task.md`.

Ownership clarified after review: the host app owns the central and shared
scan/connect lifecycle. Layer 2 exposes discovery rules and an attached device
session. It does not own a default central or implement a second general scanner.

## Recommended boundary

Keep the two existing SwiftPM library products. The work is to make their public
boundaries explicit and complete the higher-level discovery/session API.

| Product / consumer | Owns |
| --- | --- |
| `Clibdivecomputer` — layer 1 | Vendored C library, headers/module map, C descriptors, device/protocol/parser APIs, and custom-stream C APIs. |
| `LibDiveComputer` — layer 2 | Swift device catalog, BLE service filters and identification helpers, attached protocol-session lifecycle, C stream adaptation, downloads/parsing, typed results/errors/events, and dummy devices. |
| DivePlanner | `CBCentralManager` and its delegate, shared scanning and BLE connection lifecycle, presentation models, scanner UI, selection/favorites, navigation, persistence, sync checkpoints, and reconnect policy. |

`dctool` continues to consume layer 1. The scan/download CLI and DivePlanner
consume layer 2. The CLI is another host and owns its own central/scanner. There
is no additional package or dependency on LibDNA.

Keep the current C build wiring unless a demonstrated issue requires a change.
Remove layer 2's `@_exported import Clibdivecomputer` and audit its public surface
for C pointers/status types. Keep the C bridge internal; callers needing raw C
explicitly import layer 1. Retain useful Swift domain data such as dive samples,
gas mixes, device information, raw logs, and opaque fingerprints. These are
library results, not app presentation models.

## What exists today

- The products already exist in [Package.swift](../../Package.swift).
- The current transport performs a real Shearwater service-filtered scan, but
  returns a batch after a timeout and requires the caller to select a C product.
- C-backed downloads, parsing, stream cancellation, and dummy devices already
  exist. Preserve their behavior and existing offline protocol tests.
- The README records a successful one-dive physical Petrel 2 test. Full-history
  and incremental hardware validation are still pending.
- DivePlanner already separates its app-owned central from LibDNA's attached
  sensor session. Its scanner view consumes app-owned snapshots. Its central
  currently drops advertisement metadata and runs delegates on a background
  queue; this package currently uses a main-queue central. Integration must
  account for both facts.

## Discovery rules in layer 2; scanning in the host

Introduce a small BLE profile registry and a classifier in `LibDiveComputer`.
The registry supplies scan service UUIDs and protocol-specific transport rules.
Build descriptor candidates from the bundled C catalog, using
`dc_descriptor_filter(..., DC_TRANSPORT_BLE, name)` where available. Do not copy
libdc-swift's complete hand-maintained product/model table.

The discovery pipeline makes that division explicit:

1. The host scanner reads the selected library's advertised service UUIDs and
   calls its own central's scan operation.
2. The host preserves identifier, advertised local name, peripheral name, RSSI,
   service UUIDs, and relevant service/manufacturer data from each advertisement.
3. A library identification helper normalizes UUIDs and intersects profile/family
   evidence with the C descriptor name filters. It returns candidates and an
   explicit identification/support state without starting a scan or connection.
4. The host emits and updates discovery records by identifier. Its shared UI
   handles selection, fresh scans, RSSI presentation, cancellation, and timeout.
5. The host connects the selected peripheral and passes it, with identification
   context, to the library session. The session resolves the driver and verifies
   the GATT layout before reporting readiness to download.

Use the UUIDs and transport details in the referenced
[BLEManager.swift](/Users/lucus/Projects/libdc-swift/Sources/LibDCSwift/BLEManager.swift)
as implementation references, audited against this checkout's C support. Cover
Shearwater, Heinrichs Weikamp, Mares, Cressi, Suunto EON, Pelagic, Scubapro,
Divesoft, Halcyon, Seac, and generic Nordic UART discovery rules where applicable.
Track recognition separately from an implemented transfer profile and from
physical validation. A C descriptor with the BLE flag alone does not establish
that its Swift transport, authentication, or IOCTL needs are supported.

Rules that need explicit coverage:

- **DNA and Divesoft share `0000fcef-0000-1000-8000-00805f9b34fb`.** This service
  alone must not classify an oxygen analyzer as a Freedom. Combine name/family
  evidence and available protocol-specific advertisements; unresolved shared
  service advertisements must not be auto-connected as dive computers.
- Generic Nordic UART is also insufficient evidence by itself. Prefer a known
  vendor-specific service when both are present, including Cressi's service.
- Exclude known firmware-update services from protocol-service selection.
- C name filters can match a family rather than one exact model. A `Petrel`
  advertisement does not reliably distinguish Petrel from Petrel 2. Use a
  family-level opening strategy only where the C driver demonstrably supports
  it, then use the C-reported model. Preserve candidates/explicit override for
  unresolved cases; never silently choose the first catalog match.
- Handle missing names and UUID short/long forms. An unnamed device with a shared
  service remains unresolved; a distinctive supported profile can provide
  stronger evidence without a name.
- Do not connect during scanning just to identify a device: that can consume a
  Petrel transfer session.
- Reference-only Perdix 3 and experimental Suunto Nautic/Ocean entries must not
  imply working downloads with this pinned C version.

The first working transfer profile remains Shearwater. Broader recognition can
land with the registry; additional transfers become enabled profile by profile
after their characteristic, framing, authentication, and IOCTL requirements are
implemented and checked. Report a typed unsupported-profile result where needed.

## Central and session ownership

The app owns `CBCentralManager`, its `CBCentralManagerDelegate`, scan scheduling,
connection attempts, timeouts, cancellation, disconnect events, and reconnect
policy. Keep these operations behind the app's existing
`BluetoothCentralManaging` abstraction and share them across both features.

This matches the actual LibDNA integration: the app-level
`OxygenAnalyzerBluetoothManager` receives the app's central abstraction, but
`DNASensorSession` receives only an already-connected `CBPeripheral`.

Use the same distinction for dive computers:

- An app-level `DiveComputerManager` composes the shared central abstraction with
  a library protocol session. It may expose the combined feature API to the UI.
- Layer 2's `DiveComputerSession` attaches to an already-connected peripheral.
  It owns GATT protocol setup, the `CBPeripheralDelegate`, the custom stream,
  and the C device. It does not take over the central delegate or start scans.
- The app forwards link loss to the session so blocked C operations are woken
  promptly. Detach closes protocol resources; the app cancels the physical link.
  The app coordinates these steps on teardown and setup failure.
- The CLI implements the same host responsibilities in its executable target,
  using the library's registry/classifier and attached session.
- Define callback queue ownership at the session boundary. Marshal BLE
  operations appropriately and keep blocking C work on its serial worker.
  Do not assume callbacks from the app central arrive on the main actor.

Passing a bare central into the library would not by itself establish delegate,
scan, or connection ownership. This design instead injects the app's central
abstraction into the app coordinator and passes the connected peripheral across
the library boundary. No library-owned central backend is needed.

Use one central owner for a given workflow. Honor the app central's current
single-connection constraint; reject conflicting operations rather than silently
disconnecting an analyzer. Simultaneous multi-device coordination is a separate
feature, not a prerequisite for sharing the scanner UI.

## Shared scan interface and library API

The generic scan/lifecycle interface belongs in the app, building on
`BluetoothCentralManaging`. Use a small app-owned discovery-profile adapter with
service UUIDs and an advertisement-matching function. One adapter calls LibDNA's
advertisement API; another calls LibDiveComputer's discovery helpers. Neither
library needs to depend on the other or conform to an app-defined protocol.

Conceptual shape; these names are proposed, not implemented APIs:

```swift
// Library: device-specific rules, without scan ownership.
DiveComputerDiscoveryRules.serviceUUIDs
DiveComputerDiscoveryRules.identify(advertisement: ...)

// App: the same scanner/coordinator for either device profile.
scanner.scan(profile: oxygenAnalyzerProfile, timeout: ...)
scanner.scan(profile: diveComputerProfile, timeout: ...)

// After the app central reports a successful connection:
// LibDNA already exposes this method.
sensorSession.attach(to: peripheral)
// Proposed layer-2 entry point; waits for dive-protocol readiness.
try await diveSession.attach(to: peripheral, identification: ...)
```

The profile adapter maps library results into app-owned discovery records. Keep
UUID tables and dive-driver matching in the library. A UUID list is the initial
radio filter; classification handles shared-service ambiguity. If a screen needs
both categories, the app can scan their UUID union and evaluate both profiles,
preserving ambiguity instead of assigning a category by first match.

Keep the vocabulary close to the analyzer integration: scanning, discovered
devices, Bluetooth availability, connecting, ready, disconnecting, disconnected,
and failure. Distinguish the BLE link being connected from the dive session
being ready to download.

Responsibilities of the proposed contracts:

- App scanner: streaming `scan(profile:timeout:)`, `stopScan()`, and an explicitly
  unbounded scan option, using the same implementation for both profiles.
- App central/coordinator: connect/disconnect, Bluetooth availability and link
  state, authorization/power errors, connection timeouts, and link events.
- Library discovery helpers: service filters, supported-profile information,
  descriptor candidates, and explicit unsupported/ambiguous results.
- Library session: attach/detach, readiness and protocol events, setup timeout,
  typed C failures, and existing `download(options:progress:)` with Swift results.
  Preserve fingerprints, raw bytes, units, timestamps, and C progress semantics.
- Session attachment uses automatic driver resolution where sufficient, with
  an optional descriptor override for unresolved or diagnostic cases.

State subscriptions must support multiple observers without consuming each
other's events. The app starts each scan fresh and ends it on cancellation/stop.
Both host and session use generation/session tokens to ignore late callbacks,
and make close/detach idempotent. The host constructs the central lazily, not
while SwiftUI builds its tabs.

Preserve existing device/download behavior while migrating the CLI. Retire the
library's central-owning transport and update its README examples as an explicit
API migration; retaining it indefinitely would contradict the ownership rule.
Document affected callers, including those using the C re-export or public C
bridge internals.
Do not increase the current iOS 15/macOS 12 minimums merely for API convenience.

## Shared UI without UI models in the library

In DivePlanner, adapt both integrations to a small app-owned discovery and
connection interface. Reuse `BluetoothDeviceScannerView` and its snapshot model;
share scan/selection/lifecycle implementation behind that interface, rather than
only making two independent implementations expose similar methods.
Parameterize its currently analyzer-specific accessibility identifiers.

Analyzer readings/calibration and dive downloads remain separate feature
operations. Keep RSSI display buckets, favorites, sorting, localized text,
SwiftData models, stored-device records, navigation, and import/checkpoint policy
in the app. Do not bring over libdc-swift's singleton, `StoredDevice`,
`DiveDataViewModel`, UserDefaults persistence, or view-facing published state.

Reconnect policy also stays in the app. The analyzer's current automatic retry
must not become a default for Petrel 2: it requires the user to re-enter Bluetooth
mode after a connected session. No background BLE behavior is added implicitly.

## Implementation slices

1. **Library boundaries and contracts.** Audit public API and direct C consumers;
   establish Swift discovery-rule/result and session/state/error types. Remove the C re-export,
   hide bridge internals, and preserve the C build. Move shared protocols/models
   out of the dummy implementation file.
2. **Session and host separation.** Extract attach/detach session behavior and
   move central ownership/scanning into the CLI host. Preserve
   notification readiness, packet boundaries, write flow control, cancellation,
   and queue behavior; keep the current CLI working with the new session API.
3. **Registry and identification.** Add the classifier, service filters,
   candidate/support reporting, and automatic Shearwater driver resolution.
   Use these helpers in the CLI's scanner/download workflow; keep `--device`
   selection and make `--product` an override when identification is sufficient.
   Broader transfer profiles can follow without blocking the app integration.
4. **Dummy parity.** Supply dummy sessions and configurable simulated discovery
   scenarios from layer 2. App/CLI adapters feed these into their shared scanner
   and connection interface without creating a physical central. Cover RSSI
   updates, Bluetooth state, connection/setup failures, disconnects, and delays.
   Retain real C parser fixtures and existing full/incremental/limit/cancellation
   behavior. Simulation must not require fabricating a `CBPeripheral`.
5. **DivePlanner integration.** Preserve advertisement metadata in the app central,
   add discovery-profile adapters and the package dependency, share the app scanner implementation,
   and wire real/dummy dive sessions into a minimal scan/connect/download flow.
   Keep app persistence/import decisions outside the package and preserve the
   analyzer lifecycle and its existing tests.
6. **Physical verification.** After offline checks pass, ask the user to prepare
   Petrel 2. Verify the revised scan/connect/download path, full-history transfer,
   and then incremental transfer in separately prepared BLE sessions.

## Verification and completion criteria

- Run `swift build` and `swift test`; retain the existing C descriptor/parser,
  custom stream, scripted C protocol, dummy, and CLI coverage.
- Add focused tests for UUID normalization, DNA/Freedom and Nordic UART ambiguity,
  C family/model resolution, missing names, unsupported profiles, duplicate
  advertisements, fresh scans, stop/cancellation, and late callbacks.
- Exercise both CLI and app host integrations, callback queue dispatch,
  notification readiness, concurrent subscriptions, connection/setup errors,
  disconnect during download, and repeated close/detach.
- Verify library construction and discovery matching never create a central or
  start a scan, and session attachment leaves central-delegate ownership intact.
- Run dummy CLI scan, full download, bounded download, and fingerprint resume;
  preserve the rule that a limited result is not a complete-history checkpoint.
- Check independent layer-1 and layer-2 consumers, a Swift 6 consumer, and an iOS
  Simulator build, preserving package deployment targets.
- In DivePlanner, test both adapters against the common app contract. Use the
  existing native XCUITest infrastructure for real UI workflows with injected
  devices; use fast unit tests for classifier/state-machine permutations.
- Hardware completion is separate: other manufacturers remain explicitly
  unverified until tested, even when scripted/profile checks pass.

This phase is successful when the app uses one shared scan/lifecycle
implementation with either device profile, can substitute dummy sessions and
discoveries, selects dive computers without maintaining UUID/product tables, and
downloads through C via the attached session. The app imports only layer 2 for
that workflow and owns every physical central it uses.

## Implementation references

- Host [CLI transport](../../Sources/ShearwaterCLI/CLIBluetoothTransport.swift),
  [stream](../../Sources/LibDiveComputer/BLECustomStream.swift), and
  [C descriptor filters](../../libdivecomputer/src/descriptor.c).
- DivePlanner [central](../../../DivePlanner/DivePlanner/Shared/Bluetooth/BluetoothCentralManager.swift),
  [scanner view](../../../DivePlanner/DivePlanner/Shared/Bluetooth/BluetoothDeviceScannerView.swift),
  and [analyzer adapter](../../../DivePlanner/DivePlanner/Features/Analyzer/OxygenAnalyzerBluetoothManager.swift).
- DivePlanner's [BLE lifecycle guidance](../../../DivePlanner/docs/memories/analyzer-swiftui-ble-lifecycle.md).
- LibDNA's checked-out `DNASensorSession` and `DNASensorAdvertisement` were inspected
  as the protocol-session reference; its checkout location is build-generated.
