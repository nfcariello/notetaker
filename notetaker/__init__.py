"""NoteTaker — local meeting capture, transcription, and summarization.

Captures Zoom (and any other meeting app) audio natively via macOS Core Audio
process taps + microphone, transcribes locally with Whisper, and summarizes
into Markdown notes with a local Ollama model. Nothing leaves your Mac.
"""

__version__ = "0.2.0"