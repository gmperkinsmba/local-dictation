#!/bin/sh
set -eu
cd "$(dirname "$0")"
staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
bundle="$staging/LiveSmoke.app/Contents"
mkdir -p "$bundle/MacOS" "$bundle/Resources"
cp DictationText.py LiveSpeech.py LocalModelRunner.py ModelIntegrity.py model-integrity-manifest.json "$bundle/Resources/"
swiftc -parse-as-library -D FISPR_TEST Sources/*.swift Tests/LiveSmoke.swift -o "$bundle/MacOS/LiveSmoke"
say -v Samantha -r 158 --file-format WAVE --data-format LEI16@16000 \
    -o "$staging/list.wav" 'Numbered list. Number one, bam. Two, bam. Three, bam.'
python3 - "$staging/list.wav" "$staging/list.pcm" <<'PY'
import pathlib, sys, wave
with wave.open(sys.argv[1]) as audio:
    assert audio.getframerate() == 16000 and audio.getsampwidth() == 2 and audio.getnchannels() == 1
    pathlib.Path(sys.argv[2]).write_bytes(audio.readframes(audio.getnframes()))
PY
"$bundle/MacOS/LiveSmoke" "$staging/list.pcm"
