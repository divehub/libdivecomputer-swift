#!/usr/bin/env python3
"""Expose upstream public headers and generate version.h without modifying upstream."""

import argparse
import os
from pathlib import Path
import re


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Fail if the tracked headers are stale")
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    upstream = root / "libdivecomputer"
    configure = upstream / "configure.ac"
    if not configure.exists():
        parser.error("Initialize upstream first: git submodule update --init --recursive")
    text = configure.read_text()
    values = {}
    for part in ("major", "minor", "micro", "suffix"):
        match = re.search(r"m4_define\(\[dc_version_" + part + r"\],\[([^\]]*)\]\)", text)
        if not match:
            parser.error(f"Cannot read upstream dc_version_{part}; review configure.ac")
        values["DC_VERSION_" + part.upper()] = match[1]
    version = ".".join(values["DC_VERSION_" + part] for part in ("MAJOR", "MINOR", "MICRO"))
    if values["DC_VERSION_SUFFIX"]:
        version += "-" + values["DC_VERSION_SUFFIX"]
    values["DC_VERSION"] = version
    generated = (upstream / "include/libdivecomputer/version.h.in").read_text()
    for key, value in values.items():
        generated = generated.replace("@" + key + "@", value)
    if re.search(r"@[A-Z_]+@", generated):
        parser.error("Unresolved substitutions in version.h.in; review the upstream template")
    output = root / "Sources/Clibdivecomputer/include/libdivecomputer/version.h"
    # SwiftPM exports this include directory to downstream C/Swift consumers.
    # Relative links keep all upstream headers available, including their nested
    # <libdivecomputer/...> includes, without copying or editing upstream files.
    source_headers = upstream / "include/libdivecomputer"
    expected_links = {
        header.name: os.path.relpath(header, output.parent)
        for header in source_headers.glob("*.h") if header.name != "version.h"
    }
    if not expected_links:
        parser.error("No upstream public headers found")
    stale = []
    for name, target in expected_links.items():
        link = output.parent / name
        if link.is_symlink() and os.readlink(link) == target:
            continue
        stale.append(name)
        if not args.check:
            output.parent.mkdir(parents=True, exist_ok=True)
            if link.is_symlink():
                link.unlink()
            elif link.exists():
                parser.error(f"Refusing to replace a regular file: {link}")
            link.symlink_to(target)
    for link in output.parent.glob("*.h"):
        if link.is_symlink() and link.name not in expected_links:
            stale.append(link.name)
            if not args.check:
                link.unlink()
    if args.check:
        if stale or not output.exists() or output.read_text() != generated:
            parser.error("Public headers are stale; run python3 scripts/update-c-headers.py")
        print(f"{len(expected_links)} public header links and version {version} match upstream")
    else:
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(generated)
        print(f"Updated {len(expected_links)} public header links and version {version}")


if __name__ == "__main__":
    main()
