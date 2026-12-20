"""CAMPPlus speaker embedding for a single unpadded utterance."""

import mlx.core as mx
import mlx.nn as nn


class Speaker:
    def __init__(self):
        self.w = mx.load("weights/speaker.safetensors")

    def conv(self, x, key, stride=1, dilation=1):
        k = self.w[key + ".weight"]
        if k.ndim == 4:
            y = mx.conv2d(x, k, stride=(stride, 1), padding=k.shape[1] // 2)
        else:
            y = mx.conv1d(
                x,
                k,
                stride=stride,
                padding=dilation * (k.shape[1] // 2),
                dilation=dilation,
            )
        return y + self.w.get(key + ".bias", 0)

    def norm(self, x, key):
        return x * self.w[key + "/batchnorm.scale"] + self.w[key + "/batchnorm.bias"]

    def __call__(self, features):
        x = nn.relu(self.conv(mx.array(features.T)[None, :, :, None], "head/conv1"))
        for stage in (1, 2):
            for unit in (0, 1):
                key = f"head/layer{stage}/layer{stage}.{unit}/"
                skip = x if unit else self.conv(x, key + "shortcut/shortcut.0", 2)
                y = nn.relu(self.conv(x, key + "conv1", 1 if unit else 2))
                x = nn.relu(skip + self.conv(y, key + "conv2"))
        x = nn.relu(self.conv(x, "head/conv2", 2))
        x = x.transpose(0, 2, 3, 1).reshape(1, -1, 320)
        x = nn.relu(self.conv(x, "xvector/tdnn/linear", 2))
        length = x.shape[1]
        for block, count in enumerate((12, 24, 16), 1):
            for layer in range(1, count + 1):
                key = f"xvector/block{block}/tdnnd{layer}/"
                y = nn.relu(self.norm(x, key + "nonlinear1"))
                y = nn.relu(self.conv(y, key + "linear1"))
                key += "cam_layer/"
                local = self.conv(y, key + "linear_local", dilation=1 if block == 1 else 2)
                pools = [y[:, i : i + 100].mean(1, keepdims=True) for i in range(0, length, 100)]
                context = mx.concatenate(pools, axis=1) + y.mean(1, keepdims=True)
                gate = mx.sigmoid(
                    self.conv(nn.relu(self.conv(context, key + "linear1")), key + "linear2")
                )
                x = mx.concatenate([x, local * mx.repeat(gate, 100, axis=1)[:, :length]], axis=-1)
            key = f"xvector/transit{block}/"
            x = self.conv(nn.relu(self.norm(x, key + "nonlinear")), key + "linear")
        x = nn.relu(x)
        stats = mx.concatenate([x.mean(1), mx.std(x, axis=1, ddof=1)], axis=-1)
        return self.norm(
            self.conv(stats[:, None], "xvector/dense/linear"), "xvector/dense/nonlinear"
        ).flatten()
