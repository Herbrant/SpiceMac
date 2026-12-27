#!/usr/bin/env python3
"""Checks that every string of the app is in the catalog, translated, and still used.

Run after a Debug build: the compiler lists the strings it found in the .stringsdata files.
Usage: check-localization.py [derived data folder]
"""

import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
derived = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build/DerivedData"
sources = {path.stem for path in (ROOT / "App").rglob("*.swift")}

used = set()
for path in derived.glob("**/MetalSpice.build/**/*.stringsdata"):
    if path.stem in sources:
        for entries in json.loads(path.read_text())["tables"].values():
            used.update(entry["key"] for entry in entries)
if not used:
    sys.exit("No strings found: build the app first.")

catalog = json.loads((ROOT / "App/Resources/Localizable.xcstrings").read_text())["strings"]
translated = {key for key, value in catalog.items() if "it" in value.get("localizations", {})}
problems = [f"missing translation: {key!r}" for key in sorted(used - translated)]
problems += [f"unused: {key!r}" for key in sorted(catalog.keys() - used)]
print("\n".join(problems) or f"{len(used)} strings, all translated.")
sys.exit(bool(problems))
