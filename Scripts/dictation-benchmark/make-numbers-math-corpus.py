"""Speaks the numbers-versus-math sentences into 16 kHz mono 16-bit WAV files
with offline macOS speech synthesis, writes refs.json, and prints each file's
SHA-256. Nothing is played aloud.

Usage: python3 -I make-numbers-math-corpus.py <output-folder> [sentences.tsv ...]
Without sentence files it speaks numbers-vs-math/heldout.tsv and dev.tsv.
"""
import csv
import hashlib
import json
import os
import subprocess
import sys

here = os.path.dirname(os.path.abspath(__file__))
out = sys.argv[1]
tables = sys.argv[2:] or [os.path.join(here, "numbers-vs-math", name) for name in ("heldout.tsv", "dev.tsv")]
os.makedirs(out, exist_ok=True)
refs = {}
for table in tables:
    with open(table, newline="") as f:
        for row in csv.DictReader(f, delimiter="\t"):
            if row["id"] in refs:
                sys.exit(f"{table}: sentence id {row['id']} appears twice")
            wav = os.path.join(out, row["id"] + ".wav")
            subprocess.run(["say", "-v", row["voice"], "-o", wav, "--data-format=LEI16@16000", row["spoken"]], check=True)
            refs[row["id"]] = row["spoken"]
with open(os.path.join(out, "refs.json"), "w") as f:
    json.dump(refs, f, indent=1)
for key in sorted(refs):
    with open(os.path.join(out, key + ".wav"), "rb") as f:
        print(hashlib.sha256(f.read()).hexdigest(), key + ".wav")
