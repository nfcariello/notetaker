<p align="center"><img src="docs/icon.png" width="128" alt="NoteTaker icon"></p>

<h1 align="center">NoteTaker</h1>

<p align="center">A private meeting notetaker for macOS that runs on your own Mac.<br>
Records any call, transcribes it with Whisper, and writes structured notes with your own Ollama model.</p>

---

- **Works with any meeting app** (Zoom, Teams, Meet, FaceTime, Slack…). It records what
  your Mac plays plus your microphone, so there's no bot joining the call and no
  virtual audio driver to install.
- **Local by default.** Transcription runs on your Mac, and summaries come from the
  Ollama server you choose: this Mac, or another machine on your network. No accounts,
  no API keys, no cloud.
- **Notes you can act on:** summary, key points, decisions, action items with owners,
  open questions, and the full timestamped transcript.
- **Knows who said what.** Your mic and the call are recorded separately, so your lines
  are always labeled **You**. Voices on the call are told apart as **Speaker 1**,
  **Speaker 2**…, and the summary uses people's names when the conversation reveals them.
- **Offers to record when a call starts.** When Zoom, Microsoft Teams, Google Meet,
  FaceTime or another call app starts using the microphone, a small pop-up offers to
  record. When the call ends, it offers to stop and write the notes. Works with the
  Teams and Zoom apps and with calls in Chrome, Safari, Edge, Arc, Firefox and Brave.
- **Records the right microphone.** By default it uses the same mic as your call (say,
  the headset you picked in Teams), and follows the call if you switch. Or choose one.
- **A keyboard shortcut** (⌃⌥⌘R by default) starts and stops recording from any app.
- **Doesn't lose meetings.** If Ollama is off, you still get the transcript. If the app
  quits mid-meeting or processing fails, the audio is kept so you can retry.
- **Lives in the menu bar,** with a recording timer, live audio meters, transcription
  progress, and recent notes.

## Requirements

- macOS 14.2 or later (Apple silicon or Intel)
- [Python 3](https://www.python.org/downloads/) with Whisper: `python3 -m pip install openai-whisper`
- [ffmpeg](https://ffmpeg.org): `brew install ffmpeg`
- [Ollama](https://ollama.com) with at least one model, e.g. `ollama pull llama3.2`
  (or access to an Ollama server on another Mac)
- Optional, to tell voices on the call apart: `python3 -m pip install sherpa-onnx`

## Install

1. Download `NoteTaker-<version>-macOS.zip` from
   [Releases](../../releases), unzip it, and move **NoteTaker.app** to Applications.
2. Open it. The app is free and open source, but not notarized by Apple, so the first
   launch is blocked. Go to **System Settings → Privacy & Security**, scroll down, and
   click **Open Anyway**. (Or run `xattr -dr com.apple.quarantine /Applications/NoteTaker.app`.)
3. A waveform icon appears in the menu bar. If the menu shows a warning, it tells you
   what's missing from the requirements above.

## Use

1. **Start Recording** from the menu, press **⌃⌥⌘R**, or click **Record** when
   NoteTaker notices a call starting. The first time, macOS asks for **System Audio
   Recording** (the other people on the call) and **Microphone** (you). Allow both.
2. While recording, the menu shows live levels for **Others** and **You**, so you can
   check that both come through.
3. **Stop & Summarize** when the meeting ends (or press the shortcut again, or click
   **Stop & Summarize** in the "call ended" pop-up). When the note is ready, a
   notification appears; click it to open the note.

The call pop-ups are drawn by NoteTaker itself, so they show up whatever your
notification settings are, including over a full-screen call. They never take keyboard
focus, so you can keep typing in the meeting chat. If macOS has NoteTaker's
notifications turned off, the menu says so and links to the setting.

Notes are Markdown files in `~/Documents/NoteTaker`, named like
`2026-12-17 1400 Website Redesign Budget Review.md`. Find them under **Recent Notes**
or **Open Notes Folder**.

You can also start and stop recording from Shortcuts, Raycast or any hotkey tool:
`open notetaker://start`, `open notetaker://stop`, `open notetaker://toggle`.

## Settings

The menu covers the common choices:

- **Summaries ▸** lists the models on your Ollama server. Pick one, or leave it on
  **Automatic** to use the newest one. **Change Server…** points NoteTaker at another
  Ollama server; on that machine, run Ollama with `OLLAMA_HOST=0.0.0.0`.
- **Transcription ▸** picks the Whisper model. `small.en` is faster on older Macs,
  `large-v3` is the most accurate, and `turbo` / `large-v3` handle languages other
  than English. Models download once, on first use. **Separate Speakers on the Call**
  turns voice separation on or off.
- **Microphone ▸** picks what records your voice. **Automatic** uses the same mic as
  your call app, otherwise the system default. If you pick a mic and unplug it,
  NoteTaker uses the system default until it's back, then switches back. You can
  switch mid-recording.
- **Recording Shortcut ▸** picks the global shortcut (or turns it off).
- **Offer to Record Calls** turns call detection on or off.

Everything is saved to `~/Library/Application Support/NoteTaker/settings.toml`.
**Edit Settings File…** opens it. All options are listed in
[`settings.example.toml`](settings.example.toml):

| Setting | Default | |
|---|---|---|
| `ollama_url` | `http://localhost:11434` | any Ollama server |
| `ollama_model` | `""` (newest installed) | any model in `ollama list` |
| `num_ctx` | `32768` | context window for summaries |
| `whisper_model` | `medium.en` | `tiny.en` … `large-v3` |
| `language` | `en` | `auto` to detect (`turbo` / `large-v3`) |
| `notes_dir` | `~/Documents/NoteTaker` | e.g. a folder in iCloud Drive or your Obsidian vault |
| `keep_recordings` | `false` | keep the audio after the note is made |
| `separate_speakers` | `true` | tell voices on the call apart (needs `sherpa-onnx`) |
| `speaker_threshold` | `0.5` | lower finds more voices; raise it if one person is split in two |
| `chunk_threshold` | `90000` | longer transcripts are summarized in parts |

If NoteTaker picks the wrong Python, set it yourself:
`defaults write io.github.nfcariello.notetaker PythonPath /path/to/python3`

## Privacy

| What | Where | Leaves your Mac? |
|---|---|---|
| Audio | `~/Library/Application Support/NoteTaker/recordings/`, deleted once the note exists | Never |
| Transcription | Whisper, running on your Mac | Never |
| Speaker separation | sherpa-onnx, running on your Mac | Never |
| Transcript text | sent to the Ollama server in your settings | Only if you point it at another machine |
| Notes | `~/Documents/NoteTaker` (configurable) | Never |
| Log | `~/Library/Logs/NoteTaker/notetaker.log` | Never |

NoteTaker has no analytics, telemetry, or update checks. The only network traffic is
to your Ollama server, plus one-time model downloads: Whisper's from OpenAI's model
host, and the two speaker-separation models (about 33 MB) from the
[sherpa-onnx releases](https://github.com/k2-fsa/sherpa-onnx/releases) on GitHub,
checked against pinned SHA-256 hashes. Call detection only reads which apps are
using the microphone, and which microphone; it never listens to them. Make sure the people in your
meetings know you're recording.

## Build from source

You need the Xcode Command Line Tools (`xcode-select --install`), plus the
requirements above.

```bash
git clone https://github.com/nfcariello/notetaker.git
cd notetaker
python3 -m pip install -r requirements.txt
./make_app.sh --install        # builds and copies NoteTaker.app to /Applications
```

| Command | What it does |
|---|---|
| `./make_app.sh` | build `build/NoteTaker.app` for this Mac |
| `./make_app.sh --install` | build, then install to `/Applications` |
| `./make_app.sh --release` | universal build (Apple silicon + Intel), zipped into `dist/` |
| `./run.sh` | development: rebuild if the Swift code changed, then run with the Python code from this checkout |

The app is signed ad hoc, so macOS asks for the microphone and system audio
permissions again after each rebuild.

The Python pipeline also runs on its own, which helps when working on it:

```bash
python3 -m notetaker info                         # settings, installed models, problems
python3 -m notetaker process <recording folder>   # turn a recording into a note
python3 -m notetaker set whisper_model small.en   # change a setting
```

## How it works

```
macos/                  the menu bar app (Swift, AppKit)
  App.swift             menu, recording flow, processing queue, notifications
  AudioCapture.swift    Core Audio process tap (call audio) + AVAudioEngine (mic)
  MeetingDetector.swift notices call apps using the microphone
  HotKey.swift          the global keyboard shortcut
  Pipeline.swift        runs the Python pipeline and reads its progress
  Support.swift         paths, finding Python, logging
  icon/make_icon.swift  draws the app icon
notetaker/              the pipeline (Python)
  pipeline.py           mix tracks → transcribe → label speakers → summarize → write note
  transcribe.py         Whisper, with progress and word timestamps
  diarize.py            tells voices on the call apart (sherpa-onnx)
  summarize.py          Ollama chat API, chunking for long meetings
  config.py             settings.toml + NOTETAKER_* environment variables
```

- **The call:** a Core Audio *process tap* (macOS 14.2+) records everything the Mac
  plays, through a private aggregate device. This is the same technique other
  bot-free notetakers use, and nothing about your audio setup changes.
- **You:** `AVAudioEngine` on the default input.
- Both tracks are written as 16 kHz mono WAV, the format Whisper uses, and both keep
  recording when you switch devices, such as AirPods connecting mid-call.
- **Who said what:** for each word, whichever track is louder says whether it was you
  or the call. Voices on the call are separated with pyannote's segmentation model
  and WeSpeaker voice embeddings (the same pair pyannote 3.1 uses), run through
  [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx). Lines split wherever the
  speaker changes.
- **Call detection:** Core Audio reports which processes are using the microphone,
  and which one. Calls often run in a helper process (Chrome's audio service, Teams'
  media host, WebKit's GPU process), so each one is traced back to the app that owns
  it. When a known call app holds the mic for 4 seconds (a browser, 10), NoteTaker
  offers to record. Other apps, such as Siri or dictation, are ignored.
- When you stop, the app runs `python3 -m notetaker process <recording>`. The pipeline
  mixes the tracks with ffmpeg, transcribes them with Whisper, works out who said
  what, then asks Ollama for the notes. Progress comes back to the menu line by line.

## Troubleshooting

- **The Others meter stays empty while people are talking.** Allow NoteTaker under
  **System Settings → Privacy & Security → Screen & System Audio Recording**, then
  start a new recording.
- **The You meter stays empty or your voice is faint.** Allow NoteTaker under
  **Microphone**. While recording, the menu shows which mic it's using next to
  **You**; pick another under **Microphone ▸**.
- **No pop-up when a call starts.** Check that **Offer to Record Calls** is on. Calls
  in a browser need about 10 seconds of mic use before the pop-up appears.
- **The menu shows a warning** (Ollama not reachable, model missing, ffmpeg or Whisper
  missing). The warning says what to do. **Show Log** opens the log, which records
  each step.
- **Speakers are mixed up.** Voice separation is most reliable with a few clearly
  different voices; quick back-and-forth and people talking over each other cause
  most mistakes. If one person keeps showing up as two speakers, raise
  `speaker_threshold` (e.g. to `0.6`); if two people are merged, lower it.
- **The shortcut does nothing.** If the menu shows it as *unavailable*, another app
  already uses it. Pick another under **Recording Shortcut ▸**.
- **The icon doesn't show up.** On Macs with a notch, a crowded menu bar hides icons.
  Quit a few menu bar apps, or check System Settings → Menu Bar.

## License

[MIT](LICENSE)
