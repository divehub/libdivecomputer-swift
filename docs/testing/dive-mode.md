# Recorded dive mode for persistent logbooks

The Swift `DiveLog.mode` field exposes `DC_FIELD_DIVEMODE` as optional `DiveMode`:
`freedive`, `gauge`, `openCircuit`, `closedCircuit` or `semiClosed`. Unsupported
parser fields or unrecognized C enum values remain nil. Neither missing samples
nor the absence of setpoints imply open circuit.

This is a parser/result addition only. `Clibdivecomputer` remains a thin upstream
C exposure; app storage, annotations, deduplication and synchronization ownership
remain in DivePlanner. No transport, shutdown timing, automatic reconnect policy
or C submodule changes were made.

Validation on 2026-09-09:

- `swift build`: passed.
- `swift test`: 41 tests passed, zero failures.
- The bundled Teric fixture reports open circuit in direct parsing, dummy
  downloads and the scripted real C-driver BLE callback path.
- JSON round-trip retains mode; a previous JSON document without the optional
  mode field decodes with nil and preserves every other field.
- Existing shutdown settling and protocol cleanup tests continue to pass.

No physical device was connected for this addition. The prior Petrel 2 shutdown
verification remains in [petrel2-shutdown.md](petrel2-shutdown.md); future connected
runs require a separately user-prepared transfer session.
