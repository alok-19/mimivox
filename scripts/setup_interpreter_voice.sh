#!/usr/bin/env bash
set -euo pipefail
umask 077
root="$HOME/Library/Application Support/MimiVox/InterpreterVoice"
if [[ $# != 2 || ! -s "$1" || ! -s "$2" ]]; then
    echo "Usage: $0 reference.wav transcript.txt" >&2
    exit 2
fi
mkdir -p "$root"
if [[ ! -x "$root/env/bin/python" ]]; then
    uv venv --python 3.12 "$root/env"
fi
uv pip install --python "$root/env/bin/python" mlx-audio==0.6.10
"$root/env/bin/python" -I - "$root" "$1" "$2" <<'PY'
import sys
import wave
from pathlib import Path
from huggingface_hub import snapshot_download

root, wav, transcript = map(Path, sys.argv[1:])
with wave.open(str(wav)) as audio:
    if (audio.getnchannels(), audio.getsampwidth(), audio.getframerate()) != (1, 2, 24000):
        raise SystemExit("Use a mono 24 kHz 16-bit PCM WAV file.")
    if not 5 <= audio.getnframes() / 24000 <= 10:
        raise SystemExit("Use a recording of 5 to 10 seconds.")
if not transcript.read_text(encoding="utf-8-sig").strip():
    raise SystemExit("The transcript is empty.")
snapshot_download("mlx-community/Qwen3-TTS-12Hz-0.6B-Base-4bit", revision="0d6bb6fe33f92d47a507e23b9148940e8366ab5b", local_dir=root / "model")
PY
mkdir -p "$root/Reference"
install -m 600 "$1" "$root/Reference/ref.wav"
install -m 600 "$2" "$root/Reference/ref.txt"
