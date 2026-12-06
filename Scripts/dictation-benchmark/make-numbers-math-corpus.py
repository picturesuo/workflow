"""Speaks the numbers-versus-math sentences into 16 kHz mono 16-bit WAV files
with offline macOS speech synthesis, writes refs.json, and prints each file's
SHA-256. Nothing is played aloud.

Usage: python3 -I make-numbers-math-corpus.py <output-folder> [sentences.tsv ...]
Without sentence files it speaks numbers-vs-math/heldout.tsv and dev.tsv.
The output folder must be new or empty: the benchmark suites read every WAV
file in it, so a clip left from another corpus would be scored too.
"""
import csv
import hashlib
import json
import os
import re
import subprocess
import sys

here = os.path.dirname(os.path.abspath(__file__))
out = sys.argv[1]
tables = sys.argv[2:] or [os.path.join(here, "numbers-vs-math", name) for name in ("heldout.tsv", "dev.tsv")]
rows = []
for table in tables:
    with open(table, newline="") as f:
        rows += list(csv.DictReader(f, delimiter="\t"))
seen = set()
for row in rows:
    # The id becomes the file name, so it must not reach outside the folder.
    if not re.fullmatch(r"[A-Za-z0-9_-]+", row["id"]):
        sys.exit(f"sentence id {row['id']!r} must use only letters, digits, - and _")
    # macOS volumes ignore case by default, so "M1" and "m1" are one file.
    if row["id"].lower() in seen:
        sys.exit(f"sentence id {row['id']} appears twice, ignoring case")
    seen.add(row["id"].lower())
os.makedirs(out, exist_ok=True)
if os.listdir(out):
    sys.exit(f"{out} is not empty")
refs = {}
for row in rows:
    subprocess.run(["say", "-v", row["voice"], "-o", os.path.join(out, row["id"] + ".wav"),
                    "--data-format=LEI16@16000", row["spoken"]], check=True)
    refs[row["id"]] = row["spoken"]
with open(os.path.join(out, "refs.json"), "w") as f:
    json.dump(refs, f, indent=1)
for key in sorted(refs):
    with open(os.path.join(out, key + ".wav"), "rb") as f:
        print(hashlib.sha256(f.read()).hexdigest(), key + ".wav")
