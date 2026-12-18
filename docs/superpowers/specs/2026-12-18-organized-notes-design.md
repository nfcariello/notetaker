# Organized notes: properties, Library window, memory and Ask

Status: design, awaiting approval · 2026-12-18

## Why

NoteTaker turns a meeting into a good Markdown note, but each note stands alone in a
flat folder. A few weeks later you can't easily answer "what did we decide about X?",
"what do I still owe Alex?" or "what happened in the last three meetings on this
project?". The goal is to make notes useful long after the meeting, using only local
models (Whisper and Ollama) and keeping the notes as plain files the user owns.

The user's words: "how can we best organize the notes so they're actually useful",
"maybe obsidian isn't the right path". They approved approach 1 below, the small
local search model, and asked that setup instructions cover every model, with the app
checking that the models are installed and working.

## Goals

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
- **Heavy dependencies.** No vector database server, web UI or Electron. No new
  required Python packages.

## Constraints

- macOS 14.2+, universal binary built by `make_app.sh` with `swiftc` (no Xcode
  project), ad-hoc signed. SwiftUI and Observation (macOS 14) are available.
- Python 3.11+ (the existing pipeline uses `tomllib`). Standard-library `sqlite3`
  with FTS5 (verified: SQLite 3.45.1 on the dev Mac). `numpy` is already present as
  a Whisper dependency.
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
   - **Checks in Python:** names are mapped to their canonical form through the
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
- **Scope:** only Python reads and writes it. Every writer (the pipeline process and
  the Library worker) opens it with a busy timeout. Indexing a file is an
  idempotent upsert keyed by path, so two processes indexing the same file is
  harmless. The worker reads from SQLite on each request and keeps no cached copy.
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
  - **Meaning:** cosine similarity in numpy over all chunk vectors, by brute force.
    That's plenty for thousands of notes.
  - **Combined:** the two result lists are merged with reciprocal rank fusion.
  - **No search model:** keyword only, and the UI says so.
- **Search model:** `embed_model` setting, default `nomic-embed-text` (about 274 MB),
  called with `POST /api/embed`.
  - Some models need task prefixes; nomic uses `search_document:` and `search_query:`.
    A small table by model family handles this, and unknown models get no prefix.

### The Python worker (`python3 -m notetaker serve`)

- **Lifetime:** a long-lived process that the Library window starts when it opens.
  It exits when the window has been closed for 5 minutes, or when stdin closes.
- **Protocol:** one JSON request or response per line on stdin and stdout. Each
  request has an `id`. Long jobs (Ask, Organize, installing a model) stream events
  tagged with the same `id` and end with a final event.
- **Requests:**
  - **Notes:** list notes (with filters), get one note, update properties, tick an
    action item.
  - **Vocabulary:** rename or merge a tag, project or person (this edits properties
    across notes and updates the aliases); edit the types list.
  - **Suggestions:** accept or dismiss a suggestion.
  - **Search and Ask:** search, ask.
  - **Index and older notes:** reindex, organize (one note or all unorganized notes).
  - **Setup:** run the setup check, install missing models.
- **Why one process:** all file and index logic lives in Python, once. Swift is only
  the view. Reading SQLite directly from Swift could come later as an optimization.
  *(My call.)*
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
  (FSEvents, debounced) and asks the worker to reindex, so edits made in another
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

One Python function produces one report. The CLI shows it, and so does the app.

| Component | Needed for | Check | Fix |
|---|---|---|---|
| Python 3.11+ | everything | the app finds it (existing logic) | instructions |
| ffmpeg | audio | on PATH | copy `brew install ffmpeg` |
| Whisper package | transcription | importable | copy the pip command |
| Whisper model (configured) | transcription | file in Whisper's cache | **Download now**, with progress (otherwise it downloads on first use) |
| Ollama server | summaries, search, Ask | `/api/version` answers | instructions: start Ollama, or Change Server |
| Chat model | summaries, Ask | on the server; **Test** sends a one-line prompt | instructions with an example `ollama pull` |
| Search model | search, memory, Ask | on the server (with or without `:latest`); **Test** embeds a word and checks the vector size | **Install (274 MB)**: `POST /api/pull` with progress, onto the configured server |
| sherpa-onnx | speaker separation | importable | copy the pip command |
| Speaker models | speaker separation | files present, hashes match | **Download now** (existing downloader) |
| Notes folder and index | Library | writable; index opens | **Rebuild index** |

Each row is ✓ (ready), ⚠ (works but degraded, or downloads on first use) or ✗
(needed and missing).

**In the app**
- The Library has a **Setup Check** sheet, which **Check Setup…** in the menu also
  opens.
- The menu's existing warning lines stay, for problems that block notes.

**On the command line**
- `python3 -m notetaker doctor` prints the same table, with a fix command on each
  failing row.
- It exits non-zero if anything required is missing; `--json` is for the app.
- `python3 -m notetaker doctor --install` downloads missing *models* only (Whisper,
  search, speaker). It prints, but never runs, pip, brew and `ollama pull` commands
  for the chat model.

The Ollama pull API pulls onto whatever server is configured, including a remote
one. The UI names the server it's pulling onto.

### Settings added

| Setting | Default | |
|---|---|---|
| `embed_model` | `nomic-embed-text` | any Ollama embedding model |
| `memory` | `true` | add Related sections and look-done suggestions |
| `my_name` | `""` | treat this name as "You" |

### README

- **Setup section**, in step order:
  1. Python and the pip requirements
  2. ffmpeg
  3. Ollama, a chat model, and `ollama pull nomic-embed-text`
  4. open the app, or run `doctor`
- **Models table:** what each model is for, its size, whether it's required, and how
  to change it.
- **"Moving to another Mac":** the checklist again, with `doctor --install`.
- **Library:** the window, the properties format (so Obsidian users know their notes
  work there), and `vocabulary.json`.
- **Privacy:** rows for the index, search vectors (note text goes to the configured
  Ollama server for embedding, like summaries do), backups, and vocabulary.
- `settings.example.toml` gains the new settings.

### Stages and releases

1. **Foundation:** properties, vocabulary, extraction, index, worker, `doctor`, setup
   check, README setup, and organizing existing notes.
2. **Library window:** browsing, review, action items, search.
   - Stages 1 and 2 ship together as **v0.4.0**.
3. **Memory and Ask.** Ships as **v0.5.0**.

*(My call: the window is what makes stage 1 visible, so they ship together.)*

## Left to the builder

- The YAML subset implementation, prompt wording, chunk sizes and the ranking-fusion
  constant.
- The worker message schema.
- SwiftUI layout details and how note bodies are rendered.
- The test approach. There are no tests today: standard-library `unittest` for the
  Python side (properties round-trip, action-item parsing and ticking, alias mapping,
  incremental indexing, search with fake vectors, Ollama calls against a fake local
  server, doctor output), plus self-test flags in the app, like the existing
  `--selftest-*` flags.
- Handling iCloud files that haven't downloaded yet (skip them and retry later is
  fine).

## Calls I made (for review)

- Standard Markdown links rather than Obsidian `[[wiki links]]`.
- `vocabulary.json` lives inside the notes folder; the index lives in Application
  Support.
- "Looks done" items are suggested, never ticked automatically.
- The summary never sees past meetings; memory is a separate step.
- One long-lived Python worker owns files and the index.
- The note-ready notification opens the Library rather than the file.
- Default meeting types: Interview, 1:1, Team meeting, Class, Call, Other.
- Search model: `nomic-embed-text`.
- Releases: v0.4.0 (foundation and Library), then v0.5.0 (memory and Ask).
