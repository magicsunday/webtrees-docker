#!/usr/bin/env python3
"""Prepare Composer audits for the versions the images actually ship."""

from __future__ import annotations

import argparse
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def matrix() -> list[dict[str, str]]:
    """Return one audit cell for each catalogue entry and edition."""
    rows = json.loads((ROOT / "dev/versions.json").read_text(encoding="utf-8"))
    cells: list[dict[str, str]] = []
    versions: set[tuple[str, str]] = set()
    for row in rows:
        webtrees, php = row["webtrees"], row["php"]
        if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", webtrees):
            raise ValueError(f"Invalid webtrees release: {webtrees!r}")
        if not re.fullmatch(r"[0-9]+\.[0-9]+", php):
            raise ValueError(f"Invalid PHP minor: {php!r}")
        if (webtrees, php) in versions:
            raise ValueError(f"Duplicate catalogue entry: {webtrees} / {php}")
        versions.add((webtrees, php))
        line, _, _ = webtrees.rpartition(".")
        for edition in ("core", "full"):
            cells.append({
                "webtrees": webtrees,
                "php": php,
                "edition": edition,
                "file": f"composer-{edition}-{line}.json",
            })
    if not cells:
        raise ValueError("The catalogue contains no audit cells")
    files = {path.name for path in (ROOT / "setup").glob("composer-*.json")}
    if {cell["file"] for cell in cells} != files:
        raise ValueError("The catalogue and setup Composer manifests do not agree")
    return cells


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("matrix")
    manifest = commands.add_parser("manifest")
    manifest.add_argument("edition")
    manifest.add_argument("webtrees")
    manifest.add_argument("php")
    args = parser.parse_args()
    cells = matrix()
    if args.command == "matrix":
        print(json.dumps({"include": cells}, separators=(",", ":")))
        return

    for cell in cells:
        if (cell["edition"], cell["webtrees"], cell["php"]) == (
            args.edition, args.webtrees, args.php,
        ):
            source = ROOT / "setup" / cell["file"]
            data = json.loads(source.read_text(encoding="utf-8"))
            if "fisharebest/webtrees" not in data["require"]:
                raise ValueError(f"{source.name} does not require webtrees")
            data["require"]["fisharebest/webtrees"] = args.webtrees
            data.setdefault("config", {}).setdefault("platform", {})["php"] = args.php + ".0"
            print(json.dumps(data, indent=4))
            return
    parser.error("The requested audit cell is not in the catalogue")


if __name__ == "__main__":
    main()
