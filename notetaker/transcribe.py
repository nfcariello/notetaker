"""Local speech-to-text with openai-whisper."""
import importlib
import os
import time
import types
from pathlib import Path

from . import config

_model = None


def _get_model():
    global _model
    if _model is None:
        import whisper  # heavy import (torch): keep it lazy
        _model = whisper.load_model(config.WHISPER_MODEL)
    return _model


# Whisper models offered in the app, fastest first.
MODELS = ["tiny.en", "base.en", "small.en", "medium.en", "turbo", "large-v3"]


def cached_models():
    """Whisper models already downloaded to this Mac."""
    root = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "whisper"
    return sorted(p.stem for p in root.glob("*.pt")) if root.exists() else []


def _progress_shim(on_progress):
    """A stand-in for whisper's tqdm progress bar that reports a 0..1 fraction."""

    class ProgressBar:
        def __init__(self, total=None, **_kwargs):
            self.total = total or 0
            self.done = 0
            self.last_reported = -1.0

        def __enter__(self):
            return self

        def __exit__(self, *_exc):
            return False

        def update(self, n=1):
            self.done += n
            if not self.total:
                return
            fraction = min(1.0, self.done / self.total)
            if fraction - self.last_reported >= 0.01 or fraction >= 1.0:
                self.last_reported = fraction
                on_progress(fraction)

    return types.SimpleNamespace(tqdm=ProgressBar)


def transcribe(wav_path, on_progress=None, word_timestamps=False):
    """Transcribe a WAV file.

    Returns a dict with:
      text      plain transcript
      segments  [{"start", "end", "text", "words"}] for each non-empty segment;
                "words" ([{"start", "end", "word"}]) only with word_timestamps
      seconds   wall-clock transcription time
    """
    model = _get_model()
    whisper_transcribe = importlib.import_module("whisper.transcribe")
    original_tqdm = whisper_transcribe.tqdm
    if on_progress:
        whisper_transcribe.tqdm = _progress_shim(on_progress)

    started = time.time()
    try:
        result = model.transcribe(
            str(wav_path),
            language=None if config.LANGUAGE == "auto" else config.LANGUAGE,
            fp16=False,
            verbose=False,  # False = "show the progress bar", which our shim captures
            condition_on_previous_text=False,
            word_timestamps=word_timestamps,
        )
    finally:
        whisper_transcribe.tqdm = original_tqdm
    elapsed = time.time() - started

    segments = []
    for seg in result.get("segments", []):
        if not seg["text"].strip():
            continue
        segments.append({
            "start": float(seg["start"]),
            "end": float(seg["end"]),
            "text": seg["text"].strip(),
            "words": [{"start": float(w["start"]), "end": float(w["end"]), "word": w["word"]}
                      for w in seg.get("words", [])],
        })
    return {
        "text": result.get("text", "").strip(),
        "segments": segments,
        "seconds": elapsed,
    }


def format_lines(lines):
    """Transcript text from [(start_seconds, speaker_or_None, text)]."""
    return "\n".join(
        f"[{_stamp(start)}] {who + ': ' if who else ''}{text}" for start, who, text in lines
    )


def _stamp(seconds):
    seconds = int(seconds)
    hours, rem = divmod(seconds, 3600)
    minutes, secs = divmod(rem, 60)
    return f"{hours}:{minutes:02d}:{secs:02d}" if hours else f"{minutes:02d}:{secs:02d}"
