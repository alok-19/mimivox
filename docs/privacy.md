# Privacy

Once the models are downloaded, nothing leaves the Mac unless you turn on online
interpretation. This page covers that exception, what MimiVox stores, for how long, and how to
lock it offline.

## Online interpretation

The macOS app can interpret your English into Japanese during a meeting. It runs on the Mac by
default. The online engine starts only after you approve it in the app.

- While interpretation is on and the meeting is captioning, your microphone audio, silence
  included, goes to OpenAI's Realtime translation API. OpenAI returns English and Japanese text
  and Japanese speech. OpenAI's own terms decide what it keeps.
- Pausing or ending the meeting, or turning interpretation off, closes the connection and the
  microphone. Meeting audio from other people, captions, notes and glossaries are not sent.
- OpenAI bills your API key about $0.034 per minute of audio.
- The key is kept in your login Keychain. **Remove key** deletes it and returns to the on-device
  engine.
- MimiVox does not save interpreter audio or text, with either engine.

## Storage and offline lock

- **Offline lock (opt-in).** Model downloads always work by default. Start the server with
  `MIMIVOX_OFFLINE=1` to lock it: once the Whisper, Haas-ja and translation models are cached, it sets
  `HF_HUB_OFFLINE=1` and `TRANSFORMERS_OFFLINE=1` and refuses model downloads. `/api/status`
  reports `privacy.offline_locked`, and the macOS app then disables online interpretation.
- **Retention.** Setting `retention_policy`: `forever`, `30d`, `7d`, `1d` or `none` (save no
  transcripts). Expired sessions, exports, logs and saved audio are deleted on start, hourly
  and when the policy changes. `DELETE /api/sessions` deletes all history.
- **Audio.** MimiVox saves no meeting audio, with one exception: speech skipped by catch-up
  `skip` mode is kept with the session (`<id>.gaps/`) so it can be recovered later. It is not
  saved under `none` and is deleted with the session.
- **Capture.** System-audio capture can exclude apps (Settings → Meeting apps → Never capture).
- **For new features.** Anything derived from a session (an index, a cache) should register
  `session_archive.register_delete_hook(fn)` so deletes and expiry reach it.

Data lives in `data/` when run from source, and in `~/Library/Application Support/MimiVox` for
the app. `MIMIVOX_DATA_DIR` overrides both.
