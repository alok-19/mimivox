"""Single-clip CosyVoice 3 conditioning. All inputs are mono at 16 kHz."""

from typing import NamedTuple

import kaldi_native_fbank as knf
import mlx.core as mx
import mlx.nn as nn
import numpy as np
from mlx_audio.dsp import mel_filters
from scipy.signal import resample_poly
from speaker import Speaker


class Prompt(NamedTuple):
    tokens: np.ndarray
    mel: np.ndarray
    speaker: np.ndarray


def spectrogram(samples, n, hop, sr, bins):
    frames = np.lib.stride_tricks.sliding_window_view(samples, n)[::hop]
    stft = np.fft.rfft(frames * np.hanning(n + 1)[:-1])
    power = np.abs(stft).astype("float32") ** 2
    bank = np.asarray(mel_filters(sr, n, bins, norm="slaney", mel_scale="slaney", precise=True))
    if sr == 16000:
        log = np.log10(np.maximum(power[:-1] @ bank.T, 1e-10))
        return (np.maximum(log, log.max() - 8) + 4) / 4
    return np.log(np.maximum(np.sqrt(power + 1e-9) @ bank.T, 1e-5))


def upsample(x):
    # Match torchaudio's six-lobe Hann sinc, 16 to 24 kHz.
    t = np.arange(-20, 21) * 0.99 / 3
    window = 0.99 / 3 * np.sinc(t) * np.cos(np.clip(t, -6, 6) * np.pi / 12) ** 2
    return resample_poly(x, 3, 2, window=window.astype("float32"))


class Conditioner:
    def __init__(self):
        self.weights = mx.load("weights/prompt.safetensors")
        self.speaker = Speaker()

    def tokenize(self, mel):
        w = self.weights
        x = mx.array(mel[None])
        for conv in ("conv1", "conv2"):
            x = nn.gelu(mx.conv1d(x, w[conv + ".weight"], stride=2, padding=1) + w[conv + ".bias"])
        length = x.shape[1]
        for i in range(12):
            prefix = f"blocks.{i}."

            def linear(x, key, prefix=prefix):
                name = prefix + key
                return x @ w[name + ".weight"] + w.get(name + ".bias", 0)

            def norm(x, key, prefix=prefix):
                name = prefix + key
                return mx.fast.layer_norm(x, w[name + ".weight"], w[name + ".bias"], 1e-5)

            def heads(x):
                return x.reshape(1, length, 20, 64).transpose(0, 2, 1, 3)

            def rope(x):
                return mx.fast.rope(heads(x), 64, traditional=False, base=10000, scale=1, offset=0)

            a = norm(x, "attn_ln")
            q, k, v = [linear(a, "attn." + key) for key in ("query", "key", "value")]
            memory = mx.conv1d(v, w[prefix + "attn.fsmn_block.weight"], padding=15, groups=1280)
            y = mx.fast.scaled_dot_product_attention(rope(q), rope(k), heads(v), scale=0.125)
            x = x + linear(y.transpose(0, 2, 1, 3).reshape(x.shape), "attn.out") + memory + v
            x = x + linear(nn.gelu(linear(norm(x, "mlp_ln"), "mlp.mlp.0")), "mlp.mlp.2")
        code = x @ w["quantizer.project_in.weight"] + w["quantizer.project_in.bias"]
        digits = mx.round(0.999 * mx.tanh(code)).astype(mx.int32) + 1
        return np.asarray(mx.sum(digits * mx.array([3**i for i in range(8)]), axis=-1)[0])

    def __call__(self, x):
        opts = knf.FbankOptions()
        opts.frame_opts.dither = 0
        opts.mel_opts.num_bins = 80
        fb = knf.OnlineFbank(opts)
        fb.accept_waveform(16000, x.tolist())
        features = np.stack([fb.get_frame(i) for i in range(fb.num_frames_ready)])
        features -= features.mean(0)
        speaker = np.asarray(self.speaker(features))
        tokens = self.tokenize(spectrogram(np.pad(x, 200, mode="reflect"), 400, 160, 16000, 128))
        mel = spectrogram(np.pad(upsample(x), 720, mode="reflect"), 1920, 480, 24000, 80)
        n = min(len(tokens), len(mel) // 2)
        return Prompt(tokens[:n], mel[: 2 * n], speaker.flatten())
