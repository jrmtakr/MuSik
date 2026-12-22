"""Checks the converted parts against the answers the trained model gave, and compiles them for the phone. Needs a Mac.

  finish_lyrics.py <converted folder> <output folder>
"""
import subprocess
import sys
from pathlib import Path

import coremltools as ct
import numpy as np

source, dest = Path(sys.argv[1]), Path(sys.argv[2])
dest.mkdir(exist_ok=True)
for part in ("MelSpectrogram", "TextDecoder", "AudioEncoder"):
    package, sample = source / f"{part}.mlpackage", np.load(source / f"{part}.npz")
    model = ct.models.MLModel(str(package), compute_units=ct.ComputeUnit.CPU_ONLY)
    got = model.predict({k[3:]: sample[k] for k in sample.files if k.startswith("in_")})[str(sample["output"])]
    want, got = sample["answer"].astype(np.float64).ravel(), got.astype(np.float64).ravel()
    assert want.shape == got.shape, f"{part}: {want.shape} {got.shape}"
    match = 20 * np.log10(np.abs(want).max() / (np.sqrt(np.mean((want - got) ** 2)) + 1e-10))
    print(f"{part} matches the trained model to {match:.1f} dB")
    if not match > 35:   # the converter's own limit
        sys.exit(f"::error::{part} doesn't match the trained model closely enough")
    del model
    subprocess.run(["xcrun", "coremlcompiler", "compile", str(package), str(dest)], check=True, stdout=subprocess.DEVNULL)
