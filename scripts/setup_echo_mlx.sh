#!/bin/bash
set -euo pipefail
umask 077
source_dir="$(cd "$(dirname "$0")/echo_mlx" && pwd)"
root="${MIMIVOX_ECHO_ROOT:-$HOME/Library/Application Support/MimiVox/EchoMLX}"
mkdir -p "$root"
[[ -x "$root/env/bin/python" ]] || uv venv --python 3.12 "$root/env"
uv pip install --python "$root/env/bin/python" -r "$source_dir/requirements.lock"
cp "$source_dir"/*.py "$source_dir/weights.json" "$root/"
"$root/env/bin/python" -I -B -c 'import pyopenjtalk; pyopenjtalk.run_frontend("日本語")'
"$root/env/bin/python" -I -B "$root/download.py" "$root"
