"""Persistent offline recognizer. Audio is 16 kHz mono Int16 on private pipes."""
import base64
import contextlib
import json
import os
import pathlib
import sys

from DictationText import format_text, restore_pauses

RATE = 16000
MAX_SAMPLES = 90 * RATE + RATE
MAX_LINE = 4 * MAX_SAMPLES
MAX_WINDOW = 14 * RATE


def quiet_boundary(wave):
    """Choose a pause well behind the newest audio. Avoid decoding long holds repeatedly."""
    import numpy as np
    if len(wave) < MAX_WINDOW:
        return 0
    window = RATE // 5
    start = MAX_WINDOW - 5 * RATE
    samples = wave[start:MAX_WINDOW].reshape(-1, window)
    energy = np.mean(samples * samples, axis=1)
    index = int(np.argmin(energy))
    return start + index * window + window // 2


def vocabulary(path):
    try:
        with path.open("rb") as handle:
            entries = json.loads(handle.read(65537))
        if not isinstance(entries, dict) or len(entries) > 256:
            return {}
        return {k: v for k, v in entries.items()
                if isinstance(v, str) and 0 < len(k) <= 100 and 0 < len(v) <= 160}
    except (OSError, ValueError):
        return {}


class Recognition:
    def __init__(self, decode, words):
        self.decode = decode
        self.words = words
        self.reset()

    def reset(self):
        self.session = None
        self.pending = bytearray()
        self.total = 0
        self.committed = []
        self.terms = {}
        self.last_tail = ''

    def update(self, request):
        import numpy as np
        session = request["session"]
        if not isinstance(session, str) or not session.isdecimal() or len(session) > 20:
            raise ValueError("Invalid session")
        if request.get("cancel"):
            self.reset()
            return None
        if session != self.session:
            self.reset()
            self.session = session
            self.terms = vocabulary(self.words)
        data = base64.b64decode(request["pcm"], validate=True)
        self.total += len(data)
        if len(data) % 2 or self.total > MAX_SAMPLES * 2:
            raise ValueError("Invalid audio length")
        self.pending.extend(data)
        wave = np.frombuffer(self.pending, dtype="<i2").astype(np.float32) / 32768
        while boundary := quiet_boundary(wave):
            self.committed.append(self.decode(wave[:boundary]))
            del self.pending[:boundary * 2]
            wave = wave[boundary:]
        if data:
            self.last_tail = self.decode(wave) if wave.size >= RATE // 6 else ""
        tail = self.last_tail
        text = " ".join(filter(None, [*self.committed, tail]))
        final = request.get("final") is True
        rendered = format_text(text[:12000], self.terms, final)
        if final:
            self.reset()
        return {"session": session, "text": rendered, "final": final, "heard": bool(text.strip())}


def recognizer(model_id, root):
    from LocalModelRunner import SPEECH, SAFE_MODEL_PATTERNS, LIVE
    from ModelIntegrity import verify_model
    if model_id not in LIVE:
        raise ValueError("Unknown live model")
    repo, revision = SPEECH[model_id]
    verify_model(model_id, repo, revision, root, SAFE_MODEL_PATTERNS)
    import mlx.core as mx
    import numpy as np
    from mlx_audio.stt import load
    mx.set_cache_limit(128 * 1024**2)
    model = load(str(root / repo))

    def decode(wave):
        if np.max(np.abs(wave)) < 0.0002:
            return ""
        result = model.generate(mx.array(wave), language="en", transcript_mode="clean",
                                max_tokens=max(32, int(wave.size / RATE * 10 + 16)))
        text = result.text.strip()
        if "," in text and ("really mean" in text.lower() or "last sentence" in text.lower()):
            timed = model.generate(mx.array(wave), language="en", transcript_mode="clean",
                                   max_tokens=max(32, int(wave.size / RATE * 10 + 16)),
                                   word_timestamps=True)
            if timed.text.strip() == text:
                text = restore_pauses(text, timed.segments[0]["words"])
        return text

    # Compile the first forward pass without opening the microphone.
    model.generate(mx.zeros((RATE,)), language="en", transcript_mode="clean", max_tokens=8)
    mx.clear_cache()
    return Recognition(decode, root.parent / "vocabulary.json")


def serve():
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1",
                      HF_HUB_DISABLE_IMPLICIT_TOKEN="1", HF_HUB_DISABLE_TELEMETRY="1",
                      TOKENIZERS_PARALLELISM="false")
    output = sys.stdout
    with contextlib.redirect_stdout(sys.stderr):
        worker = recognizer(sys.argv[1], pathlib.Path(sys.argv[2]))
        print('{"ready":true}', file=output, flush=True)
        while line := sys.stdin.buffer.readline(MAX_LINE + 1):
            if len(line) > MAX_LINE:
                raise ValueError("Request too large")
            request = json.loads(line)
            try:
                response = worker.update(request)
            except Exception:
                worker.reset()
                response = {"session": request.get("session"), "error": True}
            if response:
                print(json.dumps(response), file=output, flush=True)


if __name__ == "__main__":
    serve()
