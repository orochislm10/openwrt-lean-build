#!/usr/bin/env python3
"""Find selected packages whose required packages are not selected.

"make defconfig" does not select what a package names in EXTRA_DEPENDS, so the
build would only fail hours later, when the packages are put in the image.
Usage: check-deps.py LEDE_DIR [EXTRA_PACKAGE...]   (extra ones count as selected)
"""
import pathlib
import re
import sys


def selected(config):
    return set(re.findall(r"^CONFIG_PACKAGE_([^=\s]+)=y$", config, re.M))


def provided(info, chosen):
    names = set(chosen)
    current = None
    for line in info.splitlines():
        if line.startswith("Package: "):
            current = line[9:].strip()
        elif line.startswith("Provides: ") and current in chosen:
            names.update(p.split("=")[0].lstrip("@") for p in line[10:].split())
    return names


def extra_depends(makefile):
    text = makefile.replace("\\\n", " ")
    out = set()
    for value in re.findall(r"^\s*(?:LUCI_)?EXTRA_DEPENDS\s*[:+]?=(.*)$", text, re.M):
        if "$" in value:
            continue
        for part in value.split(","):
            name = re.match(r"\s*([A-Za-z0-9_.+-]+)", part)
            if name:
                out.add(name[1])
    return out


def main():
    root = pathlib.Path(sys.argv[1])
    chosen = selected((root / ".config").read_text()) | set(sys.argv[2:])
    have = provided((root / "tmp/.packageinfo").read_text(errors="replace"), chosen)
    bad = checked = 0
    for base in ("package", "feeds"):
        for makefile in (root / base).glob("**/Makefile"):
            name = makefile.parent.name
            if name not in chosen:
                continue
            checked += 1
            for need in sorted(extra_depends(makefile.read_text(errors="replace")) - have):
                print(f"::error::{name} needs {need}, which is not selected")
                bad += 1
    print(f"checked {checked} recipes, {bad} missing")
    return 1 if bad or not checked else 0


if __name__ == "__main__":
    sys.exit(main())
