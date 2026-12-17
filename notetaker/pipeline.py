"""End-to-end processing: mix recorded tracks -> transcribe -> summarize -> note."""
import json
import re
import shutil
import subprocess
import wave
from datetime import datetime
from pathlib import Path

from . import config, diarize, summarize, transcribe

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


class SpeakerAttribution:
    """Works out who said what.

    * You vs. the call: the microphone and system audio are separate tracks, so
      whichever is louder at a moment (relative to its own typical speech
      level) says whether you or someone on the call was talking.
    * Voices on the call: speaker turns from diarize.py split "Them" into
      "Speaker 1", "Speaker 2"… when more than one voice is found.
    """

    FRAME = 800  # 50 ms at 16 kHz

    def __init__(self, mic_env=None, sys_env=None, turns=None):
        self.mic_env, self.sys_env = mic_env, sys_env
        self.turns = turns if turns and len({t[2] for t in turns}) > 1 else None
        self.names = {}

    @classmethod
    def for_session(cls, session_dir, turns=None):
        session_dir = Path(session_dir)
        tracks = recorded_tracks(session_dir)
        mic_env = sys_env = None
        if len(tracks) == 2:
            try:
                import numpy as np

                envelopes = []
                for wav in (session_dir / "mic.wav", session_dir / "system.wav"):
                    samples = _load_track(wav)
                    usable = len(samples) // cls.FRAME * cls.FRAME
                    rms = np.sqrt(np.mean(samples[:usable].reshape(-1, cls.FRAME) ** 2, axis=1))
                    active = rms[rms > 1e-4]
                    if active.size == 0:
                        raise ValueError("silent track")
                    envelopes.append(rms / max(np.percentile(active, 95), 1e-6))
                mic_env, sys_env = envelopes
            except Exception:
                mic_env = sys_env = None
        return cls(mic_env, sys_env, turns)

    @property
    def useful(self):
        return self.mic_env is not None or self.turns is not None

    def _level(self, env, start, end):
        lo = int(start * 16000 / self.FRAME)
        hi = max(lo + 1, int(end * 16000 / self.FRAME))
        return float(env[lo:hi].mean()) if lo < len(env) else 0.0

    def _remote(self, start, end):
        if not self.turns:
            return "Them"
        best, best_overlap, nearest, nearest_gap = None, 0.0, None, 1.0
        for t_start, t_end, speaker in self.turns:
            overlap = min(end, t_end) - max(start, t_start)
            if overlap > best_overlap:
                best, best_overlap = speaker, overlap
            gap = max(t_start - end, start - t_end)
            if gap < nearest_gap:
                nearest, nearest_gap = speaker, gap
        speaker = best if best is not None else nearest
        if speaker is None:
            return "Them"
        if speaker not in self.names:  # number voices in order of appearance
            self.names[speaker] = f"Speaker {len(self.names) + 1}"
        return self.names[speaker]

    def who(self, start, end):
        if self.mic_env is not None and \
                self._level(self.mic_env, start, end) > self._level(self.sys_env, start, end):
            return "You"
        return self._remote(start, end)

    def lines(self, segments):
        """[(start, speaker_or_None, text)], split wherever the speaker changes."""
        if not self.useful:
            return [(seg["start"], None, seg["text"]) for seg in segments]
        out = []
        for seg in segments:
            words = seg.get("words") or []
            if not words:
                out.append((seg["start"], self.who(seg["start"], seg["end"]), seg["text"]))
                continue
            runs = []  # [speaker, [words]]
            for word in words:
                speaker = self.who(word["start"], word["end"])
                if runs and runs[-1][0] == speaker:
                    runs[-1][1].append(word)
                else:
                    runs.append([speaker, [word]])
            # Fold one- or two-word blips into a neighbour: they're mostly noise.
            merged = []
            for speaker, run_words in runs:
                if merged and (len(run_words) < 3 or merged[-1][0] == speaker):
                    merged[-1][1].extend(run_words)
                else:
                    merged.append([speaker, run_words])
            if len(merged) > 1 and len(merged[0][1]) < 3:  # a short blip at the start
                merged[1][1][:0] = merged.pop(0)[1]
            for speaker, run_words in merged:
                text = "".join(w["word"] for w in run_words).strip()
                if text:
                    out.append((run_words[0]["start"], speaker, text))
        return out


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

    separate = diarize.status() in ("ready", "downloads on first use") and \
        (session_dir / "system.wav") in recorded_tracks(session_dir)
    status("Transcribing…")
    result = transcribe.transcribe(mixed, on_progress=on_progress, word_timestamps=separate)

    turns = None
    if separate and result["segments"]:
        try:
            turns = diarize.diarize(_load_track(session_dir / "system.wav"),
                                    on_status=status, on_progress=on_progress)
        except Exception as exc:  # optional step: carry on without it
            warnings.append(f"Couldn't separate the speakers on the call: {exc}")
    attribution = SpeakerAttribution.for_session(session_dir, turns)
    transcript = transcribe.format_lines(attribution.lines(result["segments"]))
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
