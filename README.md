<p align="center"><img src="docs/icon.png" width="128" alt="NoteTaker icon"></p>

<h1 align="center">NoteTaker</h1>

<p align="center">A private meeting notetaker for macOS that runs on your own Mac.<br>
Records any call, transcribes it with Whisper, and writes structured notes with your own Ollama model.<br>
One app, nothing else to install except Ollama.</p>

---

- **Works with any meeting app** (Zoom, Teams, Meet, FaceTime, Slack…). It records what
  your Mac plays plus your microphone, so there's no bot joining the call and no
  virtual audio driver to install.
- **Local by default.** Transcription and speaker separation are built into the app
  and run on your Mac (on the GPU on Apple silicon). Summaries come from the Ollama
  server you choose: this Mac, or another machine on your network. No accounts, no
  API keys, no cloud.
- **Sets itself up.** A Setup window checks everything, downloads the models it
  needs, and helps you get Ollama running.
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
- [Ollama](https://ollama.com), on this Mac or another one on your network, for the
  summaries. The Setup window helps you install it and download a model.

That's all. Transcription (whisper.cpp) and speaker separation (sherpa-onnx) are
built into the app; there's no Python, ffmpeg or anything else to install.

## Install

1. Download `NoteTaker-<version>-macOS.zip` from
   [Releases](../../releases), unzip it, and move **NoteTaker.app** to Applications.
2. Open it. The app is free and open source, but not notarized by Apple, so the first
   launch is blocked. Go to **System Settings → Privacy & Security**, scroll down, and
   click **Open Anyway**. (Or run `xattr -dr com.apple.quarantine /Applications/NoteTaker.app`.)
3. The **NoteTaker Setup** window opens. Click **Download** next to the speech model
   (539 MB, once), and follow the Ollama row: **Get Ollama** if it isn't installed,
   **Start Ollama** if it isn't running, then download a summary model (NoteTaker
   suggests one that suits your Mac's memory). When every required row has a green
   check, you're ready. **Check Setup…** in the menu opens the window again any time.

A waveform icon lives in the menu bar. If something goes missing later (Ollama
stopped, a model deleted), the menu shows a warning and **Check Setup…** fixes it.

### Upgrading from 0.3

NoteTaker 0.4 replaces the Python pipeline with engines built into the app. Your
settings, notes, recordings and Ollama setup carry over. The speech model downloads
again once (539 MB), because the new engine uses a different model format; the
Setup window does it. You can uninstall the Python packages (`openai-whisper`,
`sherpa-onnx`) and ffmpeg if nothing else uses them, and delete `~/.cache/whisper`.

Replacing the app keeps your recordings: they live outside it. A recording 0.3
couldn't turn into notes (for example with the error "list index out of range", a 0.3
bug that 0.4 fixes) is still listed under **Unprocessed Recordings**; click it to make
its note. Quit NoteTaker before replacing it, and allow the microphone and system audio
again on the first recording.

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
- **Transcription ▸** picks the speech model (see [Models](#models)); one that isn't
  downloaded yet opens the Setup window to fetch it. **Separate Speakers on the Call**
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
| `whisper_model` | `medium.en-q5_0` | any id in [Models](#models) |
| `language` | `en` | `auto` to detect (large-v3 models) |
| `notes_dir` | `~/Documents/NoteTaker` | e.g. a folder in iCloud Drive or your Obsidian vault |
| `keep_recordings` | `false` | keep the audio after the note is made |
| `separate_speakers` | `true` | tell voices on the call apart |
| `speaker_threshold` | `0.5` | lower finds more voices; raise it if one person is split in two |
| `chunk_threshold` | `90000` | longer transcripts are summarized in parts |

Any setting can also come from an environment variable, `NOTETAKER_<SETTING>`
(e.g. `NOTETAKER_OLLAMA_URL`), which wins over the file; `NOTETAKER_HOME` moves the
whole settings/models/recordings folder.

## Models

| Model | For | Size | Required | Change it |
|---|---|---|---|---|
| Speech: `medium.en-q5_0` (default) | transcription, English | 539 MB | yes, one speech model | **Transcription ▸**, or `whisper_model` |
| Speech: `tiny.en`, `base.en`, `small.en-q5_1` | faster, less accurate (older Macs) | 78–190 MB | | |
| Speech: `large-v3-turbo-q5_0` | fast, any language | 574 MB | | |
| Speech: `large-v3-q5_0`, `large-v3-turbo` | most accurate, any language | 1.1–1.6 GB | | |
| Speaker segmentation (pyannote 3.0) + voice embeddings (WeSpeaker ResNet34) | telling voices on the call apart | 33 MB together | no (on by default; downloads on first use) | **Separate Speakers on the Call**, or `separate_speakers` |
| Summary model, in Ollama | writing the notes | 3–22 GB | yes | **Summaries ▸**, or `ollama_model` |

Speech and speaker models are stored in `~/Library/Application Support/NoteTaker/models/`
and checked against pinned SHA-256 hashes; delete a file there to free the space. For
summaries, the Setup window suggests `qwen3.5:4b` (8 GB Macs), `qwen3.5:9b` (16 GB and
up) or `qwen3.5:35b-a3b` (40 GB and up), but any chat model in Ollama works: pick it
under **Summaries ▸**.

## Command line

The app's executable doubles as a command-line tool:

```bash
N=/Applications/NoteTaker.app/Contents/MacOS/NoteTaker
$N doctor                      # check everything (exit code 1 if something required is missing)
$N doctor --install            # download the missing speech/speaker models (and a summary model if Ollama has none)
$N doctor --json               # the same report, as JSON
$N pending                     # recordings that haven't become notes
$N process <recording folder>  # turn a recording into a note
$N set whisper_model small.en-q5_1   # change a setting
```

## Moving to another Mac

1. Install NoteTaker on the new Mac (see [Install](#install)) and open it.
2. Copy `~/Library/Application Support/NoteTaker/settings.toml` across if you changed
   settings. If `ollama_url` points at `localhost`, the new Mac needs Ollama too; or
   point it at a Mac that already runs Ollama (**Summaries ▸ Change Server…**).
3. Copy your notes folder (`~/Documents/NoteTaker` by default) if you want them there.
4. Let the Setup window download the models (or copy the `models/` folder across),
   then run `NoteTaker doctor`: every required line should show ✓.
5. Allow **Microphone** and **Screen & System Audio Recording** on the first recording.

## Privacy

| What | Where | Leaves your Mac? |
|---|---|---|
| Audio | `~/Library/Application Support/NoteTaker/recordings/`, deleted once the note exists | Never |
| Transcription | whisper.cpp, built into the app, running on your Mac | Never |
| Speaker separation | sherpa-onnx, built into the app, running on your Mac | Never |
| Transcript text | sent to the Ollama server in your settings | Only if you point it at another machine |
| Notes | `~/Documents/NoteTaker` (configurable) | Never |
| Log | `~/Library/Logs/NoteTaker/notetaker.log` | Never |

NoteTaker has no analytics, telemetry, or update checks. The only network traffic is
to your Ollama server, plus one-time model downloads, each checked against a pinned
SHA-256 hash: speech models from
[ggerganov/whisper.cpp on Hugging Face](https://huggingface.co/ggerganov/whisper.cpp),
the speaker segmentation model from
[csukuangfj/sherpa-onnx-pyannote-segmentation-3-0 on Hugging Face](https://huggingface.co/csukuangfj/sherpa-onnx-pyannote-segmentation-3-0),
and the voice-embedding model from the
[sherpa-onnx releases](https://github.com/k2-fsa/sherpa-onnx/releases) on GitHub.
Summary models come from the Ollama registry, downloaded by Ollama itself. Call
detection only reads which apps are using the microphone, and which microphone; it
never listens to them. Make sure the people in your meetings know you're recording.

## Build from source

You need the Xcode Command Line Tools (`xcode-select --install`). Xcode itself, Python
and Homebrew aren't needed.

```bash
git clone https://github.com/nfcariello/notetaker.git
cd notetaker
./make_app.sh --install        # builds and copies NoteTaker.app to /Applications
```

| Command | What it does |
|---|---|
| `scripts/fetch-vendor.sh` | downloads the prebuilt engines (whisper.cpp b5907, sherpa-onnx 2.0.4) into `Vendor/`, checking pinned SHA-256 hashes (the other scripts run it for you) |
| `./make_app.sh` | build `build/NoteTaker.app` for this Mac |
| `./make_app.sh --install` | build, then install to `/Applications` |
| `./make_app.sh --release` | universal build (Apple silicon + Intel), zipped into `dist/` |
| `scripts/test.sh [filter]` | the unit tests (Swift Testing) |
| `scripts/e2e.sh` | end-to-end: makes a synthetic 4-voice call with macOS's voices, processes it with the built app against your Ollama, and checks the note |

The app is signed ad hoc, so macOS asks for the microphone and system audio
permissions again after each rebuild.

## How it works

```
Sources/App/            the menu bar app (Swift, AppKit + SwiftUI)
  App.swift             menu, recording flow, processing queue, notifications
  AudioCapture.swift    Core Audio process tap (call audio) + AVAudioEngine (mic)
  MeetingDetector.swift notices call apps using the microphone
  PromptPanel.swift     the call pop-ups ("Record this call?", "Stop & Summarize?")
  RecordingIndicator.swift  the floating panel shown when a full menu bar hides the icon
  HotKey.swift          the global keyboard shortcut
  Pipeline.swift        runs processing in a child process and reads its progress
  SetupWindow.swift     the Setup window
Sources/Core/           the pipeline (Swift), also the command line
  SessionProcessor.swift  mix tracks → transcribe → label speakers → summarize → write note
  WhisperTranscriber.swift  whisper.cpp, with progress and word timestamps
  SherpaDiarizer.swift  tells voices on the call apart (sherpa-onnx)
  SpeakerAttribution.swift  who said each word: you, or which voice on the call
  Summarizer.swift, OllamaClient.swift  Ollama chat API, chunking for long meetings
  Doctor.swift, ModelStore.swift, ModelCatalog.swift  setup checks and verified model downloads
  Settings.swift        settings.toml + NOTETAKER_* environment variables
  MenuBarPlacement.swift  notices when macOS hides the menu bar icon
Tests/                  unit tests; scripts/e2e.sh runs the whole app
ThirdParty/licenses/    licenses of the bundled engines (also inside the app)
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
- **Making the note:** when you stop, the app starts a second copy of itself,
  `NoteTaker process <recording>`, so a crash in an engine can't take the menu bar app
  down and the models' memory is freed afterwards. It mixes the tracks, transcribes
  them with [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (Metal on Apple
  silicon), works out who said what, then asks Ollama for the notes. Progress comes
  back to the menu line by line.

## Troubleshooting

- **The Others meter stays empty while people are talking.** Allow NoteTaker under
  **System Settings → Privacy & Security → Screen & System Audio Recording**, then
  start a new recording.
- **The You meter stays empty or your voice is faint.** Allow NoteTaker under
  **Microphone**. While recording, the menu shows which mic it's using next to
  **You**; pick another under **Microphone ▸**.
- **No pop-up when a call starts.** Check that **Offer to Record Calls** is on. Calls
  in a browser need about 10 seconds of mic use before the pop-up appears.
- **The menu shows a warning** (Ollama not reachable, a model missing). Click
  **Check Setup…**: each row says what's wrong and has a button to fix it. **Show Log**
  opens the log, which records each step.
- **Speakers are mixed up.** Voice separation is most reliable with a few clearly
  different voices; quick back-and-forth and people talking over each other cause
  most mistakes. If one person keeps showing up as two speakers, raise
  `speaker_threshold` (e.g. to `0.6`); if two people are merged, lower it.
- **The shortcut does nothing.** If the menu shows it as *unavailable*, another app
  already uses it. Pick another under **Recording Shortcut ▸**.
- **The icon disappears, especially when a recording starts.** On a Mac with a notch,
  macOS hides menu bar icons that don't fit, and a recording adds macOS's own microphone
  and audio-recording indicators. NoteTaker notices: while its icon is hidden, a small
  floating panel shows the recording's timer and a **Stop & Summarize** button (drag it
  anywhere), the shortcut still works, and opening NoteTaker again (Spotlight, Finder)
  shows its menu at the pointer. To keep the icon in view, hold ⌘ and drag it toward the
  right end of the menu bar (the icons there are hidden last), or quit a few menu bar
  apps.

## License

NoteTaker is [MIT](LICENSE) licensed. It bundles, unmodified:

| Component | License |
|---|---|
| [whisper.cpp](https://github.com/ggml-org/whisper.cpp) b5907 | MIT |
| [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) 2.0.4 | Apache-2.0 |
| [ONNX Runtime](https://github.com/microsoft/onnxruntime) 1.28.2 | MIT |

and downloads these models on first use: OpenAI Whisper weights, converted for
whisper.cpp (MIT); pyannote segmentation 3.0 (MIT); WeSpeaker ResNet34-LM (Apache-2.0).
The license texts are in [`ThirdParty/licenses`](ThirdParty/licenses) and inside the
app, under `Contents/Resources/Licenses`.
