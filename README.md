# Better Meeting

Better Meeting records a display, system audio, and your microphone from the
macOS menu bar. When you stop, it transcribes the audio on your Mac with
Parakeet or Whisper. Each meeting gets its own folder with the recording and a
Markdown transcript.

Project website: [kremnyi.github.io/better-meeting-menubar](https://kremnyi.github.io/better-meeting-menubar/)

<img src="docs/menu-bar.png" alt="Better Meeting menu with upcoming calendar meetings above a search field and recorded meeting rows, each with an action button" width="304">

The app's menu, shown with fictional calendar events and meetings.

- [Requirements](#requirements)
- [Install with Homebrew](#install-with-homebrew)
- [Permissions](#permissions)
- [Privacy and model storage](#privacy-and-model-storage)
- [Record a meeting](#record-a-meeting)
- [Features](#features)
- [Options](#options)
- [Saved meetings](#saved-meetings)
- [Update the app](#update-the-app)
- [Uninstall](#uninstall)
- [Limits](#limits)
- [Build from source](#build-from-source)
- [Project origin and license](#project-origin-and-license)

## Requirements

- A Mac with Apple Silicon and macOS 15 or later.
- Disk space for one speech model. The default Parakeet Ultra model is about
  630 MB, and Parakeet v3 is about 470 MB. Whisper models are about 490 MB
  (Small), 1.6 GB (Large v3 Turbo, the Whisper default), or 3.1 GB (Large v3).
  Speaker labels add about 11 MB.
- Free space for recordings. The app does not start a recording with less than
  250 MB free and warns below 2 GB. If free space falls below 250 MB plus
  2 MB for each recorded minute during a recording, the app stops and saves it,
  then transcribes it.

## Install with Homebrew

```bash
brew tap --custom-remote kremnyi/better-meeting https://github.com/kremnyi/better-meeting-menubar
brew install --cask kremnyi/better-meeting/better-meeting
open -a "Better Meeting"
```

The cask downloads the app from [GitHub Releases](https://github.com/kremnyi/better-meeting-menubar/releases)
and verifies its SHA-256 checksum.

For beta builds, install `better-meeting@beta` instead. It follows each beta and
the stable release that ends a beta series. The two casks install the same app,
so uninstall one before you install the other. Homebrew asks you to trust a
cask from a third-party tap once:

```bash
brew trust --cask kremnyi/better-meeting/better-meeting@beta
brew install --cask kremnyi/better-meeting/better-meeting@beta
```

The stable cask follows stable releases only. If you installed it and then
updated to a beta in the app, `brew reinstall` puts the stable release back.

### Direct download

Download the ZIP from [GitHub Releases](https://github.com/kremnyi/better-meeting-menubar/releases),
extract it, and move the app to `/Applications`. Xcode is not required.

### First launch

Releases use a self-signed certificate. They have no Apple Developer ID and are
not notarized. If macOS blocks the first launch, try to open the app once, then
go to **System Settings → Privacy & Security** and click **Open Anyway**. See
[Apple's instructions](https://support.apple.com/102445). Managed Macs may not
allow this exception. All releases use the same certificate, so macOS
recognizes the app after updates.

## Permissions

- **Screen & System Audio Recording** (required): captures the display and the
  meeting audio. Audio-only recordings need it too, for system audio. After you
  grant it, use **Restart Better Meeting** in the menu.
- **Microphone** (required): records your side of the meeting.
- **Notifications** (optional): recording warnings and transcription results.
  The app asks when your first recording starts.
- **Calendars** (optional): full read access, which macOS requires to read
  events. The app asks only when you turn on **Use calendar** in
  **Options → Meetings** and then click **Allow calendar access**. It never
  edits events.

If access is blocked, the menu shows **Open System Settings**. Automatic meeting
detection needs no extra permission: macOS only reports which app uses the
microphone, not what it records.

## Privacy and model storage

Recording, transcription, speaker labels, screenshots, screen text (OCR), and
automatic naming run on your Mac. The app does not upload meetings, transcripts,
or calendar details. Only two things use the network:

- **Model downloads.** Speech and speaker models download from Hugging Face
  once per selected model. After that, transcription works offline. Two small
  helper models download the first time a transcription needs them: the
  Parakeet vocabulary check, when your vocabulary has a Latin-script name, and
  call echo cancellation, when a call played through the speakers.
- **Updates.** The app checks GitHub for updates and downloads them from there.

**Open in** gives a meeting to Claude app, Claude Code, Codex app, or Codex CLI. The app
sends nothing itself. The AI app uploads the transcript to Anthropic or OpenAI
only when you send a message there. The same is true for the MCP server: it only
reads your meeting folder, and the AI app sends what it reads.

Models are stored in `~/Library/Application Support/BetterMeeting/models/`.
**Options → Transcription → Models** lists each model with its size,
and lets you download or delete it. The two helper models appear there once downloaded. A deleted model downloads again the next
time it is needed. Uninstalling the app keeps models; see [Uninstall](#uninstall).

## Record a meeting

1. Click the Better Meeting icon in the menu bar.
2. Type a meeting name, or leave it empty for an automatic name.
3. Click **Start recording**, or press Return. To record only system audio and
   microphone, open the arrow beside the button and choose **Record audio-only**.
4. Click stop when the meeting ends. The app transcribes the recording, then
   lists the meeting in the menu. Click it to open the transcript.

To discard a recording, click **Cancel recording** and confirm. The recording
moves to the Trash without transcription.

The first time, the app downloads the speech model in the background. You can
record during setup; transcription waits until the model is ready. While a
recording runs, the Mac does not sleep from inactivity.

## Features

- Screen recording or audio-only recording, with live microphone and
  system-audio meters.
- Warnings for silent or disconnected sources and low disk space, also as
  notifications when the menu is closed. A built-in microphone that goes almost
  silent also gets a warning that stays until the recording ends: a call app that
  opens it with voice processing can lower what other apps hear by about 35 dB.
  Any microphone that sends only exact zeros gets **Microphone sends only
  silence**: after 10 seconds when it has sent no sound since the recording
  started, or after 5 minutes when it sent sound before, because noise gates and
  virtual microphones send zeros while you only listen.
- Local transcription with Parakeet Ultra or v3 (25 European languages, automatic
  language detection) or Whisper (more languages, one pass per language
  detected from your list).
- Optional speaker labels (**Speaker 1**, **Speaker 2**) from SpeakerKit. They
  are on by default and describe voices in one meeting, not real names. Your own
  voice is labeled **You** when the microphone alone shows it: on a call, your
  voice is on the microphone at full level and the other side is not. A meeting in
  one room has every voice on the microphone, so it gets no **You** label.
- Automatic meeting titles from the transcript, with Apple's `NaturalLanguage`
  framework.
- Calendar integration: upcoming meetings in the menu, one-click recording named
  after the event, and links to join Google Meet, Zoom, or Teams calls.
- Recording suggestions when a calendar meeting starts, or when another app uses
  the microphone. Both are off by default. Zoom, Teams, FaceTime and Webex are
  suggested after 5 seconds; other apps, messengers and browsers included, after
  30 seconds. The suggestion names the app when macOS tells which one it is.
  With **Detect meetings automatically** on, the app also offers to stop your
  recording when the call ends: when the apps that used the microphone during the
  recording (for at least the same 5 or 30 seconds) leave it for 10 seconds. It
  never starts or stops a recording on its own.
- Search across meeting titles, calendar events, and transcript text, including
  your own edits. Results are ranked: title matches first, then calendar, then
  transcript, and an exact phrase first. A word also finds its other endings
  ("зустріч" finds "зустрічі", "schedule" finds "scheduled"), and a small typo in
  a word of 5 or more letters still matches. Quotes require the exact phrase.
- Rename, re-transcribe with other settings, copy the transcript, show in
  Finder, or move a meeting to the Trash.
- **Open in** Claude app, Claude Code, Codex app, or Codex CLI: starts a new,
  empty conversation with the meeting attached, so you write the prompt there.
  The Claude app gets `transcript.md` as an attachment; the Codex app opens the
  meeting folder; the two CLIs start in Terminal in the meeting folder.
- **MCP server** for Claude Code, the Claude app, Codex app, and Codex CLI: the AI
  app can search and read all your meetings. See [Use with AI apps (MCP)](#use-with-ai-apps-mcp).
- Retry or resume unfinished transcriptions, one at a time or all together. If
  the app stopped twice while it transcribed the same meeting, **Transcribe all**
  skips that meeting and its row says so. You can still transcribe it alone.
- Export bundles with screenshots, screen text, and a timeline for use with
  other tools.
- In-app updates with Sparkle, with optional beta releases.

## Options

Open **Options** in the bottom-left corner of the menu.

- **Recording**: display, microphone, and video resolution and frame rate.
- **Files**: save folder, and automatic export of screenshots and screen text.
- **Meetings**: calendar access and calendars, next meeting in the menu bar, and
  recording suggestions.
- **Transcription**: engine, languages, model, vocabulary hints,
  decoding, speaker labels, and downloaded models.
- **AI apps**: a setup prompt for the MCP server, and a switch that lets AI apps
  read meetings.
- **App & updates**: launch at login, recording time in the menu bar, updates,
  beta releases, and **About Better Meeting**.

### Improving a transcript

- **People talk over each other.** Choose **Parakeet** and record audio only.
  Parakeet can read the microphone and system audio separately. When speaker
  labels are on, simultaneous lines can show **Microphone** and **System audio**.
  With a screen recording, the app can recover some missing phrases if it can
  align the separate microphone file with the mixed audio. Echoes can still
  cause repeated words. Headphones help.
- **Names and technical terms.** In **Transcription → Vocabulary**,
  enter preferred spellings separated by commas, such as `GitHub, RevenueCat`.
  Both engines can join split names such as “Git Hub”. For a repeated mistake,
  enter `Jon -> John`. This replaces every matching whole word or phrase,
  regardless of case. Use it only when the original spelling is always wrong.
  Whisper also gets the preferred names as hints before it transcribes.
- **Language changes.** With Whisper, include every language you expect.
  The app checks short and long samples. A brief switch can still be missed.

Both engines can raise quiet speech in a temporary copy. The recording and
exported audio stay unchanged. **Re-transcribe…** applies changes to an
existing meeting and replaces any manual edits to its transcript.

## Use with AI apps (MCP)

Better Meeting includes a local MCP server. It is the app's own binary started as
`BetterMeeting mcp`. The AI app starts it when it needs it; the menu bar app does
not have to run. The server reads your save folder and changes nothing in it.

1. Open **Options → AI apps**, click **Copy setup prompt**, and turn on
   **Let AI apps read meetings**.
2. Paste the prompt into Claude Code (also the Claude app's Code tab) or Codex.
   Each one adds the server only to its own settings. All of them use the same
   command: the app's binary with the argument `mcp`. Run Better Meeting from
   Applications first: the AI app keeps the path it was given.
3. Restart the AI app.

Claude chat (not its Code tab) reads servers from `claude_desktop_config.json`.
Add the same command there under `mcpServers` to use your meetings in chat.

Under the switch, the page shows which AI app last read your meetings and when,
or which app connected and has not read anything yet.

**Let AI apps read meetings** is off by default. While it is off, the server
answers every tool and resource request with an error. A change applies at once,
without a restart of the AI app. The switch includes audio.

Tools:

| Tool | What it returns |
|---|---|
| `list_meetings` | Meetings, newest first, filtered by date (`2026-11-30`, `today`, `yesterday`, `7d`, `36h`) |
| `search_meetings` | Meetings whose title, transcript, or calendar event matches, best first, each with up to three matching passages and their timecodes |
| `get_meeting` | Metadata, calendar event, and file list |
| `get_transcript` | `transcript.md` (with your edits) or timed segments, for the whole meeting or a time range. Markdown joins a speaker's consecutive lines into turns of up to a minute; `turns: false` keeps one line per segment |
| `get_audio` | Up to 60 seconds of audio as a 16 kHz mono M4A clip, and its file path |
| `get_audio_file` | Path, size, and duration of the full audio file |

Each `transcript.md` is also an MCP resource that you can attach in the AI app.

Clips are saved in `~/Library/Caches/Better Meeting/MCP clips/`. Clips older than a
day are deleted the next time a clip is made. Screen recordings keep microphone
and system audio in one mixed track, so clips cannot separate them. Newer screen
recordings also keep the microphone alone in `microphone.mov`. Some AI models
cannot listen to audio; with those, the AI app can still use the clip's file path
with its own tools.

If you moved the app, copy the setup prompt again: it contains the app's path. When your
save folder is in Documents, macOS can ask the AI app for access to it.

## Saved meetings

Meetings are saved in `~/Documents/Better Meetings` by default. Change the folder
in **Options → Files**. Each meeting has its own folder:

```text
2026-09-04 14.30.00 — Product sync/
├── recording.mp4       screen recording (recording.mov for audio-only)
├── microphone.mov      screen recordings: microphone for speech recovery and the You label
├── audio.m4a           mixed audio for playback and transcription
├── transcript.md       transcript with timestamps
├── transcript.json     timed segments, language tags, speaker IDs
├── metadata.json       title, date, duration, settings, status
└── pass_uk.json        Whisper cache for one language pass
```

Some meetings also have `speaker_turns.json` (speaker labels), `calendar.json`
(started from a calendar event), or `artifacts/` (export bundle). The `pass_*.json`
files are safe to delete.

After a transcript is saved, the app shrinks `recording.mp4` in the background: it
re-encodes the video with the Mac's hardware HEVC encoder at about 450 kbps and the
audio as AAC (up to 128 kbps), which takes a meeting from about 630 MB to about 250 MB per
hour. It runs only while you are not recording or transcribing, and it replaces the
file only when the copy has the same length and tracks, every video frame decodes, and
the file is at least 15% smaller; otherwise your original stays. The file keeps its
name and dates, and a tag in it marks it as done, so it is never re-encoded twice. A
job that a quit or crash interrupted starts again at the next launch. Turn it off in
**Options → Recording → Shrink after transcribing** (under Video); recordings already saved are
not touched.

You can edit `transcript.md`. Search and **Copy Transcript** use your edits.
**Re-transcribe…** replaces the transcript, including your edits.

## Update the app

**Options → App & updates** shows the installed version, release notes, and
**Check for Updates**. Turn on **Download updates automatically** to check in the
background; it is off by default. Turn on **Include beta releases** to also get
beta builds. Sparkle verifies each update with a separate signing key. An update
waits until recording and processing finish.

With Homebrew, finish any recording, quit the app, and run:

```bash
brew update
brew upgrade --cask kremnyi/better-meeting/better-meeting
```

For the beta cask, use `kremnyi/better-meeting/better-meeting@beta`.

## Uninstall

Uninstalling never deletes saved meetings.

- Homebrew: `brew uninstall --cask kremnyi/better-meeting/better-meeting`. Add
  `--zap` to also remove downloaded models and app settings.
- Direct download: delete the app from `/Applications`. To remove models,
  delete them first in **Options → Transcription → Models**, or delete
  `~/Library/Application Support/BetterMeeting/`.

## Limits

- Video capture records one whole display. Window-only capture is not available.
- Transcription and export run one at a time. You can record while a
  transcription runs.
- Speaker labels can need correction. The app does not name speakers.
- Force Quit or power loss during a recording can leave a video that cannot be
  recovered. To quit while the app is working, choose **Finish and quit** or
  **Wait and quit**.
- Whisper can produce text during silence.
- Parakeet supports 25 European languages. Choose Whisper for other languages.
- File import, live captions, and meeting summaries are not included.
- The selected microphone, and for video the selected display, must be
  connected when recording starts.

## Build from source

Source builds require Xcode 26 or newer (Swift 6.2). Install `oxipng` (`brew install oxipng`) to get the smaller app icon. Build with `./scripts/build-app.sh` and test with
`swift test`. [CONTRIBUTING.md](CONTRIBUTING.md) covers signing and releases.

## Project origin and license

This macOS app is based on [GivenFLY/better-meeting](https://github.com/GivenFLY/better-meeting),
which processes existing recordings. The macOS app is made by
[Bohdan Kremnyi](https://kremnyi.com).

Licensed under [Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for attribution.

Third-party credits: [WhisperKit and SpeakerKit](https://github.com/argmaxinc/argmax-oss-swift)
by Argmax (MIT), [FluidAudio](https://github.com/FluidInference/FluidAudio)
(Apache-2.0), and [Sparkle](https://github.com/sparkle-project/Sparkle) (MIT).
[Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) model
weights are © NVIDIA Corporation, CC-BY-4.0, and the
[Parakeet Ultra](https://huggingface.co/moondream/parakeet-ultra) weights, a
post-training of v3 by moondream, are CC-BY-4.0. See
[ThirdPartyNotices.md](ThirdPartyNotices.md) for full license details.
