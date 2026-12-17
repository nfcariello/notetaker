"""Summarize a transcript into structured meeting notes using local Ollama."""
import json
import re
import urllib.error
import urllib.request

from . import config

SYSTEM_PROMPT = """\
You are a meticulous meeting assistant. You will receive a transcript of a \
meeting with [mm:ss] timestamps. Produce clear, structured meeting notes in \
Markdown.

Lines are labeled with who spoke. "You" is the person who recorded the meeting \
and will read these notes; address them as "you". "Speaker 1", "Speaker 2"… \
are distinct people on the call; "Them" is everyone on the call when their \
voices weren't told apart. When the transcript reveals someone's name (people \
greet or address each other), use that name instead of the speaker label. \
Speaker labels come from automatic voice matching and can occasionally be \
wrong at a change of speaker.

Start your response with a line in exactly this format:
TITLE: <a short descriptive title for the meeting, max 8 words>

Then produce these sections:
## Summary
(2-4 sentences capturing the purpose and outcome of the meeting)

## Key Points
(bullet points of the main discussion topics and what was said about them)

## Decisions
(bullet points of decisions that were made; write "None noted" if there were none)

## Action Items
(checklist items in the form "- [ ] task — owner"; the owner is "You", a \
name from the transcript, or omitted if unclear; write "None noted" if there \
were none)

## Open Questions
(bullet points of unresolved questions or follow-ups; write "None noted" if \
there were none)

Rules:
- Be concise and faithful to the transcript. Never invent details.
- Use the same language as the transcript.
- If the transcript is empty or unintelligible, say so plainly in the Summary.
"""

PARTIAL_PROMPT = """\
You are summarizing part of a longer meeting transcript. Lines labeled "You:" \
are the person who recorded the meeting; "Speaker 1", "Speaker 2"… are \
distinct people on the call, and "Them" is everyone on the call. Use names when \
the transcript reveals them, and note which speaker label each name belongs \
to. Produce brief bullet notes of the key points, decisions, and action items \
(with owners) in this part only. Do not invent details.
"""

MERGE_PROMPT = """\
You are merging partial notes from several parts of one long meeting into a \
single set of final meeting notes. Remove duplicates, keep everything \
important, and produce the same Markdown structure you would produce for a \
single transcript: start with a line "TITLE: <short title, max 8 words>", \
then ## Summary, ## Key Points, ## Decisions, ## Action Items, ## Open \
Questions. Never invent details.
"""


def _post(path, payload, timeout):
    req = urllib.request.Request(
        f"{config.OLLAMA_URL}{path}",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _chat(messages, temperature=0.2):
    model = effective_model()
    if not model:
        raise RuntimeError(f"No Ollama model is installed on {config.OLLAMA_URL}.")
    payload = {
        "model": model,
        "messages": messages,
        "stream": False,
        "think": False,
        "options": {"num_ctx": config.NUM_CTX, "temperature": temperature},
    }
    try:
        try:
            data = _post("/api/chat", payload, timeout=1800)
        except urllib.error.HTTPError as exc:
            body = exc.read().decode("utf-8", "replace")
            # Older Ollama builds and non-thinking models reject "think": retry without it.
            if exc.code == 400 and "think" in body:
                payload.pop("think", None)
                data = _post("/api/chat", payload, timeout=1800)
            else:
                raise RuntimeError(f"Ollama error ({exc.code}): {body[:300]}") from exc
    except urllib.error.URLError as exc:
        raise RuntimeError(
            f"Ollama isn't reachable at {config.OLLAMA_URL}. Is Ollama running?"
        ) from exc
    content = data["message"]["content"]
    # Belt and braces: drop any reasoning block a model emits despite think=False.
    content = re.sub(r"<think>.*?</think>", "", content, flags=re.DOTALL)
    return content.strip()


def _server_models():
    """[{name, modified_at}] from the Ollama server, or None if it's unreachable."""
    try:
        req = urllib.request.Request(f"{config.OLLAMA_URL}/api/tags")
        with urllib.request.urlopen(req, timeout=3) as resp:
            tags = json.loads(resp.read().decode("utf-8"))
    except Exception:
        return None
    return [m for m in tags.get("models", []) if m.get("name")]


def list_models():
    """Model names installed on the configured Ollama server, or None if it's unreachable."""
    models = _server_models()
    return None if models is None else sorted(m["name"] for m in models)


_effective_model = None


def effective_model():
    """The configured model or, when none is set, the newest one on the server."""
    global _effective_model
    if config.OLLAMA_MODEL:
        return config.OLLAMA_MODEL
    if _effective_model is None:
        models = [m for m in (_server_models() or []) if "embed" not in m["name"]]
        models.sort(key=lambda m: m.get("modified_at", ""), reverse=True)
        _effective_model = models[0]["name"] if models else ""
    return _effective_model


def check_ollama(models=None):
    """Return None if Ollama is up and has the model to use, else a problem string."""
    if models is None:
        models = list_models()
    if models is None:
        return (f"Ollama isn't reachable at {config.OLLAMA_URL}. Start Ollama (or change "
                "the server under Summaries), or notes will contain only the transcript.")
    if not models:
        return f"No models are installed on {config.OLLAMA_URL}. Run: ollama pull <model>"
    model = config.OLLAMA_MODEL
    if model and model not in models and f"{model}:latest" not in models:
        return (f"The Ollama model '{model}' isn't installed on {config.OLLAMA_URL}. "
                "Choose one under Summaries.")
    return None


def summarize(transcript):
    messages = [
        {"role": "system", "content": SYSTEM_PROMPT},
        {"role": "user", "content": "TRANSCRIPT:\n" + transcript},
    ]
    return _chat(messages)


def summarize_chunked(timestamped_transcript):
    """Summarize a very long transcript in chunks, then merge the results."""
    lines = timestamped_transcript.splitlines()
    chunks, current, current_len = [], [], 0
    for line in lines:
        if current_len + len(line) > 60_000 and current:
            chunks.append("\n".join(current))
            current, current_len = [], 0
        current.append(line)
        current_len += len(line) + 1
    if current:
        chunks.append("\n".join(current))

    partials = []
    for chunk in chunks:
        partials.append(_chat(
            [
                {"role": "system", "content": PARTIAL_PROMPT},
                {"role": "user", "content": chunk},
            ],
            temperature=0.1,
        ))

    combined = "\n\n".join(f"### Part {i}\n{p}" for i, p in enumerate(partials, 1))
    return _chat([
        {"role": "system", "content": MERGE_PROMPT},
        {"role": "user", "content": "PARTIAL NOTES:\n" + combined},
    ])


def extract_title(markdown_text):
    for line in markdown_text.splitlines():
        stripped = line.strip()
        if stripped.upper().startswith("TITLE:"):
            return stripped.split(":", 1)[1].strip(" -—")
    return None


def strip_title_line(markdown_text):
    out, skipped = [], False
    for line in markdown_text.splitlines():
        if not skipped and line.strip().upper().startswith("TITLE:"):
            skipped = True
            continue
        out.append(line)
    return "\n".join(out).strip()