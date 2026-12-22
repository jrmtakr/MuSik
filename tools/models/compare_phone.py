"""Compares the models on the phone with the ones on this PC, on exactly the same audio and hints.

The phone transcribes 3 English songs and sends what its model was given and what it wrote. The original model then
does the same here. Only reads the training folder; songs stay on the home network and are deleted afterwards.
Started by "Compare Phone And PC.cmd"."""
import io
import re
import sys
import time
import wave
from pathlib import Path

import numpy as np
import requests

from upload_models import version_name

HERE = Path(__file__).parent
ADDRESS = HERE / "phone_address.txt"
REPORT = HERE / "phone_vs_pc_report.txt"
HEAT = ["normal", "slightly warm", "hot", "very hot"]
CLOSE, OK = 0.05, 0.12  # share of words that differ


def words(text: str) -> list[str]:
    return re.sub(r"[^\w\s']", " ", text.lower().replace("\u2019", "'")).split()


def without_loops(text: list[str]) -> list[str]:
    """Both models sometimes get stuck repeating a phrase. Counting every repeat would drown the real differences, so
    a phrase of up to 8 words said more than 4 times in a row counts twice."""
    out, i = [], 0
    while i < len(text):
        for size in range(1, 9):
            phrase, count = text[i:i + size], 1
            while len(phrase) == size and text[i + count * size:i + (count + 1) * size] == phrase:
                count += 1
            if count > 4:
                out += phrase * 2
                i += count * size
                break
        else:
            out.append(text[i])
            i += 1
    return out


def differences(a: list[str], b: list[str]) -> int:
    row = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        previous, row[0] = row[0], i
        for j, y in enumerate(b, 1):
            previous, row[j] = row[j], min(row[j] + 1, row[j - 1] + 1, previous + (x != y))
    return row[-1]


def phone_address() -> str:
    saved = ADDRESS.read_text().strip() if ADDRESS.exists() else ""
    if saved:
        try:
            requests.get(f"{saved}/debug/modelcheck.json", timeout=8).raise_for_status()
            print(f"Found the phone at {saved}")
            return saved
        except requests.RequestException:
            print(f"The phone doesn't answer at {saved}.")
    typed = input(f"Phone address shown on the app's Wi-Fi page{f' [{saved}]' if saved else ''}: ").strip() or saved
    match = re.fullmatch(r"(?:https?://)?([0-9A-Za-z.-]+)(?::(\d+))?/?", typed)
    if not match:
        sys.exit("That doesn't look like an address such as http://192.168.1.50:8080")
    address = f"http://{match[1]}:{match[2] or 8080}"
    ADDRESS.write_text(address)
    return address


def phone_report(address: str) -> dict:
    try:
        requests.get(f"{address}/debug/modelcheck/start", timeout=15).raise_for_status()
    except requests.RequestException:
        sys.exit("Couldn't reach the phone. Open the Wi-Fi page in the app, keep the screen on, and use the same Wi-Fi.")
    print("The phone is transcribing 3 English songs. Keep the app open and the screen on.")
    done, quiet_since = -1, time.time()
    while True:
        time.sleep(5)
        try:
            report = requests.get(f"{address}/debug/modelcheck.json", timeout=15).json()
            quiet_since = time.time()
        except requests.RequestException:
            if time.time() - quiet_since > 180:
                sys.exit("Lost the phone for 3 minutes. Open the app again and restart this.")
            continue
        if len(report["songs"]) != done:
            done = len(report["songs"])
            print(f"  {done} of 3 songs done")
        if report["state"] == "done":
            return report
        if report["state"] != "running":
            sys.exit(f"The phone says: {report['state']}")


def original_model(training: Path, variant: str) -> Path:
    wanted = variant.removeprefix("musejrm-lyrics-")
    for weights in (training / "runs").glob("turbo-lyrics-v*/merged/model.safetensors"):
        if (wanted + "-").startswith(version_name(weights, weights.parent.parent) + "-"):
            return weights.parent
    sys.exit(f"The original of {variant} isn't in the training folder any more, so there's nothing to compare with.")


def load(folder: Path):
    import torch
    from transformers import WhisperForConditionalGeneration, WhisperProcessor
    processor = WhisperProcessor.from_pretrained(folder)
    model = None
    if torch.cuda.is_available():
        try:
            model = WhisperForConditionalGeneration.from_pretrained(folder, torch_dtype=torch.float16).to("cuda")
        except torch.cuda.OutOfMemoryError:
            torch.cuda.empty_cache()
            print("The graphics card is busy with training, so this runs on the processor (slower).")
    if model is None:
        model = WhisperForConditionalGeneration.from_pretrained(folder, torch_dtype=torch.float32)
    model.eval()
    model.generation_config.forced_decoder_ids = None
    tok = processor.tokenizer
    brackets = {ids[0] for text in ("(", ")", " (", " )", "((", "))", " ((", "),", ").")
                if len(ids := tok(text, add_special_tokens=False).input_ids) == 1}
    model.generation_config.suppress_tokens = [t for t in model.generation_config.suppress_tokens if t not in brackets]
    return processor, model


def transcribe(processor, model, audio: np.ndarray, hint: list[int]) -> str:
    import torch
    tok = processor.tokenizer
    features = processor.feature_extractor([audio], sampling_rate=16000, return_tensors="pt").input_features
    extra = {}
    if hint:
        ids = [tok.convert_tokens_to_ids("<|startofprev|>")] + hint
        extra["prompt_ids"] = torch.tensor(ids, device=model.device)
    with torch.no_grad():
        out = model.generate(features.to(model.device, dtype=model.dtype), task="transcribe", language="en",
                             max_new_tokens=220, return_timestamps=True, **extra)[0].tolist()
    start = tok.convert_tokens_to_ids("<|startoftranscript|>")
    if start in out:  # leave out the hint if it's repeated in the output
        out = out[len(out) - out[::-1].index(start):]
    return tok.decode(out, skip_special_tokens=True)


def main():
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    training = Path(sys.argv[1])
    address = phone_address()
    report = phone_report(address)
    folder = original_model(training, report["lyricsModel"])
    print(f"Running {folder.parent.name} here on the same audio...")
    processor, model = load(folder)

    lines, total_words, total_diff = [f"Phone {report['phone']}: {report['lyricsModel']}, {report['timingModel']}", ""], 0, 0
    for index, song in enumerate(report["songs"]):
        reply = requests.get(f"{address}/debug/modelcheck/audio", params={"song": index}, timeout=120)
        reply.raise_for_status()
        with wave.open(io.BytesIO(reply.content)) as w:
            audio = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768
        song_words, song_diff, examples = 0, 0, []
        for window in song["windows"]:
            clip = audio[round(window["start"] * 16000):round(window["end"] * 16000)]
            here = without_loops(words(transcribe(processor, model, clip, window["hintTokens"])))
            phone = without_loops(words(re.sub(r"<\|[^>]*\|>", " ", window["text"])))
            wrong = differences(here, phone)
            song_words += max(len(here), len(phone))
            song_diff += wrong
            if wrong:
                examples.append((wrong, f"    at {window['start']:.0f}s\n      PC:    {' '.join(here)}\n      phone: {' '.join(phone)}"))
        total_words += song_words
        total_diff += song_diff
        speed = song["audioSeconds"] / max(0.1, song["transcribeSeconds"])
        error = song.get("medianLineError")
        lines += [f"{song['artist']} - {song['title']}",
                  f"  Words that differ from the PC: {song_diff} of {song_words} ({song_diff / max(1, song_words):.0%})",
                  f"  Lines timed within half a second: {song['linesWithinHalfSecond']} of {song['timedLines']}"
                  + (f" (typically {error:.2f}s off)" if error is not None else ""),
                  f"  Speed: {song['transcribeSeconds']:.0f}s for a {song['audioSeconds']:.0f}s song ({speed:.1f}x real time), "
                  f"timing {song['timingSeconds']:.0f}s",
                  f"  Heat: {HEAT[song['heatBefore']]} -> {HEAT[song['heatAfter']]}"]
        if examples:
            lines += ["  Biggest differences:"] + [text for _, text in sorted(examples, key=lambda e: -e[0])[:3]]
        lines.append("")
        print("\n".join(lines[-1 - (6 + (1 + min(3, len(examples)) if examples else 0)):]))
    share = total_diff / max(1, total_words)
    verdict = ("GOOD: the phone matches the PC closely." if share <= CLOSE else
               "PROBABLY FINE: small differences, normal for the compressed model. Send this to Claude." if share <= OK else
               "PROBLEM: too many differences, probably a conversion or hint bug. Send this to Claude.")
    lines.insert(1, f"{verdict} {share:.1%} of words differ.")
    REPORT.write_text("\n".join(lines), encoding="utf-8")
    print(f"\n{verdict} {share:.1%} of words differ.\nSaved to {REPORT}")


def save_phone_log():
    """The app's own log, for finding out what went wrong."""
    try:
        log = requests.get(f"{ADDRESS.read_text().strip()}/debug/log.txt", timeout=15)
        HERE.joinpath("phone_log.txt").write_bytes(log.content)
    except (OSError, requests.RequestException):
        pass


if __name__ == "__main__":
    REPORT.unlink(missing_ok=True)
    try:
        main()
    except SystemExit as stop:
        if stop.code:
            REPORT.write_text(f"STOPPED: {stop.code}", encoding="utf-8")
        raise
    except Exception:
        import traceback
        REPORT.write_text("STOPPED:\n" + traceback.format_exc(), encoding="utf-8")
        raise
    finally:
        save_phone_log()
