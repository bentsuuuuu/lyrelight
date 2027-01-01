#!/usr/bin/env bash
# Download evaluation audio + gold timings into .cache/. Do not commit audio.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE="$ROOT/.cache"
HF="https://huggingface.co/datasets/jamendolyrics/jamendolyrics/resolve/main"
THAI_RAW="https://raw.githubusercontent.com/jarabinboldizsar/thairecordings-open-data/main"
mkdir -p "$CACHE"/{mp3,words,lines,lyrics,thai,models}

python3 - "$ROOT" "$CACHE" "$HF" "$THAI_RAW" <<'PY'
import json, sys, urllib.request
from pathlib import Path
root, cache, hf, thai_raw = map(Path, sys.argv[1:])
man = json.loads((root / "corpus" / "manifest.json").read_text())

def fetch(url, dest: Path):
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists() and dest.stat().st_size > 80:
        return
    print("GET", url)
    urllib.request.urlretrieve(url, dest)

for song in man["songs"]:
    sid = song["id"]
    fp = song["filepath"]
    lg = song["hf_subset"]
    fetch(f"{hf}/subsets/{lg}/mp3/{fp}", cache / "mp3" / fp)
    fetch(f"{hf}/annotations/words/{sid}.csv", cache / "words" / f"{sid}.csv")
    fetch(f"{hf}/annotations/lines/{sid}.csv", cache / "lines" / f"{sid}.csv")
    fetch(f"{hf}/lyrics/{sid}.words.txt", cache / "lyrics" / f"{sid}.words.txt")
    fetch(f"{hf}/lyrics/{sid}.txt", cache / "lyrics" / f"{sid}.txt")

for item in man["thai_speech"]:
    fetch(f"{thai_raw}/timings/{item['timing_file']}", cache / "thai" / item["timing_file"])
    fetch(item["audio_url"], cache / "thai" / f"{item['slug']}.mp3")
print("corpus ready", cache)
PY

for m in tiny base small; do
  dest="$CACHE/models/ggml-${m}.bin"
  if [[ ! -f "$dest" ]]; then
    echo "GET ggml-${m}.bin"
    curl -L --fail -o "$dest.part" "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-${m}.bin"
    mv "$dest.part" "$dest"
  fi
  ls -lh "$dest"
done
