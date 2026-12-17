"""End-to-end processing: mix recorded tracks -> transcribe -> summarize -> note."""
import json
import re
import shutil
import subprocess
import wave
from datetime import datetime
from pathlib import Path

from . import config, summarize, transcribe

SILENT_DB = -60.0  # mean volume below this counts as "nothing recorded"
SESSION_STAMP_FORMAT = "%Y-%m-%d_%H%M%S"
PROCESSED_MARKER = "processed.json"


def _ffmpeg():
    path = shutil.which("ffmpeg")
    if not path:
        raise RuntimeError("ffmpeg not found. Install it with: brew install ffmpeg")
    return path


def _run(cmd):
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        tail = proc.stderr.strip().splitlines()[-3:]
        raise RuntimeError(f"{Path(cmd[0]).name} failed: {' '.join(tail)}")
    return proc


def recorded_tracks(session_dir):
    """The audio tracks in a session folder that contain more than a header."""
    session_dir = Path(session_dir)
    return [p for p in (session_dir / "system.wav", session_dir / "mic.wav")
            if p.exists() and p.stat().st_size > 4096]


def prepare_mixed_audio(session_dir):
    """Mix system.wav + mic.wav into one 16 kHz mono WAV, the format Whisper wants."""
    tracks = recorded_tracks(session_dir)
    if not tracks:
        raise RuntimeError("No audio was recorded in this session.")
    mixed = Path(session_dir) / "mixed-16k.wav"
    cmd = [_ffmpeg(), "-y", "-loglevel", "error"]
    for track in tracks:
        cmd += ["-i", str(track)]
    if len(tracks) == 2:
        cmd += ["-filter_complex", "[0:a][1:a]amix=inputs=2:duration=longest:normalize=0"]
    cmd += ["-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(mixed)]
    _run(cmd)
    return mixed


def mean_volume_db(wav):
    """Mean volume in dB via ffmpeg volumedetect, or None if it can't be measured."""
    try:
        proc = subprocess.run(
            [_ffmpeg(), "-i", str(wav), "-af", "volumedetect", "-f", "null", "-"],
            capture_output=True, text=True, timeout=600)
        match = re.search(r"mean_volume:\s*(-?[\d.]+)\s*dB", proc.stderr)
        return float(match.group(1)) if match else None
    except Exception:
        return None


def wav_seconds(wav):
    try:
        with wave.open(str(wav), "rb") as handle:
            return handle.getnframes() / float(handle.getframerate())
    except Exception:
        return 0.0


def session_started_at(session_dir):
    try:
        return datetime.strptime(Path(session_dir).name, SESSION_STAMP_FORMAT)
    except ValueError:
        return datetime.fromtimestamp(Path(session_dir).stat().st_mtime)


def note_filename(started_at, title):
    safe = re.sub(r"[/:\\\n\r\t]+", " ", title).strip(" .")
    safe = re.sub(r"\s+", " ", safe)[:80] or "Meeting"
    return f"{started_at:%Y-%m-%d %H%M} {safe}.md"


def format_duration(seconds):
    seconds = int(round(seconds))
    hours, rem = divmod(seconds, 3600)
    minutes, secs = divmod(rem, 60)
    return f"{hours}:{minutes:02d}:{secs:02d}" if hours else f"{minutes}:{secs:02d}"


def _load_track(wav):
    """Decode a track to 16 kHz mono float32 samples (numpy array)."""
    import numpy as np

    proc = subprocess.run(
        [_ffmpeg(), "-loglevel", "error", "-i", str(wav),
         "-f", "s16le", "-ac", "1", "-ar", "16000", "-"],
        capture_output=True, check=True)
    return np.frombuffer(proc.stdout, dtype=np.int16).astype(np.float32) / 32768.0


def label_speakers(session_dir, segments):
    """Label each segment "You" (microphone) or "Them" (system audio).

    The two tracks are recorded separately, so whichever track is louder during
    a segment (relative to that track's own typical speech level) tells us who
    was talking. Returns None when it can't be worked out.
    """
    session_dir = Path(session_dir)
    tracks = recorded_tracks(session_dir)
    if len(tracks) != 2 or not segments:
        return None
    try:
        import numpy as np

        rate, frame = 16000, 800  # 50 ms frames
        envelopes = []
        for wav in (session_dir / "mic.wav", session_dir / "system.wav"):
            samples = _load_track(wav)
            usable = len(samples) // frame * frame
            rms = np.sqrt(np.mean(samples[:usable].reshape(-1, frame) ** 2, axis=1))
            active = rms[rms > 1e-4]
            if active.size == 0:
                return None  # a silent track can't help
            envelopes.append(rms / max(np.percentile(active, 95), 1e-6))
        mic_env, sys_env = envelopes

        labels = []
        for seg in segments:
            lo = int(seg["start"] * rate / frame)
            hi = max(lo + 1, int(seg["end"] * rate / frame))
            mic = float(mic_env[lo:hi].mean()) if lo < len(mic_env) else 0.0
            sys_ = float(sys_env[lo:hi].mean()) if lo < len(sys_env) else 0.0
            labels.append("You" if mic > sys_ else "Them")
        return labels
    except Exception:
        return None


def _audio_warnings(session_dir, mixed):
    """Warnings about missing/silent tracks. Returns (warnings, nothing_audible)."""
    session_dir = Path(session_dir)
    sys_wav, mic_wav = session_dir / "system.wav", session_dir / "mic.wav"
    tracks = recorded_tracks(session_dir)
    sys_db = mean_volume_db(sys_wav) if sys_wav in tracks else None
    mic_db = mean_volume_db(mic_wav) if mic_wav in tracks else None
    mixed_db = mean_volume_db(mixed)

    if mixed_db is not None and mixed_db < SILENT_DB:
        return ([
            "The recording is silent. Check that NoteTaker is allowed under "
            "**System Settings → Privacy & Security → Screen & System Audio "
            "Recording** and **Microphone**, then record again."
        ], True)

    warnings = []
    if sys_wav not in tracks:
        warnings.append(
            "Other participants (system audio) weren't recorded. Allow NoteTaker "
            "under System Settings → Privacy & Security → Screen & System Audio Recording.")
    elif sys_db is not None and sys_db < SILENT_DB:
        warnings.append(
            "The other participants' audio is silent. A missing *System Audio "
            "Recording* permission is the usual cause.")
    if mic_wav not in tracks:
        warnings.append(
            "Your microphone wasn't recorded. Allow NoteTaker under System "
            "Settings → Privacy & Security → Microphone.")
    elif mic_db is not None and mic_db < SILENT_DB:
        warnings.append(
            "Your microphone track is silent. Check the input device in "
            "System Settings → Sound.")
    return warnings, False


def _write_note(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".md.tmp")
    tmp.write_text(text, encoding="utf-8")
    tmp.replace(path)


def _unique(path):
    candidate, n = path, 2
    while candidate.exists():
        candidate = path.with_name(f"{path.stem} ({n}){path.suffix}")
        n += 1
    return candidate


def _finish(session_dir, note_path):
    """Delete the audio, or mark the session processed when keeping recordings."""
    session_dir = Path(session_dir)
    if config.KEEP_RECORDINGS:
        for scratch in session_dir.glob("mixed-16k.wav"):
            scratch.unlink(missing_ok=True)
        (session_dir / PROCESSED_MARKER).write_text(
            json.dumps({"note": str(note_path)}), encoding="utf-8")
    else:
        shutil.rmtree(session_dir, ignore_errors=True)


def process_session(session_dir, on_status=None, on_progress=None):
    """Turn one recording session folder into a Markdown note. Returns a result dict."""
    session_dir = Path(session_dir)
    status = on_status or (lambda _msg: None)
    started_at = session_started_at(session_dir)

    status("Mixing audio…")
    mixed = prepare_mixed_audio(session_dir)
    duration = wav_seconds(mixed)

    status("Checking audio levels…")
    warnings, nothing_audible = _audio_warnings(session_dir, mixed)

    if nothing_audible:
        title = "Meeting (no audio)"
        note_path = _unique(config.NOTES_DIR / note_filename(started_at, title))
        _write_note(note_path, f"# {title}\n\n"
                    f"- **Recorded:** {started_at:%A, %B %-d, %Y at %-I:%M %p}\n"
                    f"- **Duration:** {format_duration(duration)}\n\n"
                    + "\n".join(f"> ⚠️ {w}" for w in warnings) + "\n")
        _finish(session_dir, note_path)
        return {"note_path": str(note_path), "title": title, "warnings": warnings}

    status("Transcribing…")
    result = transcribe.transcribe(mixed, on_progress=on_progress)
    speakers = label_speakers(session_dir, result["segments"])
    transcript = transcribe.format_lines(result["segments"], speakers)
    if not transcript:
        warnings.append("Whisper found no speech in the recording.")

    notes_md = None
    if transcript:
        status("Summarizing…")
        try:
            if len(transcript) > config.CHUNK_CHAR_THRESHOLD:
                notes_md = summarize.summarize_chunked(transcript)
            else:
                notes_md = summarize.summarize(transcript)
        except Exception as exc:  # never lose the transcript because the LLM failed
            warnings.append(f"No summary: {exc} The full transcript is below.")

    if notes_md:
        title = summarize.extract_title(notes_md) or "Meeting"
        body = summarize.strip_title_line(notes_md)
        summary_by = f"Ollama `{summarize.effective_model()}`"
    else:
        title, body, summary_by = "Meeting transcript", "", "none"

    status("Writing note…")
    note_path = _unique(config.NOTES_DIR / note_filename(started_at, title))
    parts = [
        f"# {title}\n",
        f"- **Recorded:** {started_at:%A, %B %-d, %Y at %-I:%M %p}",
        f"- **Duration:** {format_duration(duration)}",
        f"- **Transcription:** Whisper `{config.WHISPER_MODEL}` · "
        f"**Summary:** {summary_by}\n",
    ]
    if warnings:
        parts.append("\n".join(f"> ⚠️ {w}" for w in warnings) + "\n")
    if body:
        parts.append(body + "\n")
    if transcript:
        parts.append(
            "---\n\n<details>\n<summary>Full transcript</summary>\n\n"
            + transcript + "\n\n</details>")
    _write_note(note_path, "\n".join(parts) + "\n")

    _finish(session_dir, note_path)
    return {"note_path": str(note_path), "title": title, "warnings": warnings,
            "transcription_seconds": round(result["seconds"], 1)}


def pending_sessions():
    """Recording folders that hold audio but haven't been turned into a note."""
    if not config.RECORDINGS_DIR.exists():
        return []
    return sorted(
        d for d in config.RECORDINGS_DIR.iterdir()
        if d.is_dir() and not (d / PROCESSED_MARKER).exists() and recorded_tracks(d)
    )


def check_environment(models=None):
    """Problems that would stop a recording from turning into a good note."""
    import importlib.util

    problems = []
    if not shutil.which("ffmpeg"):
        problems.append("ffmpeg isn't installed. Run: brew install ffmpeg")
    if importlib.util.find_spec("whisper") is None:
        problems.append("Whisper isn't installed. Run: python3 -m pip install openai-whisper")
    problem = summarize.check_ollama(models)
    if problem:
        problems.append(problem)
    return problems
