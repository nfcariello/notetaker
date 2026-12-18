# Organized notes: properties, Library window, memory and Ask

Status: approved 2026-12-18 · revision 2 (same day) makes the app self-contained

## Why

NoteTaker turns a meeting into a good Markdown note, but each note stands alone in a
flat folder. A few weeks later you can't easily answer "what did we decide about X?",
"what do I still owe Alex?" or "what happened in the last three meetings on this
project?". The goal is to make notes useful long after the meeting, using only local
models (Whisper and Ollama) and keeping the notes as plain files the user owns.

The user's words: "how can we best organize the notes so they're actually useful",
"maybe obsidian isn't the right path". They approved approach 1 below, the small
local search model, and asked that setup instructions cover every model, with the app
checking that the models are installed and working. On approving, they added: "self
contain as much as you can within the .app itself, I don't want folks to need to do
all of these installs", and asked for this to be designed and built "at the level of a
principal engineer".

## Goals

0. **Self-contained.** Download the app, open it, and record. Nothing to install with
   Terminal, pip or Homebrew. Transcription and speaker separation run inside the
   app. The only outside piece is Ollama, and the app walks the user through it and
   downloads every model itself, with progress.
1. **Every note carries structured properties**, extracted by the local model: type,
   people, projects, tags, a one-line summary, action items (owner, due date) and a
   review status.
2. **A tidy vocabulary.** People are matched to people already known, including
   nicknames. Tags and projects come from the existing vocabulary; anything new is
   flagged for review rather than silently added.
3. **A local index**, rebuilt from the files at any time, for keyword search, meaning
   search, action items and the people, projects, tags and types lists.
4. **A Library window**: a To Review inbox, all notes, action items across all
   meetings, and lists by person, project, type and tag. Search, review and edit
   properties there.
5. **Memory when a note is written**: related past meetings are found and used to add
   a Related section, carry forward open action items, and suggest earlier action
   items that look done.
6. **Ask**: answer a question from the notes, citing the meetings it came from.
7. **Setup check**: the app and a command-line `doctor` check every component and
   model, explain what each is for, and offer a one-click fix wherever it can.
8. **Existing notes are organized too**, without re-summarizing them.

## Non-goals (this project)

- No editor for note bodies. The Library edits properties and ticks action items; for
  anything else it opens the note in the user's editor.
- No folder hierarchy. Organization lives in properties; the folder stays flat.
- No calendar integration, pre-meeting brief, weekly digest or Reminders export. Those
  are a later stage.
- No recognizing known people by voice across meetings.
- No sync, accounts or cloud services. (The notes folder can already live in iCloud
  Drive via `notes_dir`.)
- No re-summarizing old notes with a different model.
- No bundled chat model or language-model runtime. Ollama stays the summarizer (see
  "Self-contained app" for why).
- No support for other model servers (LM Studio, llama.cpp server, OpenAI-compatible
  APIs) yet. The Ollama client is one small type, so this can come later.

## Anti-goals (failure even if it "works")

- **Notes locked into NoteTaker.** Every note must stay complete and readable with no
  app. The index is a disposable cache; deleting it loses nothing.
- **Silent rewrites of the user's text.** After a note is created, NoteTaker changes
  only its properties block and the checkbox of an action item the user ticked. It
  never rewrites a body the user may have edited.
- **Clobbering edits.** If the file changed since NoteTaker read it (for example the
  user is editing it in another app), NoteTaker re-reads it and re-applies its
  targeted change, or gives up and says so. It never overwrites with a stale copy.
- **Tag sprawl.** Near-duplicate tags, people and projects piling up.
- **Mixing meetings up.** The summary of a meeting must contain only what was said in
  that meeting. Past meetings may appear only in the clearly labeled Related section.
- **Answers from thin air.** Ask must answer only from the notes and say so when the
  notes don't contain the answer.
- **Silent degradation.** If a model is missing, the affected feature says so and
  offers the fix. Nothing quietly stops working.
- **Slow notes.** The extra steps should add under about a minute to a typical note.
- **Heavy dependencies.** No vector database server, web UI or Electron. Nothing
  the user has to install besides Ollama.
- **A worse pipeline.** The native pipeline must match v0.3.1 note for note:
  You/Them/Speaker labels, long-meeting chunking, the fallback note when Ollama is
  down, retrying unprocessed recordings, `keep_recordings`, and warnings about silent
  tracks.

## Constraints

- macOS 14.2+, universal binary built by `make_app.sh` with `swiftc` (no Xcode
  project), ad-hoc signed. SwiftUI and Observation (macOS 14) are available.
- No Python at run time. Everything runs in Swift and in the bundled C libraries.
  The system `libsqlite3` has FTS5 (verified: SQLite 3.54.0). Vector math uses
  Accelerate.
- SwiftPM is unusable with the dev Mac's Command Line Tools: its
  `libPackageDescription.dylib` doesn't match the Swift 6.4 compiler, so manifests
  fail to link. The build stays on plain `swiftc`. Swift Testing works with `swiftc`
  directly (verified) and is the test framework.
- Ollama may be on another machine. The search model is pulled onto, and called on,
  the same configured server as the chat model.
- The repo is public: no personal data in code, tests, fixtures or docs. Test
  fixtures use invented names.
- Every rebuild resets the app's macOS permissions; installing a new build requires
  the existing "is it idle?" check.
- Existing notes (H1 title, bullet metadata, collapsed transcript, no properties)
  must keep working and be indexed.

## Approaches considered

1. **Plain notes + index + Library window (chosen).** Notes stay Markdown files and
   gain a properties block in the format Obsidian also reads. NoteTaker keeps an
   index it can rebuild from the files, and a native window for browsing, review and
   Ask. Obsidian or any editor still works on the same files. Costs the most to build.
2. **Obsidian as the browser.** NoteTaker writes tagged notes and person/project pages
   into a vault, and Obsidian provides the views. Cheapest, but requires adopting
   Obsidian, and Ask and cross-meeting action items would need plugins. The user
   doubted Obsidian is the right path.
3. **Database inside the app.** Most flexible queries, but notes become locked inside
   NoteTaker and edits made elsewhere don't flow back. Rejected by the anti-goals.

The user chose approach 1.

## Design

### Self-contained app (revision 2)

**The decision: a native pipeline.** The Python pipeline (Whisper on PyTorch, sherpa-onnx
from pip, ffmpeg) is replaced by Swift plus two bundled C libraries:

| Engine | What for | Bundled as | Size |
|---|---|---|---|
| whisper.cpp `b5907` | transcription, on the GPU via Metal | `whisper.framework` (macOS arm64 + x86_64 slice of the official xcframework) | 15 MB |
| sherpa-onnx `v2.0.4` | speaker separation | `libsherpa-onnx-c-api.dylib` + `libonnxruntime.dylib` (official universal2 build) | 70 MB |

Mixing the tracks and measuring their loudness, the only ffmpeg jobs, move to
AVFoundation and Accelerate.

*Spike results, 2026-12-18, on the synthetic 4-voice test call (59 s):*
- **whisper.cpp:** `base.en` transcribed it in 1.1 s on Metal, with token timestamps.
- **sherpa-onnx:** its C API separated the 3 call voices in 10 s, the same result as
  the Python version.

**Why not bundle Python instead:** it was considered and rejected.
- PyTorch stopped shipping Intel macOS builds after 2.2, so a bundled Python app
  would be Apple-silicon-only.
- It would weigh about 1 GB.
- It would carry hundreds of `.so` files to sign.
- PyTorch Whisper runs on the CPU on Macs, so it's also several times slower than
  whisper.cpp on Metal.

**Why Ollama stays outside:**
- Chat models are 2–40 GB, and Ollama already manages downloading and storing them.
- The user explicitly wants to point NoteTaker at another machine's server.
- Bundling a runtime would duplicate all of that and bloat the app.

The app makes Ollama painless instead:
- It detects whether Ollama is installed or running.
- It offers **Get Ollama** (opens the download page) and **Start Ollama**.
- It downloads the chat and search models itself, through Ollama's pull API, with
  progress.

**Vendoring**
- `scripts/fetch-vendor.sh` downloads the two pinned release assets, checks their
  SHA-256, and unpacks them into `Vendor/`, which is gitignored:
  - whisper zip: `2482ad38…bc36c`
  - sherpa tarball: `0f39ddf8…baa0`
- The sherpa C header (`c-api.h` at tag `v2.0.4`) is committed with its own module
  map, since the library tarball has no headers.
- The engines' MIT and Apache-2.0 licenses ship in `Contents/Resources/Licenses/` and
  are listed in the README.

**Processing stays in a child process**
- When a recording is ready, the app launches its own binary as `NoteTaker process
  <session>`. The child speaks today's STATUS / PROGRESS / RESULT / ERROR line
  protocol, so `PipelineJob` keeps working almost unchanged.
- Native ML code runs in that child:
  - A crash in whisper.cpp or onnxruntime can't take down the app while it's
    recording the next meeting.
  - All model memory goes back to the system when the child exits.
  - Cancel still means terminate.

**Models are downloaded in the app**
- **Where:** `~/Library/Application Support/NoteTaker/models/`.
- **Catalog:** each model's URL, size and SHA-256 are pinned in code (Hugging Face
  `ggerganov/whisper.cpp` for Whisper, and the existing speaker-model URLs).
- **How a download runs:** URLSession with progress, into a temporary file that is
  hashed before being moved into place. A failed or partial download never counts as
  installed.

| Model | Default | Size | Choices |
|---|---|---|---|
| Speech (Whisper) | `large-v3-turbo-q5_0` on Apple silicon, `small.en-q5_1` on Intel | 574 MB / 190 MB | tiny → large-v3, quantized and full |
| Speaker separation | pyannote segmentation 3.0 + WeSpeaker ResNet34-LM | 6 MB + 27 MB | — |
| Chat (Ollama) | recommended by the Mac's memory; any installed model can be picked | 2–20 GB | any Ollama model |
| Search (Ollama) | `nomic-embed-text` | 274 MB | any Ollama embedding model |

- Old `whisper_model` values from v0.3 settings (`medium.en`, `turbo`, `large-v3`, …)
  map to their ggml equivalents.
- The PyTorch Whisper cache in `~/.cache/whisper` can't be reused; the app says so
  once and offers the download.

**First launch: a Setup window** opens whenever something required is missing. It
walks through, each step with live status and one button:
1. **Speech model:** Download.
2. **Ollama:** Get Ollama / Start Ollama / Change Server.
3. **Chat model:** pick one (recommended, or one already on the server) and Download.
4. **Search model:** Download.
5. **Permissions:** an explanation only; macOS asks at the first recording.

The same window is the **Setup Check** (see "Setup check and install").

**Settings** stay in `settings.toml`, for portability.
- Swift reads and writes a flat TOML subset: strings, integers, floats, booleans and
  comments. Comments and other lines are preserved when one value changes, as the
  Python version did.
- The `NOTETAKER_*` environment overrides remain for testing.

**Code layout**
- `Sources/Core`: Foundation, AVFoundation, Accelerate, SQLite3 and the engines. No
  AppKit, so it can be tested.
- `Sources/App`: AppKit and SwiftUI.
- `Tests/`: Swift Testing.
- `scripts/test.sh` compiles Core and the tests with `swiftc` and runs them.
- `make_app.sh` builds each architecture, merges them with `lipo`, copies the engines
  into `Contents/Frameworks` (rpath `@executable_path/../Frameworks`), and ad-hoc
  signs the nested code and then the app.
- The `notetaker/` Python package, `requirements.txt` and `run.sh` are removed. They
  stay in git history.

**Command line:** the same binary handles every CLI command, for debugging and for
the README:
- `NoteTaker doctor [--json] [--install]`
- `NoteTaker process <dir>`
- `NoteTaker pending`
- `NoteTaker reindex`
- `NoteTaker search <query>`
- `NoteTaker ask <question>`

### The note file

New notes look like this. Below the properties block, the body is today's format
plus a Related section.

```markdown
---
title: Weekly sync
date: 2026-12-17T14:00
duration_min: 32
type: Team meeting
people:
  - Alex Kim
  - Sam Ortiz
projects:
  - Launch
tags:
  - budget
  - hiring
summary: Agreed to trim the launch budget by 10% and open one hiring req.
status: review
notetaker: 1
---
# Weekly sync

- **Recorded:** Thursday, December 17, 2026 at 2:00 PM
- **Duration:** 32 min
- **Transcription:** Whisper `medium.en` · **Summary:** Ollama `<model>`

## Summary
…
## Action Items
- [ ] Send the revised budget — You · due 2026-12-19
- [ ] Draft the hiring req — Sam Ortiz

## Related
- [2026-12-10 1400 Weekly sync](2026-12-10%201400%20Weekly%20sync.md): budget
  discussion started here; "send revised numbers" is still open.

---
<details><summary>Full transcript</summary> … </details>
```

- `status` is `review` (new, not yet confirmed) or `done`.
- `notetaker` is the properties schema version. Notes without it are treated as "not
  organized yet".
- Lists are written as YAML block lists, the style Obsidian writes, so edits made in
  Obsidian round-trip.
- Links are standard relative Markdown links, which work in Obsidian and most
  editors. *(My call.)*
- Action item line format: `- [ ] <task> — <owner> · due <YYYY-MM-DD>`. Owner and
  due date are optional. The parser must accept lines without them, and lines users
  typed by hand.
- **Properties parsing.** Only a small YAML subset is needed: scalar strings and
  numbers, plus lists in block or `[a, b]` form. Unknown keys, their order and their
  values must be preserved exactly. If the block can't be parsed, the note is indexed
  as having no properties and flagged in the Library, and NoteTaker never rewrites it.
  The implementation is the builder's choice; no PyYAML dependency.

### Vocabulary

What can't be derived from the notes is stored in `<notes_dir>/.notetaker/vocabulary.json`,
so it travels with the notes (dot-folders are hidden in Finder and Obsidian):

- **people:** canonical name → aliases (e.g. "Samantha Ortiz" → ["Sam"])
- **projects:** canonical name → aliases
- **types:** the meeting-type list. The default is Interview, 1:1, Team meeting,
  Class, Call, Other, and it can be edited in the Library.
- **dismissed:** suggestions the user rejected, so they aren't suggested again.

The known vocabulary the model sees is every value in the index's notes, with
counts, plus the aliases above. There's no separate pending store: a value becomes
part of the vocabulary by staying in a note.

There's a new optional setting, `my_name`. When it's set, the model treats mentions of
that name as "You", so the user never shows up as a separate person. It stays in the
local `settings.toml` and never goes in the repo.

### Pipeline changes (when a recording becomes a note)

The existing steps stay the same: transcribe, separate speakers, summarize. Three
steps are added after them:

1. **Extract.** One Ollama call with JSON output, using Ollama's `format` parameter
   with a JSON schema. On servers too old for schemas, fall back to
   `format: "json"`.
   - **Inputs:** the summary Markdown (not the whole transcript), the meeting date,
     `my_name`, and the vocabulary with counts.
   - **Outputs:** type, people, projects, tags (at most 5), a one-line summary, and
     action items (task, owner, due date as ISO, resolved against the meeting date).
   - **Checks in code:** names are mapped to their canonical form through the
     aliases.
   - **New values** (people, projects or tags that appear in no other note) are
     still written into the note, so the file is always complete. The Library
     shows them with a "new" badge, with a "same as *budgets*?" merge hint when
     one is close to an existing value. Rejecting one removes it and adds it to
     `dismissed`, which the prompt lists as never to use. A type outside the list
     becomes "Other".
   - **Speaker labels** ("Speaker 2", "Them", "You") are never added as people.
   - **Writing:** the Action Items section of the new note is written from the
     structured items in the standard line format.
2. **Remember** (on by default; `memory = true`).
   - **Find related notes:** notes that share people or projects with this meeting,
     plus notes closest in meaning to the new summary, from the last 180 days, up to 5.
     If there are no search vectors yet, only shared people and projects are used.
   - **One Ollama call** that gets the new summary plus the related notes' summaries
     and open action items. It returns:
     - Related bullets: one line per related meeting, saying how it connects.
     - Earlier open action items that look done, based on this meeting.
   - **Suggestions, not ticks:** items that look done are kept as suggestions in the
     index; they are not ticked. *(My call: ask, never auto-tick.)*
   - **Never in the summary:** the summary call never sees past meetings (anti-goal:
     mixing meetings up).
3. **Index** the new note: properties, action items, keyword index, and search
   vectors for its chunks.

**If a step fails:**
- **Ollama down, or the search model missing:** the note is still written, as today. A
  note without properties shows an **Organize** button in the Library, which runs
  steps 1–3 later.
- **Organize on an existing note** writes properties only and leaves the body as it
  is. It extracts from the note's summary sections, or from the transcript (cut to
  fit the context window) when the note has no summary.
- **Extraction returns bad JSON:** retry once, then write the note without properties
  and log why.

New STATUS lines ("Organizing…", "Finding related meetings…") appear in the menu as
the current ones do.

### Index

- **Location:** `~/Library/Application Support/NoteTaker/index.sqlite`, in WAL mode.
  It is outside the notes folder so iCloud never syncs a binary database.
- **Scope:** only NoteTaker's Core code reads and writes it. Every writer (the
  `process` child and the app) opens it with a busy timeout. Indexing a file is an
  idempotent upsert keyed by path, so two processes indexing the same file is
  harmless. The app reads from SQLite for each view and keeps no long-lived copy.
- **Contents:**
  - notes: path, size, modification time, content hash, title, date, duration, type,
    status, summary, `organized` flag, `parse_error`
  - people, projects and tags for each note
  - action items: note, line number, line text, owner, due date, done
  - an FTS5 table over title, summary, body and transcript
  - chunks with their text and a float32 vector
  - suggestions: action items that look done, with the evidence note
  - meta: schema version and the name and dimensions of the search model
- **Updating:**
  - **Incremental:** files whose size, modification time or hash changed are
    re-indexed.
  - **Deletions:** deleted files are dropped from the index.
  - **Rebuild from scratch:** happens if the schema version changes. Changing the
    search model re-embeds every chunk.
- **Chunks:** the summary sections, plus transcript windows of about 1,000 characters
  with some overlap. Sizes are the builder's call.
- **Search:**
  - **Keyword:** FTS5 with BM25 ranking.
  - **Meaning:** cosine similarity with Accelerate over all chunk vectors, by brute force.
    That's plenty for thousands of notes.
  - **Combined:** the two result lists are merged with reciprocal rank fusion.
  - **No search model:** keyword only, and the UI says so.
- **Search model:** `embed_model` setting, default `nomic-embed-text` (about 274 MB),
  called with `POST /api/embed`.
  - Some models need task prefixes; nomic uses `search_document:` and `search_query:`.
    A small table by model family handles this, and unknown models get no prefix.

### Library service (in the app)

- **What it is:** a `LibraryStore` actor in Core that owns note-file edits, the
  vocabulary and index queries. The app calls it directly; there's no worker
  process. Long jobs (Ask, Organize, model downloads) report progress through async
  streams.
- **Operations:**
  - **Notes:** list notes (with filters), get one note, update properties, tick an
    action item.
  - **Vocabulary:** rename or merge a tag, project or person (this edits properties
    across notes and updates the aliases); edit the types list.
  - **Suggestions:** accept or dismiss a suggestion.
  - **Search and Ask:** search, ask.
  - **Index and older notes:** reindex, organize (one note or all unorganized notes).
  - **Setup:** run the setup check, install missing models.
- **Before every file write:** re-read the file, re-check its hash, and apply the
  targeted change (a properties key or one checkbox line). Write to a temporary file
  in the same folder, then rename it over the original.
- **Backups:** "Organize older notes" first copies every file it will change to
  `~/Library/Application Support/NoteTaker/backups/<timestamp>/`.

### Library window

- **What it is:** a SwiftUI window hosted in the existing AppKit app.
- **Opening it:**
  - **Open Library** in the menu, with ⌘L while the menu is open.
  - Clicking a "note ready" notification opens the Library with that note selected,
    instead of opening the file. *(My call.)*
- **Dock and ⌘-Tab:** while the window is open the app becomes a regular app; it
  returns to menu-bar-only when the window closes.
- **Outside edits:** while the window is open, the app watches the notes folder
  (FSEvents, debounced) and reindexes changed files, so edits made in another
  editor show up. *(My call.)*

```
┌ NoteTaker Library ────────────────────────────────────────────────┐
│ 🔍 Search, or ask a question (⌘↩)                                  │
│ ▸ To Review (2)     │ Weekly sync                                  │
│   All Notes         │ Team meeting · Dec 17, 2:00 PM · 32 min      │
│   Action Items (5)  │ People:   Alex Kim  Sam Ortiz  [+]           │
│ PEOPLE              │ Projects: Launch  [+]                        │
│   Alex Kim · 4      │ Tags:     budget  hiring·new ✓✗  [+]         │
│   Sam Ortiz · 2     │ Looks done? "Send revised numbers" (Dec 10)  │
│ PROJECTS            │                     [Tick it]  [Not yet]     │
│   Launch · 3        │ [Looks good]            [Open in Editor]     │
│ TYPES               │ ─────────────────────────────────────────    │
│   Team meeting · 6  │ Summary …                                    │
│ TAGS                │ ☐ Send the revised budget — You · Fri        │
│   budget · 3        │ Related: Dec 10 Weekly sync …                │
│                     │ ▸ Full transcript                            │
│ ⚠ Search model missing — Set Up…                                   │
└───────────────────────────────────────────────────────────────────┘
```

**Sidebar**
- **To Review:** notes with `status: review`, newest first.
- **All Notes.**
- **Action Items:** open items across all notes.
  - Grouped as Overdue, This week, Later, No date.
  - Filter by Mine (owner You) or Everyone.
  - Ticking writes the checkbox to the file.
- **People, Projects, Types, Tags:** each with counts. Selecting one lists its notes.
  - A person's page also lists open items they own, and items assigned to You in
    their meetings.
  - Rename and merge are on the context menu. They change properties and aliases
    only. Old names written in note bodies stay as they are.

**Note list:** title, type, date and the one-line summary.

**Note detail**
- **Properties:** tokens for people, projects and tags.
  - Add, remove, and accept or reject "new" suggestions.
  - Type picker.
  - **Looks good** sets `status: done`.
- **Suggestions:** "looks done" suggestions, with Tick it and Not yet buttons.
- **Body:** headings, bullets, checklists (tickable) and links, with the transcript
  collapsed. Rendering is the builder's choice; there's no body editing.
- **Organize** button on notes without properties.
- **Parse problem:** a notice on notes whose properties block couldn't be read.

**Search field**
- Typing searches as you go, and results replace the note list.
- ⌘↩ (or the Ask button) asks the question instead. The answer appears above the
  results with numbered citations, and clicking one opens that note.
- Ask respects the current sidebar filter, for example only one person's meetings.

**Older notes**
- **Organize Older Notes…** (in the Library's menu) backfills the existing notes.
- It shows a count and asks first.

**Setup banner:** shown at the bottom when anything is missing; it links to Setup Check.

### Ask

1. **Find passages:** search with the question, keeping the top 12 chunks from both
   search kinds, within the active filter.
2. **Answer:** one chat call with the passages numbered [1]…[n], each labeled with its
   meeting title and date. The answer streams into the window.
   - The prompt rules say: answer only from the passages, cite them as [n], and say
     plainly when they don't contain the answer.
3. **No usable passages** (nothing scores above a minimum): show "I couldn't find
   that in your notes" without calling the model.

### Setup check and install

One Core function produces one report. The CLI shows it, and so does the app.

| Component | Needed for | Check | Fix |
|---|---|---|---|
| Built-in engines | transcription, speakers | whisper.cpp and sherpa-onnx load, and the Metal device is present | reinstall the app (shouldn't happen) |
| Speech model (configured) | transcription | file present, size and SHA-256 match | **Download**, with progress |
| Ollama | summaries, search, Ask | installed (app present or server reachable); server answers `/api/version` | **Get Ollama** (download page) · **Start Ollama** · **Change Server…** |
| Chat model | summaries, Ask | on the server; **Test** sends a one-line prompt | **Download** a recommended model (by the Mac's memory) or pick one already installed |
| Search model | search, memory, Ask | on the server (with or without `:latest`); **Test** embeds a word and checks the vector size | **Install (274 MB)**: `POST /api/pull` with progress, onto the configured server |
| Speaker models | speaker separation | files present, hashes match | **Download** (otherwise on first use) |
| Notes folder and index | Library | writable; index opens | **Rebuild index** |

Each row is ✓ (ready), ⚠ (works but degraded, or downloads on first use) or ✗
(needed and missing).

**In the app**
- The Library has a **Setup Check** sheet, which **Check Setup…** in the menu also
  opens.
- The menu's existing warning lines stay, for problems that block notes.

**On the command line**
- `NoteTaker.app/Contents/MacOS/NoteTaker doctor` prints the same table, with a fix
  on each failing row.
- It exits non-zero if anything required is missing; `--json` is for the app.
- `doctor --install` downloads whatever is missing: the speech and speaker models,
  plus the search model and the recommended chat model onto the Ollama server. It
  never installs Ollama itself.

The Ollama pull API pulls onto whatever server is configured, including a remote
one. The UI names the server it's pulling onto.

### Settings added

| Setting | Default | |
|---|---|---|
| `embed_model` | `nomic-embed-text` | any Ollama embedding model |
| `memory` | `true` | add Related sections and look-done suggestions |
| `my_name` | `""` | treat this name as "You" |
| `whisper_model` (changed) | `large-v3-turbo-q5_0` / `small.en-q5_1` | ggml model names; v0.3 names are mapped |

### README

- **Setup section:**
  1. install the app
  2. install Ollama
  3. open the app; the Setup window downloads everything else
  
  It also covers the same steps from Terminal (`doctor --install`).
- **Build from source:** Command Line Tools, `scripts/fetch-vendor.sh`, `make_app.sh`
  and `scripts/test.sh`.
- **Licenses:** the bundled engines and model licenses.
- **Models table:** what each model is for, its size, whether it's required, and how
  to change it.
- **"Moving to another Mac":** the checklist again, with `doctor --install`.
- **Library:** the window, the properties format (so Obsidian users know their notes
  work there), and `vocabulary.json`.
- **Privacy:** rows for the index, search vectors (note text goes to the configured
  Ollama server for embedding, like summaries do), backups, and vocabulary.
- `settings.example.toml` gains the new settings.

### Stages and releases

1. **v0.4.0, self-contained.**
   - The native pipeline, at parity with v0.3.1.
   - Vendored engines, the model manager, the Setup window, Setup Check and `doctor`.
   - The settings migration.
   - A README with the new setup.
2. **v0.5.0, organized notes.**
   - Properties, vocabulary, extraction, the index and the Library window.
   - Organizing older notes.
3. **v0.6.0, memory and Ask.**

*(My call: self-containment first, because everything after it is built on the
native Core. Each release is usable alone.)*

## Left to the builder

- The YAML subset implementation, prompt wording, chunk sizes and the ranking-fusion
  constant.
- The `LibraryStore` API shape.
- SwiftUI layout details and how note bodies are rendered.
- The test approach. There are no tests today.
  - **Swift Testing, Core side:** settings TOML, properties round-trip, action-item
    parsing and ticking, alias mapping, attribution, chunking, incremental indexing,
    search with fake vectors, the Ollama client against a stubbed `URLProtocol`, the
    model catalog and hash checks, and doctor output.
  - **Pipeline end to end:** run on the synthetic call against the real engines.
  - **App:** self-test flags, like the existing `--selftest-*` flags.
- Whether to use whisper.cpp's built-in voice-activity detection to stop invented
  text during silence. Adopt it only if transcript timestamps still map to the
  recording correctly.
- Handling iCloud files that haven't downloaded yet (skip them and retry later is
  fine).

## Calls I made (for review)

- Standard Markdown links rather than Obsidian `[[wiki links]]`.
- `vocabulary.json` lives inside the notes folder; the index lives in Application
  Support.
- "Looks done" items are suggested, never ticked automatically.
- The summary never sees past meetings; memory is a separate step.
- A native pipeline (whisper.cpp + sherpa-onnx) instead of bundled Python.
- Ollama stays an outside install, set up from inside the app.
- Processing runs in a child copy of the app, for crash isolation.
- Default speech model: `large-v3-turbo-q5_0` on Apple silicon, `small.en-q5_1` on
  Intel.
- Plain `swiftc` build with Swift Testing (SwiftPM is broken on the dev machine).
- The note-ready notification opens the Library rather than the file.
- Default meeting types: Interview, 1:1, Team meeting, Class, Call, Other.
- Search model: `nomic-embed-text`.
- Releases: v0.4.0 (self-contained), v0.5.0 (organized notes and Library), v0.6.0
  (memory and Ask).
