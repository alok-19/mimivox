"""Private line protocol for one MimiVox session. Float32 mono in, 24 kHz WAV out."""

import base64
import io
import json
import os
import sys
from pathlib import Path

CODE = Path(__file__).resolve().parent
ROOT = Path(sys.argv[1]).resolve() if len(sys.argv) == 2 else CODE
EMPTY = dict(english="", japanese="", wav="")


class Interpreter:
    def __init__(self):
        import mlx.core as mx
        from acoustic import Acoustic
        from prompt import Conditioner
        from translate import Translator
        from voice import Voice

        mx.set_cache_limit(256 * 1024**2)
        self.translator = Translator()
        self.conditioner = Conditioner()
        self.voice = Voice()
        self.acoustic = Acoustic()
        self.reference = None

    def saved_prompt(self):
        import soundfile as sf
        import soxr

        if self.reference is None:
            directory = ROOT.parent / "InterpreterVoice"
            saved = directory / "Reference"
            if all((saved / name).is_file() for name in ("ref.wav", "ref.txt")):
                directory = saved
            text = (directory / "ref.txt").read_text(encoding="utf-8-sig").strip()
            samples, rate = sf.read(directory / "ref.wav", dtype="float32")
            if samples.ndim != 1 or not text or not 0.5 <= len(samples) / rate <= 30:
                raise ValueError("Record your voice again in Interpreter.")
            self.reference = text, self.conditioner(soxr.resample(samples, rate, 16000))
        return self.reference

    def interpret_stream(self, samples, voice):
        import numpy as np

        if voice not in {"live", "saved", "system"}:
            raise ValueError("Unknown interpreter voice.")
        wave = np.frombuffer(base64.b64decode(samples, validate=True), dtype="<f4")
        if wave.size > 480000 or not np.isfinite(wave).all():
            raise ValueError("Invalid microphone audio.")
        if wave.size < 4000 or not np.any(wave):
            yield {"type": "done", "empty": True}
            return
        try:
            ext = self.translator.extract(wave)
        except ValueError:
            yield {"type": "done", "empty": True}
            return
        yield {"type": "text", "english": ext["src_line"], "japanese": ext["tgt_raw"]}
        if voice == "system":
            yield {"type": "done"}
            return
        if voice == "saved":
            text, prompt = self.saved_prompt()
            ext["src_line"] = text
        else:
            prompt = self.conditioner(wave)
        try:
            emitted = 0
            for index, chunk in enumerate(
                self.acoustic.stream(self.voice.stream(ext, prompt.tokens), *prompt)
            ):
                if not len(chunk) or not np.isfinite(chunk).all():
                    continue
                if index == 0 and np.max(np.abs(chunk)) < 1e-4:
                    yield {"type": "done", "empty": True}
                    return
                emitted += len(chunk)
                pcm = np.asarray(chunk, dtype="<f4").tobytes()
                yield {"type": "audio", "pcm": base64.b64encode(pcm).decode("ascii")}
        except ValueError:
            yield {"type": "done", "empty": True}
            return
        if emitted < 12000:
            yield {"type": "done", "empty": True}
            return
        yield {"type": "done"}

    def interpret(self, samples, voice):
        import numpy as np
        import soundfile as sf

        english = ""
        japanese = ""
        chunks = []
        for event in self.interpret_stream(samples, voice):
            kind = event.get("type")
            if kind == "text":
                english = event["english"]
                japanese = event["japanese"]
            elif kind == "audio":
                chunks.append(np.frombuffer(base64.b64decode(event["pcm"]), dtype="<f4"))
            elif kind == "done" and event.get("empty"):
                return EMPTY
        result = dict(english=english, japanese=japanese, wav="")
        if voice == "system" or not chunks:
            return result
        audio = np.concatenate(chunks) if len(chunks) > 1 else chunks[0]
        if len(audio) < 12000 or not np.isfinite(audio).all() or np.max(np.abs(audio)) < 1e-4:
            return EMPTY
        buf = io.BytesIO()
        sf.write(buf, audio, 24000, format="WAV")
        result["wav"] = base64.b64encode(buf.getvalue()).decode("ascii")
        return result


def main():
    sys.path[:0] = [str(CODE), str(CODE / "lib")]
    os.chdir(ROOT)
    os.environ.update(
        HF_HUB_OFFLINE="1", TOKENIZERS_PARALLELISM="false", HF_HUB_DISABLE_TELEMETRY="1"
    )
    channel = sys.stdout
    sys.stdout = sys.stderr

    def send(value):
        print(json.dumps(value, ensure_ascii=False), file=channel, flush=True)

    try:
        engine = Interpreter()
    except Exception as exc:
        send({"error": f"Echo MLX failed to load. {exc}"})
        return
    send({"ready": True})
    for line in sys.stdin:
        try:
            request = json.loads(line)
            for event in engine.interpret_stream(request["samples"], request["voice"]):
                send(event)
        except Exception as exc:
            send({"error": f"Echo MLX could not process this phrase. {exc}"})


if __name__ == "__main__":
    main()
