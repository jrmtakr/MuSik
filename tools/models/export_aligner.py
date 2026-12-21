"""Converts the trained MMS_FA timing model (best_mms_fa.pt) to Core ML and checks it against the original.

Usage: export_aligner.py <best_mms_fa.pt> <out.mlpackage> <test.wav, 16 kHz mono>
"""
import sys
import wave

import coremltools as ct
import numpy as np
import torch
import torchaudio

WINDOW = 960_000  # 60 s at 16 kHz, as in ForcedAligner.swift
FRAMES, CLASSES = 2_999, 28


class Wrapper(torch.nn.Module):
    def __init__(self, model):
        super().__init__()
        self.model = model

    def forward(self, waveform):
        return torch.log_softmax(self.model(waveform)[0], dim=-1)


ckpt, out, test_wav = sys.argv[1:4]
model = torchaudio.pipelines.MMS_FA.get_model(with_star=False)
model.load_state_dict(torch.load(ckpt, map_location="cpu", weights_only=True))
wrapper = Wrapper(model.float().eval()).eval()

with wave.open(test_wav) as w:
    assert (w.getframerate(), w.getnchannels(), w.getsampwidth()) == (16_000, 1, 2), "test audio must be 16 kHz mono 16-bit"
    pcm = np.frombuffer(w.readframes(WINDOW), dtype=np.int16).astype(np.float32) / 32768
audio = np.zeros((1, WINDOW), dtype=np.float32)
audio[0, : len(pcm)] = pcm
x = torch.from_numpy(audio)

with torch.no_grad():
    want = wrapper(x).numpy()
    traced = torch.jit.trace(wrapper, x, check_trace=False)
assert want.shape == (1, FRAMES, CLASSES), want.shape

converted = ct.convert(
    traced,
    inputs=[ct.TensorType(name="waveform", shape=(1, WINDOW))],
    outputs=[ct.TensorType(name="log_probs")],
    convert_to="mlprogram",
    compute_precision=ct.precision.FLOAT16,
    minimum_deployment_target=ct.target.iOS17,
    compute_units=ct.ComputeUnit.CPU_ONLY,
)
converted.save(out)
got = converted.predict({"waveform": audio})["log_probs"].astype(np.float32)
spoken = slice(0, len(pcm) // 320)
same = float((got[0, spoken].argmax(-1) == want[0, spoken].argmax(-1)).mean())
diff = float(np.abs(np.exp(got[0, spoken]) - np.exp(want[0, spoken])).mean())
print(f"Same best letter in {same:.2%} of frames; mean probability difference {diff:.5f}")
if not np.isfinite(got).all() or same < 0.98:
    sys.exit("::error::The converted timing model doesn't match the original")
