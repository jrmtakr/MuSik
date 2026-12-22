"""Converts one part of a merged Hugging Face Whisper model for WhisperKit. Runs on the cloud's Linux machines:
keeping the largest weights exact doubles the model's size in memory while converting, too much for its free Macs.

  convert_lyrics.py AudioEncoder|TextDecoder|MelSpectrogram <model folder> <output folder>

Also saves a sample input and the answer it should give. finish_lyrics.py compiles and checks it on a Mac.
"""
import faulthandler
import functools
import os
import sys
import tempfile
from pathlib import Path

part, source, dest = sys.argv[1], Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve()
faulthandler.dump_traceback_later(300, repeat=True)   # the log then shows what a slow run was busy with
os.chdir(tempfile.mkdtemp())
os.symlink(source, "lyrics-src")
dest.mkdir(exist_ok=True)

import numpy as np
import torch
from argmaxtools import _sdpa, compress, test_utils
from tests import test_audio_encoder, test_text_decoder
from whisperkit import audio_encoder, text_decoder
from whisperkit.compress import palettize

torch.set_grad_enabled(False)
torch.jit.trace = functools.partial(torch.jit.trace, check_trace=False)
# 6 bits per weight, with the largest weights (about 1%) kept exact: about 725 MB, works from iOS 17. On 240 English
# test clips (v63) this got 19.4% of words wrong, the same as the uncompressed model; plain 6 bits got 20.9%.
BITS = 6
compress.palettize.SPARSE_OUTLIER_DECOMPOSITION = True
compress.sparse_outlier.OUTLIER_NUM_STD = 3.0
compress.palettize.PALETTIZATION_GROUP_SIZE = None
palettize.TEST_BATCH_SIZE = 1
# What the converter uses for each part by default.
audio_encoder.SDPA_IMPL = _sdpa.SplitHeadsQ
text_decoder.SDPA_IMPL = _sdpa.Cat

if part == "MelSpectrogram":
    test_audio_encoder.TEST_WHISPER_VERSION = "lyrics-src"
    mel = test_audio_encoder.TestWhisperMelSpectrogram
    test_utils.CoreMLTestsMixin.setUpClass = classmethod(lambda cls: None)   # runs the model, which needs a Mac
    mel.setUpClass()
    model = test_utils._create_coreml_model(mel.test_torch_model, mel.test_torch_inputs, mel.test_output_names)
    outputs, inputs, answer = mel.test_output_names, test_utils._create_coreml_inputs(mel.test_torch_inputs), mel.test_torch_output
else:
    kind, outputs = {
        "AudioEncoder": (palettize.WhisperAudioEncoderPalettizer, ["encoder_output_embeds"]),
        "TextDecoder": (palettize.WhisperTextDecoderPalettizer, test_text_decoder.TEST_OUTPUT_NAMES)}[part]
    kind.default_dtype = torch.float32
    p = kind(model_version="lyrics-src", cache_dir="cache")
    p.compute_divergence = lambda **k: 0.0   # a measurement that isn't used here
    p.create_recipe_with_forced_nbits([BITS])
    p.apply_recipe_torch(BITS, restore=False)
    p.convert_current_model_to_coreml(outputs)
    inputs, answer = p.sample_coreml_data, p.model(**p.torch_jit_trace_data)[0]
    p.model = None
    p.apply_recipe_coreml(BITS)
    model = p.coreml_model
model.save(str(dest / f"{part}.mlpackage"))
np.savez(dest / f"{part}.npz", answer=answer.float().numpy(), output=outputs[0], **{f"in_{k}": v for k, v in inputs.items()})
