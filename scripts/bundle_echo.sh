#!/bin/bash
# Add Echo to the shared Python runtime, with MLX isolated from Live captions.
set -euo pipefail
resources="${1:?pass the app Resources directory}"
source_dir="$(cd "$(dirname "$0")/echo_mlx" && pwd)"
dest="$resources/echo_mlx"
python="$resources/python/bin/python3"
mkdir -p "$dest"
cp "$source_dir"/*.py "$source_dir/weights.json" "$dest/"
uv pip install --python "$python" --target "$dest/lib" --no-deps \
  mlx==0.32.5 mlx-metal==0.32.5 mlx-lm==0.32.2 mlx-audio==0.6.10 \
  kaldi-native-fbank==1.23.3 pyopenjtalk==0.4.1
dict="$(mktemp)"
trap 'rm -f "$dict"' EXIT
curl --retry 3 -fsSL https://github.com/r9y9/open_jtalk/releases/download/v1.11.1/open_jtalk_dic_utf_8-1.11.tar.gz -o "$dict"
echo "fe6ba0e43542cef98339abdffd903e062008ea170b04e7e2a35da805902f382a  $dict" | shasum -a 256 -c -
tar -xzf "$dict" -C "$dest/lib/pyopenjtalk"
"$python" -I -B - "$dest/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import mlx.core as mx
import pyopenjtalk
import kaldi_native_fbank
from mlx_audio.stt.models.whisper.audio import log_mel_spectrogram
from mlx_lm.models.qwen2 import Qwen2Model
assert pyopenjtalk.run_frontend("日本語")
assert log_mel_spectrogram(mx.zeros(16000), n_mels=128).shape == (100,128)
PY
