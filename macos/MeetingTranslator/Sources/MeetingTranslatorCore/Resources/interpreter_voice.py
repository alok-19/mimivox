import contextlib
import json
import sys
from pathlib import Path

import mlx.core as mx
import numpy as np
from mlx_audio.audio_io import write
from mlx_audio.tts.utils import load_model


def main() -> None:
    root, reference = map(Path, sys.argv[2:4])
    output = Path(sys.argv[1])
    replies = sys.stdout
    with contextlib.redirect_stdout(sys.stderr):
        model = load_model(str(root / "model"))
        transcript = (reference / "ref.txt").read_text(encoding="utf-8-sig").strip()
        for request in sys.stdin:
            text = json.loads(request)
            mx.random.seed(42)
            audio = list(
                model.generate(
                    text=text,
                    ref_audio=str(reference / "ref.wav"),
                    ref_text=transcript,
                    lang_code="japanese",
                    temperature=0.4,
                    max_tokens=min(1500, 60 + 8 * len(text)),
                )
            )
            samples = np.concatenate([np.asarray(chunk.audio).reshape(-1) for chunk in audio])
            write(str(output), samples, audio[0].sample_rate)
            print("ready", file=replies, flush=True)


if __name__ == "__main__":
    main()
