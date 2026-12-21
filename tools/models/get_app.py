"""Downloads the newest MuseJRM app file next to this script and shows it. Started by "Get New App.cmd"."""
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

from huggingface_hub import get_token, hf_hub_download

if not get_token():
    sys.exit("No key is saved on this PC yet. Run 'Send Models To Phone.cmd' once first.")
target = Path(__file__).with_name("MuseJRM.ipa")
with tempfile.TemporaryDirectory() as folder:
    file = hf_hub_download("Phantomthief3/musejrm-coreml", "app/MuseJRM.ipa", local_dir=folder)
    if zipfile.ZipFile(file).testzip():
        sys.exit("The download is damaged. Run this again.")
    shutil.copyfile(file, target)
print(f"Saved {target} ({target.stat().st_size / 1e6:.0f} MB). Install it with Sideloadly, over the old app.")
subprocess.Popen(["explorer", f"/select,{target}"])
