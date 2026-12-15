"""MLX voice token generation from the official Index-Echo 2B checkpoint."""

import json
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import numpy as np
from mlx_lm.models.cache import KVCache
from mlx_lm.models.qwen2 import ModelArgs, Qwen2Model
from tokenizers import Tokenizer

ROOT = Path.cwd()
CONFIG = ROOT / "weights/voice.json"
MAPPER_CONFIG = ROOT / "weights/mapper.json"
VOICE_WEIGHTS = ROOT / "weights/voice.safetensors"
VOICE_TOKENIZER = ROOT / "weights/voice-tokenizer.json"
GROUP_SIZE = 64
BITS = 8
SPEECH_VOCAB_SIZE = 6561
TASK_TOKEN = SPEECH_VOCAB_SIZE + 2
PROMPT = "You are a helpful assistant.<|endofprompt|>"


class MapperBlock(nn.Module):
    def __init__(self, width, heads, feedforward):
        super().__init__()
        self.norm1 = nn.LayerNorm(width)
        self.norm2 = nn.LayerNorm(width)
        self.qkv = nn.Linear(width, 3 * width)
        self.out_proj = nn.Linear(width, width)
        self.linear1 = nn.Linear(width, feedforward)
        self.linear2 = nn.Linear(feedforward, width)
        self.heads = heads

    def __call__(self, x):
        batch, steps, width = x.shape
        head_dim = width // self.heads
        stacked = self.qkv(self.norm1(x))
        queries, keys, values = [
            tensor.reshape(batch, steps, self.heads, head_dim).transpose(0, 2, 1, 3)
            for tensor in mx.split(stacked, 3, axis=-1)
        ]
        attention = mx.fast.scaled_dot_product_attention(
            queries, keys, values, scale=head_dim**-0.5
        )
        x = x + self.out_proj(attention.transpose(0, 2, 1, 3).reshape(batch, steps, width))
        return x + self.linear2(nn.gelu(self.linear1(self.norm2(x))))


class Mapper(nn.Module):
    def __init__(self, width):
        super().__init__()
        config = json.loads(MAPPER_CONFIG.read_text())
        self.japanese = config["langs"].index("ja")
        self.lang_emb = nn.Embedding(config["n_lang"], width)
        self.h_norm = nn.LayerNorm(config["d_h"])
        self.h_proj = nn.Linear(config["d_h"], width)
        self.e_norm = nn.LayerNorm(width)
        self.e_proj = nn.Linear(width, width)
        self.pos = mx.zeros((1, config["max_len"], width))
        self.layers = [
            MapperBlock(width, config["n_head"], config["d_ff"]) for _ in range(config["n_layer"])
        ]
        self.out = nn.Linear(width, width)

    def __call__(self, hidden, text_embedding):
        steps = text_embedding.shape[1]
        if steps > self.pos.shape[1]:
            raise ValueError("The Japanese translation is too long for the voice mapper.")
        x = (
            self.h_proj(self.h_norm(hidden))
            + self.e_proj(self.e_norm(text_embedding))
            + self.pos[:, :steps]
            + self.lang_emb.weight[self.japanese]
        )
        for layer in self.layers:
            x = layer(x)
        return text_embedding + self.out(x)


class VoiceModel(nn.Module):
    def __init__(self):
        super().__init__()
        args = ModelArgs.from_dict(json.loads(CONFIG.read_text()))
        self.qwen = Qwen2Model(args)
        self.speech_embedding = nn.Embedding(SPEECH_VOCAB_SIZE + 200, args.hidden_size)
        self.decoder = nn.Linear(args.hidden_size, SPEECH_VOCAB_SIZE + 200, bias=False)
        self.mapper = Mapper(args.hidden_size)

    def logits(self, embeddings, cache):
        hidden = self.qwen(None, cache, input_embeddings=embeddings)
        return self.decoder(hidden[:, -1])[0].astype(mx.float32)


def _align_hidden(hidden, source_spans, voice_spans, words):
    """Pool translation token features over the text covered by each voice token."""
    mapped = []
    for start, end in voice_spans:
        if words:
            overlapping_words = [word for word in words if word[2] < end and word[3] > start]
            if not overlapping_words:
                overlapping_words = [min(words, key=lambda word: abs(word[2] - start))]
            start = min(word[0] for word in overlapping_words)
            end = max(word[1] for word in overlapping_words)
        indices = [
            index
            for index, (left, right) in enumerate(source_spans)
            if left < end and right > start
        ]
        if not indices:
            indices = [
                min(
                    range(len(source_spans)),
                    key=lambda i: abs(source_spans[i][0] - start),
                )
            ]
        mapped.append(hidden[indices].mean(axis=0, dtype=np.float32))
    return np.stack(mapped)


def _sample(logits, recent, ignore_eos, rng):
    if ignore_eos:
        logits[SPEECH_VOCAB_SIZE] = -np.inf
    probabilities = np.exp(logits - logits.max())
    probabilities /= probabilities.sum()
    order = np.argsort(-probabilities, kind="stable")[:25]
    cumulative = np.cumsum(probabilities[order])
    available = order[: np.searchsorted(cumulative, 0.8) + 1]
    best = int(rng.choice(available, p=probabilities[available] / probabilities[available].sum()))
    if best not in recent:
        return best
    probabilities[best] = 0
    return int(rng.choice(probabilities.size, p=probabilities / probabilities.sum()))


class Voice:
    """Convert aligned Japanese features and reference speech codes to CosyVoice codes."""

    def __init__(self):
        self.model = VoiceModel()
        nn.quantize(
            self.model,
            group_size=GROUP_SIZE,
            bits=BITS,
            class_predicate=lambda name, module: (
                name.startswith("qwen.") and hasattr(module, "to_quantized")
            ),
        )
        self.model.load_weights(str(VOICE_WEIGHTS))
        self.model.eval()
        mx.eval(self.model.parameters())
        self.tokenizer = Tokenizer.from_file(str(VOICE_TOKENIZER))

    def conditioning(self, ext, prompt_tokens):
        model = self.model
        target = self.tokenizer.encode(ext["tgt_cv"], add_special_tokens=False)
        prompt = self.tokenizer.encode(PROMPT + ext["src_line"], add_special_tokens=False)
        hidden = _align_hidden(ext["h_st"], ext["spans_st"], target.offsets, ext.get("ja_words"))
        embedded = model.qwen.embed_tokens(mx.array(target.ids))[None]
        residual = model.mapper(mx.array(hidden)[None], embedded.astype(mx.float32))
        embeddings = mx.concatenate(
            [
                model.speech_embedding.weight[SPEECH_VOCAB_SIZE][None, None],
                model.qwen.embed_tokens(mx.array(prompt.ids))[None],
                residual.astype(embedded.dtype),
                model.speech_embedding.weight[TASK_TOKEN][None, None],
                model.speech_embedding(mx.array(np.asarray(prompt_tokens, dtype=np.int32)))[None],
            ],
            axis=1,
        )
        return embeddings, len(target.ids)

    def stream(self, ext, prompt_tokens):
        embeddings, steps = self.conditioning(ext, prompt_tokens)
        model = self.model
        cache = [KVCache() for _ in model.qwen.layers]
        rng = np.random.default_rng(42)
        tokens = []
        for index in range(min(steps * 20, 1500)):
            logits = np.array(model.logits(embeddings, cache), dtype=np.float64)
            token = _sample(logits, tokens[-10:], index < steps * 2, rng)
            if token >= SPEECH_VOCAB_SIZE:
                break
            tokens.append(token)
            yield token
            embeddings = model.speech_embedding.weight[token][None, None]
        if not tokens:
            raise ValueError("The voice model returned no speech codes. Try a longer recording.")

    def generate(self, ext, prompt_tokens):
        return np.array(list(self.stream(ext, prompt_tokens)), dtype=np.int32)
