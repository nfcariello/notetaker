"""Tell apart the different voices on the call (the system-audio track).

Optional: needs `python3 -m pip install sherpa-onnx`. It runs the pyannote
segmentation-3.0 model plus WeSpeaker ResNet34-LM voice embeddings (the same
pair pyannote 3.1 uses) on the CPU via ONNX Runtime. The two models (~33 MB)
download once from the sherpa-onnx GitHub releases and are checked against
pinned SHA-256 hashes.
"""
import hashlib
import importlib.util
import os
import tarfile
import urllib.request
from pathlib import Path

from . import config

MODELS_DIR = config.HOME_DIR / "models"
SEGMENTATION_MODEL = MODELS_DIR / "pyannote-segmentation-3.0.onnx"
EMBEDDING_MODEL = MODELS_DIR / "wespeaker-voxceleb-resnet34-LM.onnx"

_RELEASES = "https://github.com/k2-fsa/sherpa-onnx/releases/download"
_SEGMENTATION_ARCHIVE = (
    f"{_RELEASES}/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2",
    "24615ee884c897d9d2ba09bb4d30da6bb1b15e685065962db5b02e76e4996488",
    "sherpa-onnx-pyannote-segmentation-3-0/model.onnx",
    "220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079",
)
_EMBEDDING = (
    # (sic: "recongition" is the release tag's real spelling)
    f"{_RELEASES}/speaker-recongition-models/wespeaker_en_voxceleb_resnet34_LM.onnx",
    "ce2c5db3fb2c438f1d58de35577c951bc27ea0d41ef74968de4a480a1a59e39b",
)


def installed():
    return importlib.util.find_spec("sherpa_onnx") is not None


def status():
    """One of: off, not installed, downloads on first use, ready."""
    if not config.SEPARATE_SPEAKERS:
        return "off"
    if not installed():
        return "not installed"
    if not (SEGMENTATION_MODEL.exists() and EMBEDDING_MODEL.exists()):
        return "downloads on first use"
    return "ready"


def _sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def _download(url, expected_sha, dest):
    tmp = dest.with_suffix(dest.suffix + ".part")
    with urllib.request.urlopen(url, timeout=60) as resp, open(tmp, "wb") as out:
        for block in iter(lambda: resp.read(1 << 20), b""):
            out.write(block)
    if _sha256(tmp) != expected_sha:
        tmp.unlink(missing_ok=True)
        raise RuntimeError(f"Downloaded file failed its checksum: {url}")
    os.replace(tmp, dest)


def ensure_models(on_status=None):
    MODELS_DIR.mkdir(parents=True, exist_ok=True)
    if not SEGMENTATION_MODEL.exists():
        if on_status:
            on_status("Downloading speaker models (one time)…")
        url, archive_sha, member, model_sha = _SEGMENTATION_ARCHIVE
        archive = MODELS_DIR / "segmentation.tar.bz2"
        _download(url, archive_sha, archive)
        try:
            with tarfile.open(archive, "r:bz2") as tar:
                data = tar.extractfile(member).read()  # just this one file, by name
        finally:
            archive.unlink(missing_ok=True)
        if hashlib.sha256(data).hexdigest() != model_sha:
            raise RuntimeError("The speaker segmentation model failed its checksum.")
        SEGMENTATION_MODEL.write_bytes(data)
    if not EMBEDDING_MODEL.exists():
        if on_status:
            on_status("Downloading speaker models (one time)…")
        url, sha = _EMBEDDING
        _download(url, sha, EMBEDDING_MODEL)


def diarize(samples, on_status=None, on_progress=None):
    """Speaker turns [(start, end, speaker_id)] for 16 kHz mono float32 samples."""
    import sherpa_onnx as so

    ensure_models(on_status)
    if on_status:
        on_status("Separating speakers…")
    threads = max(1, min(8, (os.cpu_count() or 4) // 2))
    diarizer = so.OfflineSpeakerDiarization(so.OfflineSpeakerDiarizationConfig(
        segmentation=so.OfflineSpeakerSegmentationModelConfig(
            pyannote=so.OfflineSpeakerSegmentationPyannoteModelConfig(model=str(SEGMENTATION_MODEL)),
            num_threads=threads),
        embedding=so.SpeakerEmbeddingExtractorConfig(model=str(EMBEDDING_MODEL), num_threads=threads),
        clustering=so.FastClusteringConfig(num_clusters=-1, threshold=config.SPEAKER_THRESHOLD),
        min_duration_on=0.3,
        min_duration_off=0.5,
    ))

    def progress(done, total):
        if on_progress and total:
            on_progress(done / total)
        return 0  # keep going

    result = diarizer.process(samples, callback=progress)
    return [(seg.start, seg.end, seg.speaker) for seg in result.sort_by_start_time()]
