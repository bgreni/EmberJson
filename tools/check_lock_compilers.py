#!/usr/bin/env python3
"""Assert `pixi.lock` names exactly one Mojo compiler version.

emberserde is a prebuilt mojo-forge package that requires one exact Mojo
compiler, so the `mojo`, `mojo-compiler` and `emberserde` pins in `pixi.toml`
have to move together.

    pixi run check_lock_compilers
"""

import re
import sys

LOCKFILE = "pixi.lock"
COMPILER = re.compile(r"/mojo-compiler-([^/-]+)-[^/]+\.conda")


def main() -> int:
    with open(LOCKFILE) as f:
        versions = sorted(set(COMPILER.findall(f.read())))

    if len(versions) == 1:
        print(f"{LOCKFILE}: one Mojo compiler: {versions[0]}")
        return 0

    if not versions:
        print(f"{LOCKFILE}: no mojo-compiler packages found", file=sys.stderr)
        return 1

    print(f"{LOCKFILE}: mixes Mojo compilers:", file=sys.stderr)
    for version in versions:
        print(f"  mojo-compiler {version}", file=sys.stderr)
    print(
        "Move the Mojo and emberserde pins in pixi.toml together.",
        file=sys.stderr,
    )
    return 1


if __name__ == "__main__":
    sys.exit(main())
