"""Uploads the live trained models (runs/current.json) to the private Hugging Face repository.
Only reads the training folder. Started by "Send Models To Phone.cmd" on the PC."""
import json
import re
import sys
import webbrowser
from datetime import datetime
from pathlib import Path

from huggingface_hub import HfApi, get_token, login

SOURCE = "Phantomthief3/musejrm-models-src"
WORKFLOW = "https://github.com/jrmtakr/MuSik/actions/workflows/convert-models.yml"
NEW_KEY = "https://huggingface.co/settings/tokens/new?tokenType=write"
GITHUB_KEYS = "https://github.com/jrmtakr/MuSik/settings/secrets/actions"
FIRST_VERSION_WITH_HINTS = 57


def version_name(path: Path, folder: Path) -> str:
    match = re.search(r"-v(\d+)", folder.name)
    if not match:
        sys.exit(f"No version number in {folder}")
    # The date tells apart two different models with the same number.
    return f"v{match[1]}-{datetime.fromtimestamp(path.stat().st_mtime):%Y%m%d}"


def sign_in():
    """Asks for the key in a pop-up until Hugging Face accepts it. The key shows as dots and is never printed."""
    import tkinter
    from tkinter import simpledialog
    root = tkinter.Tk()
    root.withdraw()
    root.attributes("-topmost", True)
    print("Opening Hugging Face so you can make a key...")
    webbrowser.open(NEW_KEY)
    problem = ""
    while True:
        key = simpledialog.askstring("MuseJRM", problem + "In the browser page that opened: type a name, click Create token, "
                                     "then Copy.\n\nThen press Ctrl+V here and click OK:", show="*", parent=root)
        if key is None:
            sys.exit("Cancelled, so nothing was uploaded.")
        key = key.strip()
        if not key.startswith("hf_"):
            problem = "That isn't a key: keys start with hf_. Use the Copy button on the page.\n\n"
            continue
        try:
            name = HfApi(token=key).whoami()["name"]
            if name.lower() != SOURCE.split("/")[0].lower():
                problem = f"The key works, but it's for the account '{name}'. Tell Claude that name.\n\n"
                continue
        except Exception as error:
            status = getattr(getattr(error, "response", None), "status_code", None)
            problem = ("Hugging Face didn't accept that key. Make a new one.\n\n" if status == 401
                       else "Couldn't reach Hugging Face. Check the internet and try again.\n\n")
            continue
        break
    root.destroy()
    login(token=key, add_to_git_credential=False)
    print("Key accepted. Paste the same key on the GitHub page that opens (name: HF_TOKEN).")
    webbrowser.open(GITHUB_KEYS)


def main():
    training = Path(sys.argv[1])
    live = json.loads((training / "runs" / "current.json").read_text(encoding="utf-8-sig"))
    lyrics = training / live["whisper"]["model"]
    aligner = training / live["mms"]["model"]
    lyrics_name = version_name(lyrics / "model.safetensors", lyrics.parent)
    aligner_name = version_name(aligner, aligner.parent)
    print(f"Lyrics model: {lyrics.parent.name}\nTiming model: {aligner.parent.name}\n")

    if not get_token():
        sign_in()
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
