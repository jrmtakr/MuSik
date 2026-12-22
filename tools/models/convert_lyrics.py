"""Converts one half of a merged Hugging Face Whisper model for WhisperKit. Runs on a Mac (the cloud Macs do it).

  convert_lyrics.py AudioEncoder|TextDecoder <model folder> <output folder>

The halves run on separate Macs: keeping the largest weights exact doubles the model's size in memory while converting.
"""
import argparse
import faulthandler
import os
import shutil
import sys
import tempfile
from pathlib import Path

part, source, dest = sys.argv[1], Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve()
assert part in ("AudioEncoder", "TextDecoder")
faulthandler.dump_traceback_later(300, repeat=True)   # the log then shows what a slow run was busy with
os.chdir(tempfile.mkdtemp())
os.symlink(source, "lyrics-src")   # the converter builds folder names from this, so it must be a short relative name

import coremltools as ct
from argmaxtools import test_utils
from argmaxtools.compress.palettize import Palettizer
from tests import test_audio_encoder, test_text_decoder
from whisperkit.compress import palettize

# Leave out measurements that aren't used here. The converter still compares its result with the original model.
Palettizer.compute_divergence = lambda *a, **k: 0.0
Palettizer.restore_pristine_model = lambda self: None
palettize.TEST_BATCH_SIZE = 1
test_utils.TEST_COMPUTE_UNIT = ct.ComputeUnit.CPU_ONLY

# 6 bits per weight, with the largest weights (about 1%) kept exact: about 725 MB, works from iOS 17. On 240 English
# test clips (v63) this got 19.4% of words wrong, the same as the uncompressed model; plain 6 bits got 20.9%.
args = argparse.Namespace(
    test_model_version="lyrics-src", persistent_cache_dir="out", allowed_nbits=[6], force_recipe_nbits=True,
    outlier_decomp=True, palettization_group_size=None, palettizer_tests=True, disable_default_tests=True,
    disable_token_timestamps=False, context_prefill_tests=False, test_seq_len=None,
    melspectrogram_tests=True, sdpa_implementation="SplitHeadsQ" if part == "AudioEncoder" else "Cat")
(test_audio_encoder if part == "AudioEncoder" else test_text_decoder).main(args)

found = list(Path("out/compression_artifacts", part, "lyrics-src").glob("*.mlmodelc"))
if len(found) != 1:
    sys.exit(f"::error::{part} was not made, or did not match the original closely enough")
shutil.copytree(found[0], dest / f"{part}.mlmodelc")
if part == "AudioEncoder":
    shutil.copytree("out/MelSpectrogram.mlmodelc", dest / "MelSpectrogram.mlmodelc")
    for name in ("config.json", "generation_config.json"):
        shutil.copy(source / name, dest)
