"""Joins short sentence clips into gapped dictations laid out as
make-librispeech-long.py lays out LibriSpeech: each sentence keeps a steady
room tone under it from 0.1 s before its speech to 0.6 s after it, and 0.4 s
of digital silence separates sentences. A synthesized clip has no room of its
own, and without the quiet after its last word no release could skip the stop
tail.

Usage: python3 -I join-gapped.py <clip-folder> <output-folder> [sentences-per-file]
The clip folder is one make-numbers-math-corpus.py wrote: 16 kHz mono 16-bit
WAV files named by sentence id, and refs.json. Sentences are joined in id
order, five per file by default. Writes <prefix>-NN.wav, refs.json (the texts
joined) and utterances.json (each file's sentences in order: the text and
where its room tone starts and ends in the file, in seconds), and prints each
file's SHA-256. The output folder must be new or empty.
"""
import array
import hashlib
import json
import math
import os
import random
import sys
import wave

source, out = sys.argv[1], sys.argv[2]
per = int(sys.argv[3]) if len(sys.argv) > 3 else 5
rate = 16000
# The room sits this far below the clip's speech: a quiet room, well above
# the 16-bit floor, so the room tone never holds a run of exact zeros.
room_below_speech_db = 45
os.makedirs(out, exist_ok=True)
if os.listdir(out):
    sys.exit(f"{out} is not empty")
texts = json.load(open(os.path.join(source, "refs.json")))


def read(name):
    with wave.open(os.path.join(source, name + ".wav")) as w:
        if (w.getnchannels(), w.getsampwidth(), w.getframerate()) != (1, 2, rate):
            sys.exit(f"{name}.wav is not 16 kHz mono 16-bit")
        samples = array.array("h", w.readframes(w.getnframes()))
    # Synthesis pads with near silence; keep the speech only.
    loud = [i for i, x in enumerate(samples) if abs(x) > 64]
    if not loud:
        sys.exit(f"{name}.wav holds no speech")
    return samples[loud[0]:loud[-1] + 1]


ids = sorted(texts)
refs, utterances, gap = {}, {}, array.array("h", [0] * int(0.4 * rate))
for number, first in enumerate(range(0, len(ids), per), start=1):
    name = f"heldout-gapped-{number:02d}"
    noise = random.Random(number)
    joined = array.array("h")
    spans = []
    for index, key in enumerate(ids[first:first + per]):
        speech = read(key)
        rms = math.sqrt(sum(x * x for x in speech) / len(speech))
        level = rms * 10 ** (-room_below_speech_db / 20)
        lead, trail = int(0.1 * rate), int(0.6 * rate)
        body = [0] * lead + list(speech) + [0] * trail
        sentence = array.array("h", (max(-32768, min(32767, round(x + noise.gauss(0, level)))) for x in body))
        if index:
            joined += gap
        spans.append({"text": texts[key], "start": len(joined) / rate, "end": (len(joined) + len(sentence)) / rate})
        joined += sentence
    with wave.open(os.path.join(out, name + ".wav"), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate)
        w.writeframes(joined.tobytes())
    utterances[name] = spans
    refs[name] = " ".join(span["text"] for span in spans)
json.dump(refs, open(os.path.join(out, "refs.json"), "w"), indent=1)
json.dump(utterances, open(os.path.join(out, "utterances.json"), "w"), indent=1)
for name in sorted(refs):
    with open(os.path.join(out, name + ".wav"), "rb") as f:
        print(hashlib.sha256(f.read()).hexdigest(), name + ".wav")
