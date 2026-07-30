# quill

A local-first macOS meeting recorder + transcriber with a native dashboard and
menu-bar control. One click records your mic and all system audio as two
separate tracks; when you stop, quill transcribes both on-device and writes a
speaker-tagged transcript.
By default, nothing leaves the machine. The optional Google export sends the
finished transcript and matched Calendar context to a Google Doc; raw audio is
never uploaded.

Named for the feather. Sibling of [parrot](https://github.com/digimata/parrot),
same skeleton: single Swift binary, native SwiftUI window, menu-bar tray, no app
bundle.

## Install

```sh
cd quill
swift build -c release
sudo cp .build/release/quill /usr/local/bin/quill
quill install --launch-at-login   # optional — runs in the background on login
```

**Requires:** macOS 15+ (Core Audio process taps for system audio — no
virtual device, no kernel extension). Apple Silicon recommended for
transcription speed.

## How to use

1. **Run it** (`quill` in a terminal, or the LaunchAgent). The Quill dashboard
   opens and the feather remains available in the menu bar.
2. **Choose Start recording** in the window or menu. First use prompts for
   microphone and System Audio Recording permissions. While recording, the
   window shows a live timer, the feather turns red, and macOS shows the purple
   recording indicator.
3. **Choose Stop recording** when the meeting ends. The meeting spine shows
   local transcription, Apple summarization, Google export, and audio retention
   progress. Closing the window keeps the menu-bar recorder running.

Each session lands in `~/Recordings/<yyyy.MM.dd-HHmm>/`:

| File | Contents |
|---|---|
| `mic.caf` | your side (default input device, AAC) |
| `system.caf` | everything the Mac played — the other side of the call (AAC) |
| `meta.json` | start/end timestamps, duration, per-track start offsets |
| `transcript.json` | canonical transcript — engine provenance + timed, speaker-tagged segments |
| `transcript.md` | the same transcript rendered for reading |
| `summary.json` | structured on-device summary with engine provenance |
| `summary.md` | readable on-device summary |
| `transcribe.log` | transcription progress/errors for this session |
| `google-doc.json` | successful Google export receipt + document URL (when enabled) |
| `retention.json` | raw-audio deletion receipt (after the retention period) |

The dashboard shows the active pipeline and complete meeting history. For a
terminal-level trace of one session, follow its log:

```sh
tail -f ~/Recordings/<yyyy.MM.dd-HHmm>/transcribe.log
```

The log is created as soon as model preparation starts, including during the
one-time model download. A completed local transcript appears as
`transcript.md`; a successful Google export adds `google-doc.json`.

Two tracks on purpose: speech models do better on clean single-source audio,
and mic-vs-system is free two-party diarization — `me` vs `them` with no
speaker-identification model. CAF on purpose: unlike m4a, it needs no
finalization pass — if the process dies mid-meeting, everything already
written is still readable.

## Transcription

Built in, on-device, automatic. The default engine is **Parakeet TDT 0.6B v2**
(English) via [FluidAudio](https://github.com/FluidInference/FluidAudio)'s
Core ML port — roughly 20 seconds per hour of audio on Apple Silicon. Models
(~600 MB) download once on first transcription; `quill doctor` tells you
whether they're already cached so you're never downloading after an important
meeting.

Each track is transcribed separately, shifted by its start offset so both
share one clock, and merged by timestamp. Jobs run in a serial queue — you can
start a new recording while the last one transcribes. Unfinished jobs resume
on next launch (the filesystem is the queue: a session with `meta.json` but no
`transcript.json` is pending). Failures append to the session's
`transcribe.log` and never block later jobs.

The engine sits behind a small protocol; a Whisper engine (WhisperKit
large-v3-turbo) is planned as the fallback / re-transcription option.

## On-device meeting summaries

On macOS 26+, Quill can summarize completed transcripts with Apple's
Foundation Models framework. It uses the Mac's system language model: there is
no API key, server request, usage charge, or cloud fallback. Apple Intelligence
must be enabled and its model must be ready.

Long meetings are handled hierarchically. Quill splits the timed transcript to
fit the model's context window, summarizes each consecutive section, then
recursively combines those notes. Structured responses are allowed to finish
within the remaining context window instead of being cut at a fixed output
limit; a malformed response gets one smaller, deterministic retry. The final
result includes an overview, key points, decisions, action items, and open
questions. Evidence timestamps, low-information filtering, and deterministic
grounding checks discard unsupported or garbled tasks, owners, deadlines,
decisions, and questions rather than trusting generated structure blindly.

Only sessions started while `summarization.enabled` is true are summarized
automatically. A summary failure never loses or blocks the local transcript,
and Google export proceeds without a summary. Use `quill summarize <dir>` for
an intentional historical backfill.

## Config

Optional, at `~/.config/quill/config.json`:

```json
{
  "recordings_dir": "~/Recordings",
  "transcription": { "enabled": true, "engine": "parakeet" },
  "summarization": { "enabled": true, "engine": "apple" },
  "retention": {
    "audio_days": 7,
    "require_transcript": true,
    "require_google_export": true
  },
  "google": {
    "enabled": true,
    "oauth_client_file": "~/.config/quill/google-oauth.json",
    "calendar_id": "primary",
    "include_event_description": true
  },
  "on_stop": "my-hook"
}
```

- `recordings_dir` — where sessions land. Resolution order: `--out` flag >
  config > `~/Recordings`.
- `transcription.enabled` — set `false` to just record.
- `summarization.enabled` — generate a meeting summary with Apple's on-device
  model after transcription (default false).
- `summarization.engine` — currently `apple`; Quill has no cloud fallback.
- `mic_voice_processing` — Apple's echo cancellation on the mic (default off).
  Set `true` when recording meetings through the speakers, so playback doesn't
  bleed into the mic track and get transcribed twice as "me". The trade: while
  the voice unit is live, macOS ducks other playback slightly (`.min` ducking
  is configured, but it can't be zeroed). On headphones there's no echo to
  cancel, so raw capture is the better default.
- `retention.audio_days` — permanently delete `mic.caf` and `system.caf`
  after this many days (default 7). Set `0` to retain audio indefinitely.
- `retention.require_transcript` — wait for `transcript.json` before deleting
  audio (default true).
- `retention.require_google_export` — also wait for a successful
  `google-doc.json` export receipt. It defaults to the value of
  `google.enabled`, so an enabled Google workflow does not delete the source
  audio before the Doc exists.
- `google.enabled` — opt into Calendar lookup and Docs export (default false).
- `google.oauth_client_file` — a Google Cloud **Desktop app** OAuth credential
  JSON. OAuth user tokens are stored separately in macOS Keychain.
- `google.calendar_id` — Calendar to query (default `primary`).
- `google.include_event_description` — include the matched event description
  in the document (default true).
- `on_stop` — shell command spawned with the session directory as its
  argument, **after the transcript is written** (or right after recording if
  transcription is disabled). Wire it to whatever comes next: summarization,
  filing, indexing.

## CLI

```sh
quill                        # run the menu-bar daemon (^C to quit)
quill run --out <dir>        # custom recordings root (default ~/Recordings)
quill doctor                 # check permissions, recordings folder, models
quill summarize <dir>        # locally summarize one completed transcript
quill summarize <dir> --force # replace that session's existing summary
quill retention --dry-run    # show audio currently eligible for deletion
quill retention              # apply the configured retention policy now
quill google status          # inspect config + Keychain authorization
quill google auth            # authorize using the system browser
quill google export <dir>    # manually export one completed session
quill google logout          # remove the OAuth token from Keychain
quill install --launch-at-login
quill install --uninstall
```

## Google Calendar → Docs

This integration is optional and post-meeting: recording and transcription
remain local. After `transcript.md` is complete, Quill reads events around the
recording time, chooses the non-cancelled event with the greatest time overlap,
and creates a Google Doc containing the event title, date, optional description,
optional `summary.md`, and transcript. The document uses native Docs styles for
the title, section headings, metadata, timestamps, and speaker labels rather
than displaying Markdown syntax. Each new document has a **Summary** tab for
Calendar context and the Apple on-device summary, plus a **Transcript** tab for
the complete timestamped conversation. A successful export writes
`google-doc.json`; interrupted exports reconcile both tab IDs and recovery
markers before writing, so they do not duplicate tabs or content. If a local
summary initially fails and the Summary tab receives the explicit fallback,
a later successful local retry replaces only that fallback sentence in the
same tab. The refresh is tab-scoped and revision-guarded, preserving Calendar
context, the Transcript tab, and user content elsewhere in the document.
Only sessions started while `google.enabled` is true are auto-exported; enabling
it later never backfills historical transcripts. Use `quill google export
<dir>` when you deliberately want to export an older session.

Setup:

1. In a Google Cloud project, enable the
   [Google Docs API](https://developers.google.com/workspace/docs/api/how-tos/overview)
   and [Google Calendar API](https://developers.google.com/workspace/calendar/api/guides/overview).
2. Configure the OAuth consent screen and create a **Desktop app** OAuth client.
   Download its JSON to `~/.config/quill/google-oauth.json`.
3. Add the `google` config above, then run `quill google auth`.
4. Run `quill google status` and export a short test session before relying on
   it for a meeting.

Quill requests only `drive.file` (files it creates) and
`calendar.events.owned.readonly` (read-only events owned by you). It uses the
system browser, a one-shot loopback callback, PKCE, and macOS Keychain. The
default Calendar scope intentionally excludes events merely shared with you;
supporting shared calendars would require the broader
`calendar.events.readonly` scope.

Privacy boundary: mic/system audio, ASR, and Apple summarization stay local.
Only after those stages complete does the optional export send transcript text,
the local summary, and matched event title/description to Google, subject to the
Google account and Workspace retention policies. Google does not generate the
summary.

## Stack

- **Swift** — single SPM executable target
- **Core Audio process tap** (`AudioHardwareCreateProcessTap`, macOS 14.2+) —
  system audio capture via a private aggregate device
- **AVAudioEngine** — mic capture
- **AVAudioFile** — streaming AAC encode into CAF
- **FluidAudio / Parakeet** — on-device Core ML transcription
- **SwiftUI + NSWindow** — native recording dashboard and meeting history
- **NSStatusItem** — compact menu-bar control that remains after closing the
  dashboard

## Gotchas

- A global tap records *everything* the Mac plays — notification dings,
  music, all of it. Don't play Spotify during meetings (or ask for a
  per-process picker if it bothers you).
- If recordings come out silent, check System Settings → Privacy & Security →
  Screen & System Audio Recording.
- Parakeet v2 is English-only. Other languages will come with the Whisper
  engine.
- The binary embeds its Info.plist (`__TEXT,__info_plist`) so TCC can
  attribute permissions to quill itself when running as a LaunchAgent.
