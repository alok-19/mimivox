"""mimivox.utterance — one VAD utterance waiting on the ASR queue."""

from __future__ import annotations

from dataclasses import dataclass

import numpy as np

from mimivox.config import SAMPLE_RATE


@dataclass(frozen=True, slots=True, eq=False)
class Utterance:
    audio: np.ndarray
    enqueued_at: float
    """time.perf_counter() when the utterance was queued."""
    audio_end_s: float
    """Where the utterance ends on the session's audio timeline."""
    vad_wait_s: float = 0.0
    skip_translation: bool = False

    @property
    def duration_s(self) -> float:
        return len(self.audio) / SAMPLE_RATE
