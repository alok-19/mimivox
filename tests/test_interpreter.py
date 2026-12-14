from __future__ import annotations

import numpy as np
import pytest
from fastapi.testclient import TestClient

from mimivox import models_service, notes_llm
from mimivox.api_adapter import api_state
from mimivox.server import app


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setattr(app.state, "api_token", "interpreter-test")
    return TestClient(
        app, base_url="http://127.0.0.1", headers={"Authorization": "Bearer interpreter-test"}
    )


@pytest.fixture
def recognizer(monkeypatch):
    monkeypatch.setattr(type(api_state), "is_running", property(lambda self: True))
    monkeypatch.setattr(models_service, "model_present", lambda _: (True, "", "/cached"))
    monkeypatch.setattr(
        api_state,
        "settings",
        {"glossary_terms": [{"source": "MimiVox", "target": "ミミボックス"}]},
    )

    def transcribe(audio, **kwargs):
        assert kwargs["language"] == "en"
        assert kwargs["initial_prompt"] == "MimiVox."
        return {"text": "Could you check MimiVox?"}

    monkeypatch.setattr("mlx_whisper.transcribe", transcribe)
    monkeypatch.setattr(notes_llm, "load", lambda **_: None)


def test_interpreter_returns_spoken_japanese_during_a_caption_session(
    client, recognizer, monkeypatch
):
    def generate(messages, *, max_tokens):
        assert "ミミボックス" in messages[0]["content"]
        return '{"japanese":"ミミボックスを確認してもらえますか？"}'

    monkeypatch.setattr(notes_llm, "generate", generate)
    clip = np.full(16000, 0.05, dtype="<f4").tobytes()
    response = client.post("/api/interpret", content=clip)
    assert response.status_code == 200
    assert response.json() == {
        "english": "Could you check MimiVox?",
        "japanese": "ミミボックスを確認してもらえますか？",
    }


def test_interpreter_silence_does_not_need_a_model(client, monkeypatch):
    monkeypatch.setattr(models_service, "model_present", lambda _: pytest.fail("loaded on silence"))
    response = client.post("/api/interpret", content=np.zeros(16000, dtype="<f4").tobytes())
    assert response.json() == {"english": "", "japanese": ""}


def test_interpreter_rejects_malformed_clip_and_no_auth(client):
    assert client.post("/api/interpret", content=b"bad").status_code == 400
    invalid = np.full(16000, np.nan, dtype="<f4").tobytes()
    assert client.post("/api/interpret", content=invalid).status_code == 400
    assert (
        client.post("/api/interpret", headers={"Authorization": "Bearer wrong"}).status_code == 401
    )


def test_interpreter_does_not_pass_commentary_to_voice(client, recognizer, monkeypatch):
    monkeypatch.setattr(
        notes_llm,
        "generate",
        lambda *a, **kw: '{"japanese":"日本語訳：ミミボックスを確認してもらえますか？"}',
    )
    clip = np.full(16000, 0.05, dtype="<f4").tobytes()
    assert client.post("/api/interpret", content=clip).status_code == 500


def test_activity_uses_a_separate_stream_and_checks_frames(client):
    path = "/api/interpret/activity?stream=598361e2-46dc-458f-ad0c-7f604a629c50"
    assert client.post(path, content=b"bad").status_code == 400
    silence = np.zeros(1536, dtype="<f4").tobytes()
    scores = client.post(path, content=silence).json()
    assert len(scores) == 3 and max(scores) < 0.35


def test_preview_does_not_translate(client, recognizer, monkeypatch):
    monkeypatch.setattr(notes_llm, "generate", lambda *_: pytest.fail("translated a preview"))
    clip = np.full(16000, 0.0005, dtype="<f4").tobytes()
    response = client.post("/api/interpret?preview=true", content=clip)
    assert response.json() == {"english": "Could you check MimiVox?", "japanese": ""}


def test_retries_rude_address_before_speaking(client, recognizer, monkeypatch):
    replies = iter(['{"japanese":"お前、聞こえる？"}', '{"japanese":"聞こえますか？"}'])
    monkeypatch.setattr(notes_llm, "generate", lambda *a, **kw: next(replies))
    clip = np.full(16000, 0.05, dtype="<f4").tobytes()
    assert client.post("/api/interpret", content=clip).json()["japanese"] == "聞こえますか？"
