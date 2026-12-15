"""MLX translation and Japanese speech-conditioning features for Index-Echo 2B."""

import difflib
import json
import math
from contextlib import closing
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import numpy as np

ROOT = Path.cwd()
WEIGHTS = ROOT / "weights"
AUDIO_PAD = 248076
JAPANESE_INSTRUCTION = "把这段语音翻译成日语，先输出原文，换行输出日语译文。"


def audio_config():
    return json.loads((WEIGHTS / "audio.json").read_text())["thinker_config"]["audio_config"]


class AudioAttention(nn.Module):
    def __init__(self, width, heads):
        super().__init__()
        self.heads = heads
        self.head_size = width // heads
        self.q_proj = nn.Linear(width, width)
        self.k_proj = nn.Linear(width, width)
        self.v_proj = nn.Linear(width, width)
        self.out_proj = nn.Linear(width, width)

    def __call__(self, x):
        def split(projection):
            return (
                projection(x)
                .reshape(1, x.shape[0], self.heads, self.head_size)
                .transpose(0, 2, 1, 3)
            )

        out = mx.fast.scaled_dot_product_attention(
            split(self.q_proj),
            split(self.k_proj),
            split(self.v_proj),
            scale=self.head_size**-0.5,
        )
        return self.out_proj(out.transpose(0, 2, 1, 3).reshape(x.shape))


class AudioLayer(nn.Module):
    def __init__(self, width, heads, ffn):
        super().__init__()
        self.self_attn = AudioAttention(width, heads)
        self.self_attn_layer_norm = nn.LayerNorm(width)
        self.final_layer_norm = nn.LayerNorm(width)
        self.fc1 = nn.Linear(width, ffn)
        self.fc2 = nn.Linear(ffn, width)

    def __call__(self, x):
        x = x + self.self_attn(self.self_attn_layer_norm(x))
        return x + self.fc2(nn.gelu(self.fc1(self.final_layer_norm(x))))


class AudioTower(nn.Module):
    def __init__(self, config):
        super().__init__()
        width = config["d_model"]
        conv = config["downsample_hidden_size"]
        self.chunk_frames = config["n_window"] * 2
        self.conv2d1 = nn.Conv2d(1, conv, 3, stride=2, padding=1)
        self.conv2d2 = nn.Conv2d(conv, conv, 3, stride=2, padding=1)
        self.conv2d3 = nn.Conv2d(conv, conv, 3, stride=2, padding=1)
        self.conv_out = nn.Linear(conv * ((config["num_mel_bins"] + 7) // 8), width, bias=False)
        self.layers = [
            AudioLayer(width, config["encoder_attention_heads"], config["encoder_ffn_dim"])
            for _ in range(config["encoder_layers"])
        ]
        self.ln_post = nn.LayerNorm(width)
        self.proj1 = nn.Linear(width, width)
        self.proj2 = nn.Linear(width, config["output_dim"])
        self.width = width

    def __call__(self, features):
        # T x mel -> batch x mel x time x channel. Match the official CNN
        # boundary by zero-padding the last chunk only if it shares the batch.
        lengths = [
            min(self.chunk_frames, features.shape[0] - start)
            for start in range(0, features.shape[0], self.chunk_frames)
        ]
        chunk_size = max(lengths)
        parts = [
            mx.pad(features[start : start + length], ((0, chunk_size - length), (0, 0)))
            for start, length in zip(range(0, features.shape[0], self.chunk_frames), lengths)
        ]
        x = mx.stack(parts).transpose(0, 2, 1)[..., None].astype(self.conv2d1.weight.dtype)
        for conv in (self.conv2d1, self.conv2d2, self.conv2d3):
            x = nn.gelu(conv(x))
        x = self.conv_out(x.transpose(0, 2, 3, 1).reshape(x.shape[0], x.shape[2], -1))
        half = self.width // 2
        timescales = mx.exp(-math.log(10000) * mx.arange(half) / (half - 1))
        phase = mx.arange(x.shape[1])[:, None] * timescales
        x = x + mx.concatenate([mx.sin(phase), mx.cos(phase)], axis=-1).astype(x.dtype)
        x = mx.concatenate([x[i, : (length + 7) // 8] for i, length in enumerate(lengths)], axis=0)
        for layer in self.layers:
            x = layer(x)
        return self.proj2(nn.gelu(self.proj1(self.ln_post(x))))


class AudioConnector(nn.Module):
    def __init__(self, width):
        super().__init__()
        self.log_alpha = mx.array(0.0)
        self.beta = mx.array(0.0)
        self.w1 = nn.Linear(width, width, bias=False)
        self.w2 = nn.Linear(width, width, bias=False)

    def __call__(self, x):
        return mx.exp(self.log_alpha) * (x + self.beta * self.w2(nn.gelu(self.w1(x))))


class AudioEncoder(nn.Module):
    def __init__(self, config):
        super().__init__()
        self.tower = AudioTower(config)
        self.connector = AudioConnector(config["output_dim"])

    def __call__(self, mel):
        return self.connector(self.tower(mel))


def katakana(text):
    import pyopenjtalk

    nodes = pyopenjtalk.run_frontend(text)
    tiled = "".join(node["string"] for node in nodes)
    boundaries = list(range(len(tiled) + 1))
    if tiled != text:
        matcher = difflib.SequenceMatcher(a=tiled, b=text, autojunk=False)
        for _, start, end, target_start, target_end in matcher.get_opcodes():
            for offset in range(end - start):
                boundaries[start + offset] = min(target_start + offset, target_end)
        boundaries[-1] = len(text)

    parts, words = [], []
    raw_pos, kata_pos = 0, 0
    for node in nodes:
        next_pos = raw_pos + len(node["string"])
        raw_start, raw_end = boundaries[raw_pos], boundaries[next_pos]
        raw_pos = next_pos
        pron = node.get("pron", node["string"]).replace("’", "").replace("'", "")
        if not pron:
            continue
        if pron in "、。！？":
            if words:
                parts[-1] += pron
                a, b, c, d = words[-1]
                words[-1] = (a, max(b, raw_end), c, d + len(pron))
            continue
        parts.append(pron)
        words.append((raw_start, max(raw_end, raw_start + 1), kata_pos, kata_pos + len(pron)))
        kata_pos += len(pron) + 1
    return " ".join(parts), words


class Translator:
    def __init__(self):
        from mlx_lm import load

        self.model, self.tokenizer = load(WEIGHTS / "translate-qwen4")
        self.audio = AudioEncoder(audio_config())
        nn.quantize(self.audio, group_size=64, bits=8)
        self.audio.load_weights(str(WEIGHTS / "translate-audio8.safetensors"), strict=True)
        self.audio.eval()
        mx.eval(self.audio.parameters())

    def extract(self, wave, max_new_tokens=256):
        from mlx_audio.stt.models.whisper.audio import log_mel_spectrogram
        from mlx_lm.generate import generate_step

        if len(wave) < 400:
            raise ValueError("The translator needs at least 25 milliseconds of audio.")
        features = log_mel_spectrogram(wave, n_mels=128)
        encoded = self.audio(features)
        mx.eval(encoded)
        prompt = (
            "<|im_start|>user\n<|audio_start|>"
            + "<|audio_pad|>" * encoded.shape[0]
            + "<|audio_end|>\n"
            + JAPANESE_INSTRUCTION
            + "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
        )
        prompt_ids = self.tokenizer.encode(prompt)
        audio_indices = [i for i, token in enumerate(prompt_ids) if token == AUDIO_PAD]
        if len(audio_indices) != encoded.shape[0]:
            raise ValueError("The audio token count does not match the encoder output.")
        audio_indices = mx.array(audio_indices)
        embed = self.model.model.embed_tokens
        ids = mx.array(prompt_ids)
        embeddings = embed(ids)
        embeddings[audio_indices] = encoded.astype(embeddings.dtype)

        collected = []
        stops = self.tokenizer.eos_token_ids | {self.tokenizer.convert_tokens_to_ids("<|im_end|>")}
        steps = generate_step(
            ids, self.model, input_embeddings=embeddings, max_tokens=max_new_tokens
        )
        with closing(steps):
            for token, _ in steps:
                if token in stops:
                    break
                collected.append(token)
                decoded = self.tokenizer.decode(collected, skip_special_tokens=True)
                # The prompt requests two lines. Stop after the translation
                # rather than spending tokens on repeated transcript/translation pairs.
                if len([line for line in decoded.splitlines()[:-1] if line.strip()]) >= 2:
                    break
                if (
                    decoded.endswith("\n")
                    and len([line for line in decoded.splitlines() if line.strip()]) >= 2
                ):
                    break
        hypothesis = self.tokenizer.decode(collected, skip_special_tokens=True).strip()
        lines = [line.strip() for line in hypothesis.splitlines() if line.strip()]
        if len(lines) < 2:
            raise ValueError(
                f"The model did not give a transcript and a translation: {hypothesis[:120]!r}"
            )
        source, target = lines[:2]
        if not any("぀" <= c <= "ヿ" or "一" <= c <= "鿿" for c in target):
            raise ValueError("No Japanese translation detected. Try a complete English sentence.")
        kana, words = katakana(target)
        if not words:
            raise ValueError("The Japanese pronunciation dictionary did not produce any words.")
        text = self.tokenizer._tokenizer(
            source + "\n" + target,
            add_special_tokens=False,
            return_offsets_mapping=True,
        )
        target_start = len(source) + 1
        selected = [i for i, (_, end) in enumerate(text.offset_mapping) if end > target_start]
        if not selected:
            raise ValueError("The Japanese translation did not produce any tokens.")
        spans = [
            (max(start - target_start, 0), end - target_start)
            for start, end in (text.offset_mapping[i] for i in selected)
        ]
        full_ids = mx.array(prompt_ids + text.input_ids)
        embeddings = embed(full_ids)
        embeddings[audio_indices] = encoded.astype(embeddings.dtype)
        hidden = self.model.model(full_ids[None], input_embeddings=embeddings[None])[0]
        hidden = np.array(
            hidden[mx.array([len(prompt_ids) + i for i in selected])].astype(mx.float16)
        )
        source_lang = (
            "ja"
            if any("぀" <= char <= "ヿ" for char in source)
            else "zh"
            if any("一" <= char <= "鿿" for char in source)
            else "en"
        )
        return {
            "lang": "ja",
            "src_lang": source_lang,
            "hyp_raw": hypothesis,
            "src_line": source,
            "tgt_raw": target,
            "tgt_cv": kana,
            "ja_words": words,
            "spans_st": spans,
            "h_st": hidden,
        }
