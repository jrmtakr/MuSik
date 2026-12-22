"""How much does each compression level cost? Transcribes English test clips (songs the model never trained on) with the
live lyrics model, squeezed in different ways. Only reads the training folder. Writes compression_test.txt."""
import json
import random
import re
import sys
from pathlib import Path


import compare_phone as c

HERE = Path(__file__).parent
CLIPS = 240


def trimmed(ws):
    """Cuts runaway repetition to 3 rounds, like the app."""
    out = []
    for w in ws:
        out.append(w)
        for n in range(1, 13):
            if len(out) >= 4 * n and all(out[-n:] == out[-(k + 1) * n:-k * n] for k in range(1, 4)):
                del out[-n:]
                break
    return out


def kmeans(flat, levels):
    import torch
    sample = flat[torch.randint(flat.numel(), (min(flat.numel(), 200_000),), device=flat.device)].sort().values
    spread = torch.quantile(sample[:: max(1, len(sample) // 100_000)], torch.linspace(0, 1, levels, device=flat.device))
    centers = (spread + torch.linspace(sample[0], sample[-1], levels, device=flat.device)) / 2
    for _ in range(40):
        index = torch.bucketize(sample, (centers[1:] + centers[:-1]) / 2)
        total = torch.zeros(levels, device=flat.device).index_add_(0, index, sample)
        count = torch.zeros(levels, device=flat.device).index_add_(0, index, torch.ones_like(sample))
        centers = torch.where(count > 0, total / count.clamp(min=1), centers).sort().values
    return centers


def squeeze(model, encoder_bits, decoder_bits, group=0, keep=0.0):
    """group: a separate set of values per that many rows. keep: share of the largest weights left exact."""
    import torch
    size = 0
    with torch.no_grad():
        for name, p in model.named_parameters():
            bits = encoder_bits if "encoder." in name.replace("encoder_attn", "") else decoder_bits
            if name == "proj_out.weight":
                continue  # shares its weights with the word table
            if bits >= 16 or p.numel() < 2048 or p.dim() < 2:
                size += p.numel() * 2
                continue
            exact = p.detach().float()
            parts = exact.split(group) if group and p.shape[0] > group else [exact]
            new = []
            for part in parts:
                flat = part.flatten()
                normal = flat
                if keep:
                    limit = flat.abs()[torch.randint(flat.numel(), (200_000,), device=flat.device)].quantile(1 - keep)
                    big = flat.abs() > limit
                    normal = flat[~big]
                centers = kmeans(normal, 2 ** bits)
                value = centers[torch.bucketize(flat, (centers[1:] + centers[:-1]) / 2)]
                if keep:
                    value = torch.where(big, flat, value)
                new.append(value.view_as(part))
                size += 2 ** bits * 2
            p.copy_(torch.cat(new).to(p.dtype))
            size += p.numel() * (bits / 8 + (keep * 2 + 1 / 8 if keep else 0))
    return size / 1e6


def main():
    import soundfile as sf
    import torch
    training = Path(sys.argv[1])
    live = json.loads((training / "runs" / "current.json").read_text(encoding="utf-8-sig"))
    folder = training / live["whisper"]["model"]
    rows = [json.loads(line) for line in (training / "data" / "eval.jsonl").open(encoding="utf-8")]
    rows = [r for r in rows if r.get("language", "en") == "en" and r.get("source") == "vocals" and c.words(r.get("text", ""))]
    random.Random(1).shuffle(rows)
    rows = rows[:CLIPS]

    clips = []
    for r in rows:
        audio, _ = sf.read(training / r["audio"], dtype="float32")
        clips.append(audio.mean(axis=1) if audio.ndim > 1 else audio)
    truth = [c.words(re.sub(r"<\|[^>]*\|>|\([^)]*\)", " ", r["text"])) for r in rows]
    processor, model = c.load(folder)
    saved = {k: v.detach().cpu().clone() for k, v in model.state_dict().items()}
    lines = [f"{folder.parent.name}, {len(rows)} English clips from {len({r['song'] for r in rows})} songs", ""]
    exact = None
    for label, how in [("exact (as on the PC)", None),
                       ("6 bits (now on the phone)", dict(encoder_bits=6, decoder_bits=6)),
                       ("6 bits, separate values per 16 rows", dict(encoder_bits=6, decoder_bits=6, group=16)),
                       ("6 bits, largest 1% exact", dict(encoder_bits=6, decoder_bits=6, keep=0.01)),
                       ("6 bits listening, 8 bits writing", dict(encoder_bits=6, decoder_bits=8)),
                       ("8 bits listening, 6 bits writing", dict(encoder_bits=8, decoder_bits=6)),
                       ("8 bits", dict(encoder_bits=8, decoder_bits=8))]:
        model.load_state_dict(saved)
        torch.manual_seed(0)
        size = squeeze(model, **how) if how else 1618
        texts = []
        with torch.no_grad():
            for i in range(0, len(clips), 8):
                features = processor.feature_extractor(clips[i:i + 8], sampling_rate=16000, return_tensors="pt").input_features
                ids = model.generate(features.to(model.device, dtype=model.dtype), task="transcribe", language="en",
                                     max_new_tokens=220, return_timestamps=True)
                texts += [trimmed(c.words(re.sub(r"\([^)]*\)", " ", t))) for t in processor.batch_decode(ids, skip_special_tokens=True)]
        exact = exact or texts
        total = sum(map(len, truth))
        wrong = sum(c.differences(t, x) for t, x in zip(truth, texts)) / total
        moved = sum(c.differences(e, x) for e, x in zip(exact, texts)) / max(1, sum(map(len, exact)))
        lines.append(f"{label:<38}{size:6.0f} MB   words wrong {wrong:6.1%}   differs from exact {moved:6.1%}")
        print(lines[-1], flush=True)
        HERE.joinpath("compression_test.txt").write_text("\n".join(lines), encoding="utf-8")
    HERE.joinpath("compression_test.txt").write_text("\n".join(lines + ["", "finished"]), encoding="utf-8")


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    try:
        main()
    except Exception:
        import traceback
        HERE.joinpath("compression_test.txt").write_text(traceback.format_exc(), encoding="utf-8")
        raise
