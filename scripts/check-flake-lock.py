#!/usr/bin/env python3
"""Reject machine-local sources in committed flake locks."""

import argparse
import json
import sys
from pathlib import Path


def local_sources(lock):
    for name, node in sorted(lock["nodes"].items()):
        for field in ("original", "locked"):
            source = node.get(field, {})
            url = source.get("url", "")
            scheme, colon, _ = url.partition(":")
            local_url = bool(url) and (
                not colon or scheme.lower().rsplit("+", 1)[-1] in {"file", "path"}
            )
            if source.get("type") == "path" or local_url:
                yield f"{name}.{field}: local input is not fetchable from a clean checkout"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lockfiles", nargs="+", type=Path)
    rejected = False
    for path in parser.parse_args().lockfiles:
        for reason in local_sources(json.loads(path.read_text(encoding="utf-8"))):
            print(f"{path}: {reason}", file=sys.stderr)
            rejected = True
    return int(rejected)


if __name__ == "__main__":
    raise SystemExit(main())
