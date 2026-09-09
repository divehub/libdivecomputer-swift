# Upstream C dependency

`libdivecomputer/` is a Git submodule of
<https://github.com/libdivecomputer/libdivecomputer>. The parent repository pins
an exact commit; builds never advance it automatically.

Current pin: `2a3711b2d113b92827de55515e4e46b34214df60`, committed 2026-09-03
("Add average depth support for the Mares computers"). This was upstream's
default-branch (`master`) tip on 2026-09-09. The version remains `0.10.0-devel`;
this is a development revision, not the older `v0.9.0` release tag.

## Checkout and build

```sh
git clone --recurse-submodules git@github.com:divehub/libdivecomputer-swift.git
cd libdivecomputer-swift
python3 scripts/update-c-headers.py --check
swift build
swift test
```

For an existing clone, run `git submodule update --init --recursive` after
pulling a parent revision that changes the pin. CI must also initialize the
submodule. SwiftPM's Git dependency checkout does this automatically; a local
path dependency such as DivePlanner uses the checkout already on disk. Source
archives need the submodule contents supplied separately.

When moving an already-built local consumer from the old snapshot layout to
this layout, run `swift package clean` in that consumer if SwiftPM retains the
old C include paths. The DivePlanner validation required this one-time refresh.

## Header integration

The C target uses explicit upstream source paths and excludes Windows resource,
Windows serial, and USB/HID implementation files on the current Apple build path.
No upstream source files or generated files are modified during a Swift build.

`Sources/Clibdivecomputer/include/libdivecomputer/` contains relative links to
upstream's public `.h` files plus a tracked generated `version.h`. SwiftPM exports
this include root to Swift and C consumers, including nested
`<libdivecomputer/...>` includes. SwiftPM generates the Clang module map.

`python3 scripts/update-c-headers.py` updates those links and renders the version
header from the pinned `configure.ac` and `version.h.in`. It removes stale header
links when upstream removes a header. `--check` verifies the checked-in output
without modifying files. Consumers need no generator or Autoconf step.

## Updating the pin

```sh
git -C libdivecomputer fetch origin
git -C libdivecomputer log --oneline HEAD..origin/master
git -C libdivecomputer checkout --detach origin/master
python3 scripts/update-c-headers.py
python3 scripts/update-c-headers.py --check
swift build
swift test
git -C libdivecomputer status --short
git add libdivecomputer Sources/Clibdivecomputer/include
```

Review the upstream diff before accepting the new pin, update this document's
revision, and validate a fresh recursive clone and independent package consumers.
The final submodule status must be clean. Preserve the upstream license. Keep
wrapper-specific adaptations outside upstream instead of maintaining a fork.

## Changes from the previous snapshot

The old snapshot was `9f114e9ac1afa5dc45b0b687ffcbe00bddf2ca55`. The update adds
Perdix 3 support in C, changes Shearwater model detection to read the model ID
directly, and changes BLE packet limits/framing. The scripted Teric test now
answers the model-ID request. Perdix 3 uses a different service and V2 framing;
layer 2 recognizes its descriptor but still reports that transfer profile as
unsupported. It cannot be selected as an override on the existing V1 profile.

Upstream also incorporates parser/device fixes and merges Frog into the OSTC3
backend, removing its deprecated standalone header. It adds location samples;
the changed parsers now report locations through samples instead of the location
field. Layer 1 exposes the updated upstream API. Layer 2's public Swift API is
unchanged.

## Verification

Passed on 2026-09-09:

- `swift build` and 35 package tests, in both this checkout and a fresh recursive
  clone of a temporary Git snapshot of the staged changes.
- SwiftPM Git-dependency resolution initialized the submodule automatically for
  independent raw-C-in-Swift, Swift 6 high-level, and C-language consumers. Each
  built and ran; the C consumer exercised nested includes and the version API.
- The header generator detected stale generated data and missing/obsolete links,
  restored the expected headers, and left the fresh clone and submodule clean.
- Fresh-clone library Xcode build for iOS 15 Simulator.
- DivePlanner's 112 tests after clearing its stale local dependency build plan.
- DivePlanner's iOS Simulator Xcode build using the updated local package.
- Dummy CLI download and offline decoding of all 14 previously downloaded Petrel
  logs. Every direct C summary still matches the saved JSON (5,816 samples total).

Evidence:

- `/tmp/libdc-submodule-build.log`, `/tmp/libdc-submodule-test.log`
- `/tmp/libdc-submodule-fresh-build.log`, `/tmp/libdc-submodule-fresh-test.log`
- `/tmp/libdc-submodule-consumer-RawCheck.log`, `/tmp/libdc-submodule-consumer-SwiftCheck.log`, `/tmp/libdc-submodule-consumer-CCheck.log`
- `/tmp/libdc-submodule-ios15.log`, `/tmp/diveplanner-submodule-test.log`, `/tmp/diveplanner-submodule-ios.log`
- `/tmp/libdc-submodule-redecode-verification.json`
- `/tmp/libdc-submodule-check-path.txt` locates the temporary clone/consumer repos.
  The temporary validation commit is not on the working branch.

The supported build path remains Apple BLE/custom-stream use; Windows serial,
Windows resources, and USB/HID implementation builds are not covered here.
Existing C `DEBUG` macro-redefinition warnings remain.

Physical results in [Petrel 2 evidence](testing/petrel2-hardware.md) used the old
`9f114e9` snapshot. Offline re-decoding alone does not validate the updated wire
protocol; no physical connection was attempted during the conversion itself.

Before that physical run, the user reported a `DISCONNECT` screen at the end of
the earlier downloads. A subsequent wrapper-only
[shutdown fix](testing/petrel2-shutdown.md) keeps the link alive briefly after C
sends its final command. The submodule pin and upstream C sources are unchanged.

A subsequent user-prepared full download with this pin and the shutdown fix
passed: all 14 dives match the previous export exactly, and independent C
decoding agrees. See the [physical run](testing/petrel2-shutdown.md#physical-full-history-check).
The user confirmed clean exit without `DISCONNECT`. A separately prepared
incremental run with the new pin remains pending.
