# AGENTS.md

Guidance for AI agents working in this repository.

## Working Rules

- Keep this file thin. It should describe how agents work in this repo; project overview, libdivecomputer architecture, and device-family details belong in `README.md` or focused docs.
- Check the working tree before editing. The user may have uncommitted Swift package, C shim, vendored libdivecomputer, or build-output changes in progress.
- Read `docs/task.md` at the start of each work session when it exists. Use it as the current task handoff, not as a permanent project guide.
- Read `README.md` for the project overview, repository layout, and development commands when those details matter.
- Keep behavior stable unless the task explicitly asks for a behavior change.
- Prefer focused changes in the folder that owns the behavior.
- Preserve the existing Swift Package and C shim style. Add or adjust tests near the behavior being changed when tests exist.
- Treat `libdivecomputer/` as an upstream Git submodule. Keep it clean; prefer wrapper or build integration changes unless the task requires patching upstream C sources. Follow `docs/upstream.md` when updating its pin.
- Keep the first integration path scoped to BLE/custom-stream support. Do not add USB support unless the user explicitly asks for it.

## Task State

Use `docs/task.md` to track the current work slice across agent sessions when the file exists. Keep it short and update it as part of the slice:

- `Current Slice`: short name plus a one- or two-sentence description of the active work.
- `Status`: exactly one of `WORKING`, `BLOCKED`, or `COMPLETE`.
- `Next Slices`: ordered list of follow-up slices.

When the current slice is finished, update `Status` to `COMPLETE`. If progress is blocked by missing information, unavailable tooling, or an external failure, update it to `BLOCKED` and note the blocker in `Current Slice`. When the user asks to continue to the next slice, move the first item from `Next Slices` into `Current Slice`, remove it from `Next Slices`, and reset `Status` to `WORKING`.

## Project Memory

Durable project memories live in `docs/memories/` when that directory exists. Read a memory when its description matches the task, and add or update one when the user corrects an agent, the team resolves a major technical difficulty, or a repeated project-specific pattern becomes clear.

## Verification

- Run `swift build` for Swift package, module-map, shim, C build-setting, or wrapper API changes.
- Run `swift test` when tests exist or when adding tests.
- Run `python3 scripts/update-c-headers.py --check` when changing the upstream pin or C header integration.
- For changes that touch vendored libdivecomputer C sources, also run the narrowest compile or package build that exercises those files and explain any unsupported platform paths.
- If generated or build output changes are intentional, explain why and include only files that belong in source control.
