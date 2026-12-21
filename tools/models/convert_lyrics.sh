#!/usr/bin/env bash
# Converts a merged Hugging Face Whisper model to a WhisperKit model. Runs on a Mac (the cloud Mac does it).
# Usage: convert_lyrics.sh <model folder> <output folder>
set -euo pipefail
src=$(cd "$1" && pwd); dest=$2
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$dest"; dest=$(cd "$dest" && pwd)
work=$(mktemp -d)
cd "$work"
ln -s "$src" lyrics-src   # the converter builds folder names from this, so it must be a short relative name
# 6 bits per weight: about 610 MB, the size of the stock model, and works from iOS 17.
whisperkit-generate-model --model-version lyrics-src --output-dir out \
  --generate-quantized-variants --allowed-nbits 6 --force-recipe-nbits --disable-default-tests
found=(out/lyrics-src_*MB)
[ ${#found[@]} -ge 1 ] && [ -d "${found[0]}" ] || { echo "::error::No compressed lyrics model was made"; exit 1; }
cp -R "${found[0]}/." "$dest/"
cp "$src/config.json" "$src/generation_config.json" "$dest/"
python3 "$here/check_lyrics.py" "$dest"
