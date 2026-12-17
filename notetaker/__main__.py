"""Command-line entry point used by NoteTaker.app (and handy for debugging).

    python3 -m notetaker process <session_dir>   turn a recording into a note
    python3 -m notetaker pending                 list recordings not yet processed
    python3 -m notetaker info                    settings, models + problems (JSON)
    python3 -m notetaker set <key> <value>       change a value in settings.toml

`process` reports progress on stdout, one message per line:
    STATUS <text>      a human-readable stage ("Transcribing…")
    PROGRESS <0..1>    transcription progress
    RESULT <json>      the finished note (last line, exit code 0)
    ERROR <text>       failure (exit code 1; the recording is kept for a retry)
"""
import json
import os
import ssl
import sys


def _use_certifi_if_needed():
    """python.org's Python has no CA certificates until its "Install Certificates"
    script runs, which breaks HTTPS model downloads (Whisper's and ours). Fall back
    to certifi's bundle (a Whisper dependency); downloads are still verified."""
    paths = ssl.get_default_verify_paths()
    if paths.cafile or paths.capath:
        return
    try:
        import certifi
    except ImportError:
        return
    os.environ.setdefault("SSL_CERT_FILE", certifi.where())


def _emit(kind, payload):
    print(f"{kind} {payload}", flush=True)


def _process(session_dir):
    from . import pipeline

    try:
        result = pipeline.process_session(
            session_dir,
            on_status=lambda msg: _emit("STATUS", msg),
            on_progress=lambda frac: _emit("PROGRESS", f"{frac:.3f}"),
        )
    except Exception as exc:
        _emit("ERROR", str(exc).replace("\n", " ") or type(exc).__name__)
        return 1
    _emit("RESULT", json.dumps(result))
    return 0


def _info():
    try:
        from . import config, diarize, pipeline, summarize, transcribe
    except Exception as exc:  # e.g. a typo in settings.toml
        print(json.dumps({"problems": [f"Settings error: {exc}"]}))
        return 1
    models = summarize.list_models()
    print(json.dumps({
        "settings_file": str(config.SETTINGS_FILE),
        "notes_dir": str(config.NOTES_DIR),
        "recordings_dir": str(config.RECORDINGS_DIR),
        "ollama_url": config.OLLAMA_URL,
        "ollama_model": config.OLLAMA_MODEL,  # "" means automatic
        "ollama_model_effective": summarize.effective_model() if models else "",
        "ollama_models": models,  # null when the server can't be reached
        "whisper_model": config.WHISPER_MODEL,
        "whisper_models": transcribe.MODELS,
        "whisper_cached": transcribe.cached_models(),
        "separate_speakers": config.SEPARATE_SPEAKERS,
        "speaker_separation": diarize.status(),
        "env_overrides": config.env_overrides(),
        "problems": pipeline.check_environment(models),
    }))
    return 0


def _set(key, value):
    try:
        from . import config
        config.write_setting(key, value)
    except Exception as exc:
        print(f"ERROR {exc}", flush=True)
        return 1
    print(f"OK {key}", flush=True)
    return 0


def main(argv):
    _use_certifi_if_needed()
    if len(argv) == 2 and argv[0] == "process":
        return _process(argv[1])
    if argv == ["info"]:
        return _info()
    if len(argv) == 3 and argv[0] == "set":
        return _set(argv[1], argv[2])
    if argv == ["pending"]:
        from . import pipeline
        for session in pipeline.pending_sessions():
            print(session)
        return 0
    print(__doc__.strip(), file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
