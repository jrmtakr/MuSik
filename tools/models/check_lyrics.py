"""The converter carries on when one of its own steps fails, so check that every part is there and a sensible size."""
import json, sys
from pathlib import Path

root = Path(sys.argv[1])
least_mb = {"AudioEncoder": 300, "TextDecoder": 60, "MelSpectrogram": 0}
for part, least in least_mb.items():
    folder = root / f"{part}.mlmodelc"
    if not (folder / "coremldata.bin").exists():
        sys.exit(f"::error::{part} is missing")
    size = sum(f.stat().st_size for f in folder.rglob("*") if f.is_file()) / 1e6
    print(f"{part}: {size:.0f} MB")
    if size < least:
        sys.exit(f"::error::{part} is only {size:.0f} MB")
json.loads((root / "generation_config.json").read_text())
