"""Moves models between Hugging Face and the cloud Mac. The access key comes from the HF_TOKEN environment variable.

  publish.py needed lyrics|aligner           is it still to be converted? (written for the workflow)
  publish.py fetch lyrics|aligner <folder>   download the model named in request.json (private originals)
  publish.py put lyrics|aligner <folder>     upload the converted model (private too)
  publish.py switch                          point the app at the new models (last step, only when both are up)
"""
import json
import os
import re
import sys
from pathlib import Path

from huggingface_hub import HfApi, hf_hub_download, snapshot_download

SOURCE = "Phantomthief3/musejrm-models-src"
PHONE = "Phantomthief3/musejrm-coreml"
api = HfApi(token=os.environ["HF_TOKEN"])


def request() -> dict:
    """{"lyrics": "v59", "aligner": "v56", "hints": true}, written by the upload on the PC."""
    r = json.loads(Path(hf_hub_download(SOURCE, "request.json", token=api.token)).read_text())
    for key in ("lyrics", "aligner"):
        assert re.fullmatch(r"v[0-9]+[A-Za-z0-9.-]*", r[key]), f"bad {key} version"
    assert isinstance(r["hints"], bool)
    return r


# Change the ending when a model is converted differently, so phones download it again.
FORMAT = {"lyrics": "-b", "aligner": ""}


def target(kind: str) -> str:
    return f"musejrm-{kind}-{request()[kind]}{FORMAT[kind]}"


def phone_files() -> dict:
    if not api.repo_exists(PHONE):
        return {}
    return {f.path: f.size for f in api.list_repo_tree(PHONE, recursive=True) if hasattr(f, "size")}


def main():
    action = sys.argv[1]
    if action == "needed":
        done = any(p.startswith(target(sys.argv[2]) + "/") for p in phone_files())
        print("Already converted." if done else "Needs converting.")
        with open(os.environ["GITHUB_OUTPUT"], "a") as out:
            out.write(f"needed={str(not done).lower()}\n")
        return
    if action == "fetch":
        kind, folder = sys.argv[2:4]
        prefix = f"{kind}/{request()[kind]}"
        snapshot_download(SOURCE, allow_patterns=f"{prefix}/*", local_dir="hf-download", token=api.token)
        Path("hf-download", prefix).rename(folder)
    elif action == "put":
        kind, folder = sys.argv[2:4]
        api.create_repo(PHONE, private=True, exist_ok=True)
        assert api.repo_info(PHONE).private, "the phone models' repository must be private"
        api.upload_folder(repo_id=PHONE, folder_path=folder, path_in_repo=target(kind), commit_message=f"Add {target(kind)}")
    elif action == "switch":
        r, lyrics, aligner = request(), target("lyrics"), target("aligner")
        files = phone_files()
        assert f"{lyrics}/AudioEncoder.mlmodelc/coremldata.bin" in files, "lyrics model isn't uploaded"
        package = f"{aligner}/mms_fa_aligner.mlpackage"
        own = [{"path": p[len(package) + 1:], "bytes": s} for p, s in sorted(files.items()) if p.startswith(package + "/")]
        assert any(f["path"].endswith("weight.bin") for f in own), "timing model isn't uploaded"
        catalog = {"lyrics": {"variant": lyrics, "hints": r["hints"]},
                   "aligner": {"version": aligner, "package": package, "files": own}}
        api.upload_file(repo_id=PHONE, path_in_repo="current.json", commit_message=f"Use {lyrics} and {aligner}",
                        path_or_fileobj=json.dumps(catalog, indent=1).encode())
        print(json.dumps(catalog, indent=1))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
