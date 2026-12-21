"""Uploads the live trained models (runs/current.json) to the private Hugging Face repository.
Only reads the training folder. Started by "Send Models To Phone.cmd" on the PC."""
import json
import re
import sys
import webbrowser
from datetime import datetime
from pathlib import Path

from huggingface_hub import HfApi, get_token, login

SOURCE = "phantomthief3/musejrm-models-src"
WORKFLOW = "https://github.com/jrmtakr/MuSik/actions/workflows/convert-models.yml"
FIRST_VERSION_WITH_HINTS = 57


def version_name(path: Path, folder: Path) -> str:
    match = re.search(r"-v(\d+)", folder.name)
    if not match:
        sys.exit(f"No version number in {folder}")
    # The date tells apart two different models with the same number.
    return f"v{match[1]}-{datetime.fromtimestamp(path.stat().st_mtime):%Y%m%d}"


def ask_for_key() -> str:
    """A pop-up box where Ctrl+V works; the key shows as dots and is never printed."""
    import tkinter
    from tkinter import simpledialog
    root = tkinter.Tk()
    root.withdraw()
    root.attributes("-topmost", True)
    key = simpledialog.askstring("MuseJRM", "Paste your Hugging Face access key (Ctrl+V), then click OK:", show="*", parent=root)
    root.destroy()
    return (key or "").strip()


def main():
    training = Path(sys.argv[1])
    live = json.loads((training / "runs" / "current.json").read_text(encoding="utf-8-sig"))
    lyrics = training / live["whisper"]["model"]
    aligner = training / live["mms"]["model"]
    lyrics_name = version_name(lyrics / "model.safetensors", lyrics.parent)
    aligner_name = version_name(aligner, aligner.parent)
    print(f"Lyrics model: {lyrics.parent.name}\nTiming model: {aligner.parent.name}\n")

    if not get_token():
        key = ask_for_key()
        if not key:
            sys.exit("No key was entered, so nothing was uploaded.")
        login(token=key, add_to_git_credential=False)
    api = HfApi()
    api.create_repo(SOURCE, private=True, exist_ok=True)
    if not api.repo_info(SOURCE).private:
        sys.exit("The repository for the originals is public. Make it private first; nothing was uploaded.")
    have = set(api.list_repo_files(SOURCE))

    for folder, files in ((f"lyrics/{lyrics_name}", sorted(p for p in lyrics.iterdir() if p.is_file())),
                          (f"aligner/{aligner_name}", [aligner])):
        for file in files:
            place = f"{folder}/{file.name}"
            if place in have:
                continue
            print(f"Uploading {place} ({file.stat().st_size / 1e6:,.0f} MB)")
            api.upload_file(repo_id=SOURCE, path_or_fileobj=str(file), path_in_repo=place)
    request = {"lyrics": lyrics_name, "aligner": aligner_name,
               "hints": int(re.match(r"v(\d+)", lyrics_name)[1]) >= FIRST_VERSION_WITH_HINTS}
    api.upload_file(repo_id=SOURCE, path_or_fileobj=json.dumps(request).encode(), path_in_repo="request.json")
    print("\nUploaded. Your browser opens GitHub now: click 'Run workflow', then the green 'Run workflow' button.")
    webbrowser.open(WORKFLOW)


if __name__ == "__main__":
    main()
