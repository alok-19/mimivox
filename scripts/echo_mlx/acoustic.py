"""CosyVoice3 offline flow decoder and HiFT vocoder for Apple Silicon.

Architecture and weights come from the CosyVoice3 bundled with Index Echo 2B.
The implementation handles one voice prompt and one complete utterance.
"""

import math
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import numpy as np

WEIGHTS = Path.cwd() / "weights"


def conv(x, weight, bias, *, left=0, right=0, dilation=1, stride=1, groups=1):
    if left or right:
        x = mx.pad(x, [(0, 0), (left, right), (0, 0)])
    return mx.conv1d(x, weight, stride=stride, dilation=dilation, groups=groups) + bias


class Parameters:
    def __init__(self, path):
        self.params = mx.load(str(path))

    def linear(self, x, name):
        return mx.addmm(self.params[name + ".bias"], x, self.params[name + ".weight"].T)

    def conv(self, x, name, **kwargs):
        weight = self.params[name + ".weight"]
        return conv(x, weight, self.params[name + ".bias"], **kwargs)

    def causal_conv(self, x, name, *, dilation=1, lookahead=False):
        pad = (self.params[name + ".weight"].shape[1] - 1) * dilation
        return self.conv(
            x,
            name,
            left=0 if lookahead else pad,
            right=pad if lookahead else 0,
            dilation=dilation,
        )


class Flow(Parameters):
    def mel(self, tokens, prompt_tokens, prompt, speaker):
        dtype = self.params["input_embedding.weight"].dtype
        token_ids = np.concatenate((prompt_tokens, tokens))
        frame_count = len(token_ids) * 2
        prompt_frames = len(prompt)
        noise = self.params["diffusion_noise"]
        if frame_count > noise.shape[1]:
            raise ValueError("Speech is too long for one pass through the acoustic model")
        if prompt_frames > frame_count:
            raise ValueError("The voice prompt has more mel frames than the acoustic model can use")

        token_features = self.params["input_embedding.weight"][mx.array(token_ids)][None]
        lookahead = self.causal_conv(token_features, "pre_lookahead_layer.conv1", lookahead=True)
        lookahead = nn.leaky_relu(lookahead, negative_slope=0.01)
        token_features = token_features + self.causal_conv(lookahead, "pre_lookahead_layer.conv2")
        mu = mx.repeat(token_features, 2, axis=1)
        cond = mx.pad(
            mx.array(prompt, dtype=dtype)[None],
            [(0, 0), (0, frame_count - prompt_frames), (0, 0)],
        )
        speaker = mx.array(speaker, dtype=mx.float32)[None]
        speaker = speaker / mx.maximum(mx.linalg.norm(speaker, axis=-1, keepdims=True), 1e-12)
        speaker = self.linear(speaker.astype(dtype), "spk_embed_affine_layer")
        condition = mx.concatenate((cond, mu, mx.broadcast_to(speaker[:, None], mu.shape)), axis=-1)
        condition = mx.concatenate((condition, mx.zeros_like(condition)), axis=0)

        latent = noise[:, :frame_count]
        times = 1 - np.cos(np.linspace(0.0, math.pi / 2, 11, dtype=np.float32))
        frequencies = mx.exp(-math.log(10000) * mx.arange(128, dtype=mx.float32) / 127)
        for start, end in zip(times, times[1:]):
            phase = 1000 * float(start) * frequencies
            time_embedding = mx.concatenate((mx.sin(phase), mx.cos(phase)))[None].astype(dtype)
            time_embedding = nn.silu(
                self.linear(time_embedding, "decoder.estimator.time_embed.time_mlp.0")
            )
            time_embedding = self.linear(time_embedding, "decoder.estimator.time_embed.time_mlp.2")
            inp = mx.concatenate(
                (
                    mx.broadcast_to(latent.astype(dtype), (2, frame_count, 80)),
                    condition,
                ),
                axis=-1,
            )
            velocity = self.velocity(inp, time_embedding)
            guidance = 1.7 * velocity[:1].astype(mx.float32) - 0.7 * velocity[1:].astype(mx.float32)
            latent = latent + float(end - start) * guidance
            mx.eval(latent)
        return latent[:, prompt_frames:]

    def velocity(self, inp, time_embedding):
        prefix = "decoder.estimator."
        x = self.linear(inp, prefix + "input_embed.proj")
        pos = prefix + "input_embed.conv_pos_embed."
        h = nn.mish(self.conv(x, pos + "conv1.0", left=30, groups=16))
        x = x + nn.mish(self.conv(h, pos + "conv2.0", left=30, groups=16))
        time_embedding = nn.silu(time_embedding)

        phase = (
            mx.arange(x.shape[1], dtype=mx.float32)[:, None]
            * self.params[prefix + "rotary_embed.inv_freq"]
        )
        cos, sin = mx.cos(phase), mx.sin(phase)
        for index in range(22):
            block = prefix + f"transformer_blocks.{index}."
            modulation = self.linear(time_embedding, block + "attn_norm.linear")
            (
                shift_attention,
                scale_attention,
                gate_attention,
                shift_ff,
                scale_ff,
                gate_ff,
            ) = [factor[:, None, :] for factor in mx.split(modulation, 6, axis=-1)]
            h = mx.fast.layer_norm(x, None, None, 1e-6) * (1 + scale_attention) + shift_attention
            attention = self.attention(h, block + "attn.", cos, sin)
            x = x + gate_attention * attention
            h = mx.fast.layer_norm(x, None, None, 1e-6) * (1 + scale_ff) + shift_ff
            h = nn.gelu_approx(self.linear(h, block + "ff.ff.0.0"))
            x = x + gate_ff * self.linear(h, block + "ff.ff.2")

        scale, shift = mx.split(self.linear(time_embedding, prefix + "norm_out.linear"), 2, axis=-1)
        x = mx.fast.layer_norm(x, None, None, 1e-6) * (1 + scale[:, None]) + shift[:, None]
        return self.linear(x, prefix + "proj_out")

    def attention(self, x, name, cos, sin):
        batch, frames, channels = x.shape
        query, key, value = [
            self.linear(x, name + proj).reshape(batch, frames, 16, 64).transpose(0, 2, 1, 3)
            for proj in ("to_q", "to_k", "to_v")
        ]

        # The official decoder applies RoPE before reshaping to heads. Its 64
        # rotated channels are therefore the first head of the projection.
        def rotate(z):
            first = z[:, :1].astype(mx.float32)
            even, odd = first[..., ::2], first[..., 1::2]
            rotated = mx.stack((even * cos - odd * sin, odd * cos + even * sin), axis=-1)
            return mx.concatenate(
                (rotated.reshape(batch, 1, frames, 64).astype(z.dtype), z[:, 1:]),
                axis=1,
            )

        h = mx.fast.scaled_dot_product_attention(rotate(query), rotate(key), value, scale=0.125)
        return self.linear(
            h.transpose(0, 2, 1, 3).reshape(batch, frames, channels), name + "to_out.0"
        )


class HiFT(Parameters):
    def wave(self, mel):
        x = mel.astype(mx.float32)
        pitch = self.pitch(x)
        source = self.excitation(pitch)
        spec = self.stft(source)
        x = self.causal_conv(x, "conv_pre", lookahead=True)

        for stage, (up, down) in enumerate(zip((8, 5, 3), (15, 3, 1))):
            x = mx.repeat(nn.leaky_relu(x, negative_slope=0.1), up, axis=1)
            x = self.causal_conv(x, f"ups.{stage}")
            if stage == 2:
                x = mx.concatenate((x[:, 1:2], x), axis=1)
            source_stage = self.conv(spec, f"source_downs.{stage}", stride=down, left=down - 1)
            x = x + self.residual(source_stage, f"source_resblocks.{stage}")
            x = sum(self.residual(x, f"resblocks.{stage * 3 + i}") for i in range(3)) / 3

        x = self.causal_conv(nn.leaky_relu(x, negative_slope=0.01), "conv_post")
        magnitude = mx.exp(mx.minimum(x[..., :9], math.log(100)))
        phase = mx.sin(x[..., 9:])
        spectrum = magnitude * (mx.cos(phase) + 1j * mx.sin(phase))
        return mx.clip(self.istft(spectrum), -0.99, 0.99)

    def residual(self, x, name):
        for i, dilation in enumerate((1, 3, 5)):
            h = self.snake(x, f"{name}.activations1.{i}")
            h = self.causal_conv(h, f"{name}.convs1.{i}", dilation=dilation)
            h = self.snake(h, f"{name}.activations2.{i}")
            x = x + self.causal_conv(h, f"{name}.convs2.{i}")
        return x

    def snake(self, x, name):
        alpha = self.params[name + ".alpha"]
        return x + mx.square(mx.sin(x * alpha)) / (alpha + 1e-9)

    def pitch(self, x):
        for i in range(0, 10, 2):
            x = self.causal_conv(x, f"f0_predictor.condnet.{i}", lookahead=i == 0)
            x = nn.elu(x)
        return mx.abs(self.linear(x, "f0_predictor.classifier"))

    def excitation(self, pitch):
        hop = 480
        harmonics = mx.arange(1, 10, dtype=mx.float32)
        increments = (pitch * harmonics / 24000) % 1
        phase = mx.repeat(mx.cumsum(increments, axis=1), hop, axis=1) * (2 * math.pi * hop)
        voiced = mx.repeat(pitch > 10, hop, axis=1)
        noise = mx.random.uniform(shape=phase.shape, key=mx.random.key(0))
        signal = 0.1 * mx.sin(phase) * voiced + mx.where(voiced, 0.003, 0.1 / 3) * noise
        return mx.tanh(self.linear(signal, "m_source.l_linear"))[..., 0]

    def stft(self, source):
        padded = mx.pad(source, [(0, 0), (8, 8)], mode="reflect")
        frame_index = mx.arange(0, source.shape[1] + 1, 4)[:, None] + mx.arange(16)
        frames = padded[:, frame_index] * self.window()
        spectrum = mx.fft.rfft(frames)
        return mx.concatenate((spectrum.real, spectrum.imag), axis=-1)

    def istft(self, spectrum):
        window = self.window()
        frames = mx.fft.irfft(spectrum, n=16) * window
        # A 16-sample window with a 4-sample hop overlaps four frames.
        signal, energy = 0, 0
        for i in range(4):
            block = frames[..., i * 4 : (i + 1) * 4]
            pad = [(0, 0), (i, 3 - i), (0, 0)]
            signal = signal + mx.pad(block, pad)
            energy = energy + mx.pad(
                mx.broadcast_to(mx.square(window[i * 4 : (i + 1) * 4]), block.shape),
                pad,
            )
        signal = signal.reshape(1, -1)[:, 8:-8]
        energy = energy.reshape(1, -1)[:, 8:-8]
        return signal / energy

    @staticmethod
    def window():
        return 0.5 - 0.5 * mx.cos(mx.arange(16, dtype=mx.float32) * (2 * math.pi / 16))


class Acoustic:
    sample_rate = 24000

    def __init__(self, weights=WEIGHTS):
        self.flow = Flow(weights / "acoustic-flow.safetensors")
        self.hift = HiFT(weights / "acoustic-hift.safetensors")

    def render(self, tokens, prompt_tokens, prompt_feat, embedding):
        """Decode integer tokens and voice conditioning to mono 24 kHz float samples."""
        tokens = np.asarray(tokens, dtype=np.int32).reshape(-1)
        prompt_tokens = np.asarray(prompt_tokens, dtype=np.int32).reshape(-1)
        prompt_feat = np.asarray(prompt_feat, dtype=np.float32).reshape(-1, 80)
        embedding = np.asarray(embedding, dtype=np.float32).reshape(192)
        if not len(tokens):
            raise ValueError("No speech tokens to decode")
        if len(prompt_feat) != 2 * len(prompt_tokens):
            raise ValueError("Expected two mel frames per prompt token")
        mel = self.flow.mel(tokens, prompt_tokens, prompt_feat, embedding)
        return np.asarray(self.hift.wave(mel)).reshape(-1)

    def stream(self, token_iter, prompt_tokens, prompt_feat, embedding):
        """Yield smooth 24 kHz mono float32 chunks as speech tokens arrive."""
        prompt_tokens = np.asarray(prompt_tokens, dtype=np.int32).reshape(-1)
        prompt_feat = np.asarray(prompt_feat, dtype=np.float32).reshape(-1, 80)
        embedding = np.asarray(embedding, dtype=np.float32).reshape(192)
        overlap_samples = 480
        fade = 0.5 * (
            1.0
            - np.cos(np.pi * (np.arange(overlap_samples, dtype=np.float32) + 0.5) / overlap_samples)
        )
        first_chunk = 28
        chunk_size = 64
        lookahead = 4
        prompt_tail = 25
        hift_context = 4

        tokens = []
        emitted = 0
        next_emit = first_chunk + lookahead
        p_tok = prompt_tokens
        p_mel = prompt_feat
        hift_ctx = None
        held = None

        def render_slice(use_tokens, trim_lookahead):
            mel = self.flow.mel(use_tokens, p_tok, p_mel, embedding)
            if trim_lookahead:
                mel = mel[:, : -2 * trim_lookahead]
            mel_np = np.asarray(mel[0])
            if hift_ctx is not None:
                full_mel = mx.concatenate((mx.array(hift_ctx)[None], mel), axis=1)
                wav = np.asarray(self.hift.wave(full_mel)).reshape(-1)
                prefix = (len(hift_ctx) - 1) * overlap_samples
                wav = wav[prefix:]
                wav[:overlap_samples] = held * (1.0 - fade) + wav[:overlap_samples] * fade
            else:
                wav = np.asarray(self.hift.wave(mel)).reshape(-1)
            return wav, mel_np

        for token in token_iter:
            tokens.append(token)
            if len(tokens) == next_emit:
                use_tokens = np.array(tokens[emitted:], dtype=np.int32)
                wav, mel_np = render_slice(use_tokens, lookahead)
                keep_end = len(tokens) - lookahead
                tail_start = max(0, keep_end - prompt_tail)
                p_tok = np.array(tokens[tail_start:keep_end], dtype=np.int32)
                p_mel = mel_np[-2 * len(p_tok) :]
                hift_ctx = mel_np[-hift_context:]
                held = wav[-overlap_samples:].copy()
                yield wav[:-overlap_samples]
                emitted = keep_end
                next_emit = emitted + chunk_size + lookahead

        if emitted < len(tokens):
            use_tokens = np.array(tokens[emitted:], dtype=np.int32)
            wav, _ = render_slice(use_tokens, 0)
            yield wav
        elif held is not None:
            yield held
