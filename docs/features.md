# Features

What MimiVox does beyond plain captions, and the API or setting behind each feature. The macOS
app's own how-to table is in [macos/README.md](../macos/README.md#using-it).

## Interpreter on macOS

Select **Interpreter** in the sidebar. Outgoing English speech uses Index-Echo 2B on
Apple Silicon. **My voice (live)** uses each English phrase as its own voice sample.
You can also select a saved recording or Kyoko. Incoming captions still use the Live models.

In the packaged app, select **Download model** once (3.7 GB). Keep the Mac online
until the download finishes. Select **Retry download** after a connection error.
MimiVox checks each file and stores it in `~/Library/Application Support/MimiVox/EchoMLX/weights`.
You can then use Speak offline. No Hugging Face account is necessary.
For a Swift development build only, run `scripts/setup_echo_mlx.sh` with `uv` installed.

1. Select **Speak** for outgoing speech. Select **Speak + captions** to also see English captions
   for Japanese system audio. For both directions, end any existing Live session, turn off
   Read Aloud, and use the built-in system audio capture option on macOS 14.2 or later.
2. Select your physical microphone. Choose headphones for private playback. For a call, select **BlackHole 2ch** here and as the call's microphone.
   A voice test also plays through the selected device.
3. Select **Start**. Speak English and pause between thoughts. **Stop** cancels queued speech.
   Leaving this screen also stops the interpreter. The incoming Live session uses the usual
   meeting history settings. Outgoing microphone clips stay in memory.

The app sends each completed phrase to a private local process. The transcript and
Japanese audio arrive together after a pause. Echo chooses the phrasing and formality.
It does not apply the meeting glossary. The separate `POST /api/interpret` text API
remains available for older clients.

### Optional local voice

1. In **Interpreter**, select your microphone and **Record my voice**.
2. Select Japanese or English. Select **Record** and read the line in a quiet room.
   Select **Stop recording** after 5 seconds or let the recorder stop at 10 seconds.
3. Correct the transcript if your words differed. Choose headphones or speakers under
   **Listen on**. **Play recording** plays your original. If you already have
   Qwen3-TTS, you can also preview Japanese. Echo uses the saved recording during
   translation, so the preview can sound different.
4. Select **Use this voice** to save and select the voice. **Cancel** leaves your previous
   voice in place. Switch back to Kyoko in the Voice menu at any time.

MimiVox stores your recording and transcript under
`~/Library/Application Support/MimiVox/InterpreterVoice/Reference`. Meeting history
settings do not remove them. Earlier installations may also have the original reference
in the parent folder. For a file import, run
`scripts/setup_interpreter_voice.sh reference.wav transcript.txt` with a 5 to 10 second
mono 24 kHz 16-bit PCM recording and an exact UTF-8 transcript.

## Captions

- **Context translation.** CAT gets the previous three lines, so pronouns and dropped subjects
  resolve. Japanese words that CAT would otherwise leave in the output (部長, product names) are
  blocked, and numbers are checked against the source with one retry.
- **Revisions.** When the VAD splits one sentence in two, the first caption is rewritten in
  place as a `revision` event.
- **Speaker labels.** "Speaker 1", "Speaker 2" from an optional WeSpeaker model (download it
  from Models). Rename with `POST /api/session/speakers/rename {"id", "label"}`.
- **Confidence flags.** Each caption carries `confidence` (`high|medium|low` with reasons).
  Medium and low captions get a marker; exports include it. Recalibrate with
  `scripts/confidence_report.py`.
- **Quiet speakers.** The VAD gates on the room's noise floor, so soft voices are captioned.

**Glossaries.** Profiles of `source,target` entries in Settings, or a CSV/TSV/JSON file. A
Japanese target fixes what Whisper hears; a Latin target is a term substituted before
translation. Pick one per meeting (`glossary_profile` on `/api/session/start`, or
`--glossary-profile` in the CLI).

**Language pairs.** `ja→en` (default), `zh→en`, `ko→en` and `en→ja`, chosen in the app's
source menu, the web picker, `/api/session/start` (`source_lang`, `target_lang`) or the CLI.
Pairs other than JA→EN need the Qwen model (see Meeting notes). See `docs/language-pairs.md`.

**Reply in Japanese.** Write a reply in English and get Japanese plus a back-translation to
check it (Live Meeting → Reply in Japanese, or the EN→JA toggle in Quick Translate).
`POST /api/translate {"text", "direction": "en-ja"}`.

**Floating captions (HUD).** Font size; English, bilingual or Japanese; click a line to see its
other language; star to pin lines, then copy or export them (`<id>.pinned.md`). Read-aloud
speaks captions through the default output (use headphones), off on every launch. See
`docs/hud-readout.md`.

**Falling behind.** A health pill shows when captions lag and why (GPU busy, slow ASR, heat).
**Catch up** either skips translating queued lines (`fast`) or skips queued audio (`skip`), and
the transcript marks every skip. After the meeting, Review Sessions → **Recover skipped captions** fills
them in. Setting `catch_up_mode`: `off`, `manual` or `auto`. See `docs/latency-health.md`.

**Meeting auto-start (macOS).** When Zoom, Teams, Webex, Slack, FaceTime or a browser starts
playing call audio, the app offers to start captions. Settings → Meeting apps sets, per app,
whether to offer and whether its audio is captured (Default, Only this, Never capture).

**Meeting notes and Ask.** On-device with Qwen3-4B (mlx_lm). Download it with
`POST /api/models/download {"notes_llm": true}`; it loads on first use and unloads after 5 idle
minutes.

- `POST /api/session/notes {"session_id"?, "regenerate"?}` returns English and Japanese
  summaries, decisions and action items, each citing transcript lines.
- `POST /api/session/ask {"question", "session_id"?}` answers from the transcript so far.

**Meeting library.** Search past meetings by Japanese or English text, speaker, tag and date
(macOS: Review Sessions → Meeting library). Clicking a result opens the meeting at that line.
`GET /api/sessions/search?q&since&until&speaker&tag`, `POST /api/sessions/{id}/tags`.

**Learning mode.** For people studying Japanese; off by default (Settings, or
`POST /api/settings {"learning_mode": true}`). Japanese captions get furigana and a hover gloss
from a packaged JMdict subset. Review lists "Words from this meeting", exportable as CSV or an
Anki deck (`POST /api/session/vocabulary/export?format=csv|anki`).
