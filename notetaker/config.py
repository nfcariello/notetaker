"""Central configuration for NoteTaker.

Values come from, in increasing priority:
  1. the defaults below
  2. settings.toml in the NoteTaker folder (~/Library/Application Support/NoteTaker)
  3. NOTETAKER_* environment variables
"""
import json
import os
import re
import tomllib
from pathlib import Path

# Settings, recordings and other app data. The app passes this in; the default
# matches it for command-line use.
HOME_DIR = Path(
    os.environ.get("NOTETAKER_HOME") or "~/Library/Application Support/NoteTaker"
).expanduser()
SETTINGS_FILE = HOME_DIR / "settings.toml"

_DEFAULTS = {
    "whisper_model": "medium.en",
    "language": "en",
    "ollama_url": "http://localhost:11434",
    "ollama_model": "",  # empty: the newest model installed on the server
    "num_ctx": 32768,
    "keep_recordings": False,
    "chunk_threshold": 90000,
    "separate_speakers": True,  # used when sherpa-onnx is installed
    "speaker_threshold": 0.5,   # lower finds more distinct voices
    "notes_dir": "~/Documents/NoteTaker",
    "recordings_dir": str(HOME_DIR / "recordings"),
}


def _load_settings():
    values = dict(_DEFAULTS)
    if SETTINGS_FILE.exists():
        with SETTINGS_FILE.open("rb") as handle:
            file_values = tomllib.load(handle)
        unknown = set(file_values) - set(_DEFAULTS)
        if unknown:
            raise ValueError(
                f"Unknown setting(s) in {SETTINGS_FILE.name}: {', '.join(sorted(unknown))}"
            )
        values.update(file_values)
    for key, default in _DEFAULTS.items():
        env = os.environ.get(f"NOTETAKER_{key.upper()}")
        if env is None:
            continue
        if isinstance(default, bool):
            values[key] = env.strip().lower() in ("1", "true", "yes", "on")
        elif isinstance(default, int):
            values[key] = int(env)
        elif isinstance(default, float):
            values[key] = float(env)
        else:
            values[key] = env
    return values


def env_overrides():
    """Settings currently forced by NOTETAKER_* environment variables."""
    return sorted(key for key in _DEFAULTS if f"NOTETAKER_{key.upper()}" in os.environ)


def write_setting(key, value):
    """Set one value in settings.toml, keeping the file's other lines and comments."""
    if key not in _DEFAULTS:
        raise ValueError(f"Unknown setting: {key}")
    default = _DEFAULTS[key]
    if isinstance(default, bool):
        literal = "true" if str(value).strip().lower() in ("1", "true", "yes", "on") else "false"
    elif isinstance(default, int):
        literal = str(int(value))
    elif isinstance(default, float):
        literal = repr(float(value))
    else:
        literal = json.dumps(str(value))  # a valid TOML basic string
    line = f"{key} = {literal}"
    text = SETTINGS_FILE.read_text(encoding="utf-8") if SETTINGS_FILE.exists() else ""
    pattern = re.compile(rf"^[ \t]*{re.escape(key)}[ \t]*=.*$", re.MULTILINE)
    if pattern.search(text):
        text = pattern.sub(lambda _m: line, text, count=1)
    else:
        text = text.rstrip("\n") + ("\n" if text else "") + line + "\n"
    tomllib.loads(text)  # never write a file that won't load
    SETTINGS_FILE.parent.mkdir(parents=True, exist_ok=True)
    SETTINGS_FILE.write_text(text, encoding="utf-8")


_settings = _load_settings()

# --- Transcription (local Whisper) ---
# "medium.en" is accurate; "small.en" / "base.en" are faster.
WHISPER_MODEL = _settings["whisper_model"]
LANGUAGE = _settings["language"]  # "auto" lets Whisper detect it (multilingual models only)

# --- Summarization (local Ollama) ---
OLLAMA_URL = _settings["ollama_url"].rstrip("/")
OLLAMA_MODEL = _settings["ollama_model"]
NUM_CTX = int(_settings["num_ctx"])

# --- Storage ---
NOTES_DIR = Path(_settings["notes_dir"]).expanduser()
RECORDINGS_DIR = Path(_settings["recordings_dir"]).expanduser()
# When true, recorded audio is kept after the note is written.
KEEP_RECORDINGS = bool(_settings["keep_recordings"])

# --- Speaker separation (optional; needs sherpa-onnx) ---
SEPARATE_SPEAKERS = bool(_settings["separate_speakers"])
SPEAKER_THRESHOLD = float(_settings["speaker_threshold"])

# Transcripts longer than this (characters, ~4 chars/token) are summarized in
# chunks and merged, so very long meetings don't overflow the context window.
CHUNK_CHAR_THRESHOLD = int(_settings["chunk_threshold"])
